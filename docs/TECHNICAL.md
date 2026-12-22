# RDP Proxy Bridge 技术文档

> 对应代码库：`maogepw/rdp-proxy-bridge`。构建方式 `make app`（swiftc + Makefile，不依赖 Xcode.app / SPM）。

## 1. 总体架构

```
┌─────────────┐   ①直连被劫持        ┌──────────────────────┐
│ Windows App │ ─── pf route-to ──▶  │ 桥监听器             │
│ (RDP 客户端)│   ②手动指向          │ 127.0.0.1:19000-19999│
└─────────────┘ ─── 127.0.0.1:1900x ▶└──────────┬───────────┘
                                               │ ③ SOCKS5 CONNECT (无认证) 或 HTTP CONNECT
                                               ▼
                                     ┌──────────────────┐
                                     │ Clash/mihomo     │
                                     │ 127.0.0.1:7890   │（或自定义端口）
                                     └────────┬─────────┘
                                              │ ④ 节点或 DIRECT
                                              ▼
                                     目标 RDP 服务器 :3389
                                     （DIRECT 回程若被 pf 再次劫持 → 防回环，见 §4）
```

核心组件（Swift，无第三方依赖，仅 Foundation / SwiftUI / AppKit / SQLite3 / Darwin）：

| 组件 | 文件 | 职责 |
|---|---|---|
| Forwarder | `Sources/Services/Forwarder.swift` | 每设备一个监听器；每连接两个阻塞管道线程；防回环判定；`ProxyKind` = `.socks5`/`.http` |
| ProxyManager | `Sources/Services/ProxyManager.swift` | 设备开关生命周期、端口分配（`enable(_:preferredLocalPort:)`）、自定义上游协议/端口 |
| Socks5Client | `Sources/Utilities/Socks5Client.swift` | 纯 POSIX SOCKS5 客户端（IPv4/IPv6/域名三种 ATYP）；握手 10s 超时 |
| HttpClient | `Sources/Utilities/HttpClient.swift` | HTTP CONNECT 客户端：基于 Socks5Client 建 TCP，发 CONNECT，解析 200 后转裸管道；握手 10s 超时 |
| ClashDetector | `Sources/Services/ClashDetector.swift` | 从 mihomo/clash 配置解析 SOCKS/mixed/HTTP 端口 + 探测回退 |
| ConnectionScanner | `Sources/Services/ConnectionScanner.swift` | 读 Windows App Core Data sqlite；目录模式读 `.rdp` 文件（严格限制扫描深度 ≤2） |
| RdpFileParser | `Sources/Services/RdpFileParser.swift` | 解析 `.rdp` 文件里的 host/port/username |
| PfController | `Sources/Utilities/PfController.swift` | pf anchor 安装、规则下发/清空；优先走特权助手 unix socket，回退 osascript/sudo 提权；pf 总开关被外部关闭时自愈（`pfctl -E`）；助手版本检查自动升级 |
| 特权助手 | `Sources/Helper/main.swift` | root LaunchDaemon：免密执行 pf 操作、开机自恢复规则（`/Library/PrivilegedHelperTools/RDPProxyBridgeHelper`），`kVersion=2` |
| RdpExporter | `Sources/Utilities/RdpExporter.swift` | 生成指向本地桥的 `.rdp` 文件 |
| AppState | `Sources/App/AppState.swift` | GUI 状态机、代理模式/协议/端口设置、状态持久化、启动恢复 |
| 菜单栏/单实例 | `Sources/App/ProxyBridgeApp.swift` | NSStatusItem、窗口复用、SMAppService、只给更早启动实例让位 |

## 2. 数据通路（一条 RDP 连接的完整旅程）

1. Windows App 发起 TCP 到 `目标IP:3389`。
2. pf（见 §3）把它送进 `127.0.0.1:1900x` 的桥监听器；或用户手动把设备地址写成 `127.0.0.1:1900x`（此时无 pf 参与）。
3. `Forwarder.acceptLoop` 接受连接，判断来源（见 §4 防回环），按 `ProxyKind` 发起握手：
   - `.socks5`：`Socks5Client.connect(...)` —— 版本 5、无认证 CONNECT；域名走 ATYP=0x03（域名长度是请求第 5 字节）。
   - `.http`：`HttpClient.connect(...)` —— 先由 `Socks5Client.openTCP` 与代理建立 TCP，再发 `CONNECT host:port HTTP/1.1`，逐字节读到 `\r\n\r\n` 并校验 200，之后转为裸管道。
   - 两种握手都带 10s 超时：Clash 上游 dial 挂起不再让桥永久等待；握手完成后清除 socket 超时，RDP 长连接空闲不受影响。握手超时抛错时回落到 `directConnect`（直连目标）。
4. Clash 按自身规则把连接送到节点或 DIRECT。
5. 双向 `read/write` 裸拷贝，无 TLS 解析——对 RDP 完全透明。

## 3. pf 端口劫持（macOS 特有约束下的方案）

macOS 的 pf 是 Apple 维护的老分支：**没有** `tag`/`divert-to`/状态扩展，`rdr` 只评估入站方向，本机主动发起的出站流量不会命中 `rdr`。最终规则对（每条劫持设备一对）：

```
rdr on lo0 inet proto tcp from any to <目标IP> port <目标端口> -> 127.0.0.1 port <本地桥端口>
pass out route-to (lo0 <本机出口IP>) inet proto tcp from any port != 17890 to <目标IP> port <目标端口> keep state
```

- `pass out route-to (lo0 <本机IP>)`：把本机发往目标的包强行改道 lo0，使其作为"入站"命中 `rdr`。
- `port != 17890`：给防回环端口开洞（见 §4）。macOS pf 的端口取反只支持 `port != 单值`，区间取反是语法错误。
- 规则必须放进 `/etc/pf.conf` 里本工具自己的 anchor，且**两个 anchor 都要有**：
  - `rdr-anchor "rdp-proxy-bridge"`（放在 com.apple 的 rdr-anchor 之后）
  - `anchor "rdp-proxy-bridge"`（filter 用，放在 com.apple filter anchor 之后——缺它 pass 规则 Evaluations 恒为 0）
- 规则段顺序必须 options → normalization → queueing → translation → filtering，直接 EOF 追加会报错。
- 特权执行三级路径：
  1. **特权助手（首选）**：`local.yg.rdp-proxy-bridge.helper` LaunchDaemon（`/Library/PrivilegedHelperTools/RDPProxyBridgeHelper`），unix socket `/var/run/rdp-proxy-bridge.sock`（chmod 666）JSON-line 协议：`{"cmd":"ping|apply|clear|status"}`。首次开启劫持时经一次管理员授权安装，之后 pf 操作全程免密；`KeepAlive` 保活，`RunAtLoad` 从 `/Library/Application Support/RDPProxyBridge/rules.json` 恢复规则（比 GUI 登录还早，登录前劫持已生效）。
  2. 回退：运行时 `osascript with administrator privileges`（每次弹框）。
  3. 测试环境：`PB_ADMIN_PASS` 环境变量非空 → `sudo -S`。

### 3.1 陈旧状态清理（重要教训）

pf 的 keep-state 会缓存旧映射：改端口/改规则后，**旧状态会吞掉新 SYN**（表现为连接挂起或进了已死的旧桥）。`apply()` 在加载新规则前对每个目标执行 `pfctl -k <目标IP>`；`clearRules()` 从 `-s nat` 提取目标逐个 `-k` 再清空 anchor。

**清空必须用 `-F all`**：`pfctl -a <anchor> -F rules` 只清 filter 规则，**rdr（nat）规则纹丝不动**（实测坑）——残留的 rdr 会把流量继续转向已关闭的本地桥，表现为"关了劫持反而连不上"。

## 4. 防回环设计

问题：Clash 的 DIRECT 出站与桥在同一台机器、同一用户。pf 劫持生效后，Clash 发往 `目标IP:3389` 的包会再次被 route-to 进桥 → 桥再交给 Clash → 无限循环。

方案（`Forwarder.loopBreakPort = 17890`）：

- 桥接受连接后看对端地址：
  - 对端 = `127.0.0.1`（用户手动指向桥）→ 正常 SOCKS 交给 Clash。
  - 对端 ≠ `127.0.0.1`（pf 劫持进来的）→ 计数：第 1 条 = 真客户端，走 SOCKS；第 2+ 条 = Clash DIRECT 的回弹，改为 `directConnect`，**源端口固定 17890 + SO_REUSEPORT**——pf 规则 `port != 17890` 正好放行，直达服务器。
- 计数用进入 accept 循环时的 `redirectedActive` 标志；Swift 里 `defer` 写在 if 块内会立即执行（编译器警告即 bug），必须用标志位 + 函数级 defer。

## 5. Windows App 设备读取

数据源（非 group container）：

```
~/Library/Containers/com.microsoft.rdc.macos/Data/Library/Application Support/com.microsoft.rdc.macos/com.microsoft.rdc.application-data.sqlite
```

SQL：

```sql
SELECT b.ZFRIENDLYNAME, b.ZHOSTNAME, c.ZUSERNAME
FROM ZBOOKMARKENTITY b
LEFT JOIN ZCREDENTIALENTITY c ON b.ZCREDENTIAL = c.Z_PK
```

要点：

- `ZHOSTNAME` 可能内嵌 `:端口`（如 `fn139.lhd.xyz:33892`），需 splitHostPort（兼容 IPv6 字面量），缺省 3389。
- **必须普通 `SQLITE_OPEN_READONLY` 打开**：Windows App 用 WAL 模式，新数据在 `-wal` 里；用 `immutable=1` URI 会跳过 WAL 恢复，读到过期主库（本项目真实踩坑：读出来 0 台设备）。
- 该路径在 Windows App 的 sandbox 容器内，首次访问可能触发 TCC 弹窗（`kTCCServiceSystemPolicyAppData`："ProxyBridge 想访问其他 App 的数据"）阻塞——扫描放后台线程（`DispatchQueue.global(qos:.userInitiated)`），完成回主线程刷新。**注意**：每次重新构建二进制（CDHash 变化）都可能再次触发该授权弹窗；若设备列表突然变 0，先检查是否有被忽略的授权对话框（由 UserNotificationCenter 持有，容易漏看）。点「允许」后设备列表恢复。

### macOS 27.3 授权流程（实测定稿）

27.3 上 TCC 对容器库立即拒绝（`sqlite3_open_v2` result=23）且**不自动弹**文件夹授权框（tccd：`kTCCServiceDeveloperTool does not allow prompting`）；root 也绕不过——密码框（osascript with administrator privileges）与 root LaunchDaemon 助手实测同样 denied（TCC 看 responsible process）。定稿流程（`ConnectionScanner.scanWindowsAppAuto`）：

1. denied 时先 `PfController.tccReset()`（tccutil reset SystemPolicyAppData / SystemPolicyAllFiles，本 app identifier）清掉 ad-hoc 重编后作废的旧授权；
2. 再触发一次访问尝试让系统弹授权框（「绕过系统保护」=密码 / 「选取文件夹」），后台每 2s 轮询 open 共 60s，授权生效即返回并缓存，免重启；
3. 60s 无响应则 app 自己弹 NSOpenPanel（powerbox，指向库所在文件夹 `…/Application Support/com.microsoft.rdc.macos`），选中即授权、立即生效；
4. 选中文件夹存 bookmark（UserDefaults `windowsAppFolderBookmark`），后续启动 `dbCandidates()` 直接命中、免弹；bookmark 失效或 denied 时重走 1–3。
- `.rdp` 目录模式扫描用 `contentsOfDirectory` 逐层遍历，`maxDepth=2` 严格限制层级（早期用 `enumerator` 自身递归导致 depth 恒为 0、把 `~/Documents` 深层开发测试 .rdp 也扫进列表）。

## 6. GUI（SwiftUI，swiftc 无 Xcode 构建的坑）

macOS 26 beta SDK + 纯 swiftc 构建 SwiftUI 的实测 bug（每个都会让窗口 bounds 变 0×0）：

- Scene 上加 `.defaultSize()`
- `.commands { CommandGroup(replacing: .appTermination) }`
- commands 闭包引用 `@StateObject`

对策：窗口尺寸用 ContentView `.frame(minWidth:minHeight:)`；退出清理用 `NSApplication.willTerminateNotification`。

其他要点：

- 列表行不要用 `.id(状态计数器)`——swiftc SwiftUI 的行复用会错乱（所有行显示同一设备）。
- 数字插值进 `Text` 会带千分位，用 `Text(verbatim:)`。
- 单实例：`applicationDidFinishLaunching` 里按 bundleID 查 `NSWorkspace.shared.runningApplications`，有别的实例且对方 pid 更早才 activate 它并退出自己（避免两个同时启动的实例互相让位、双双退出）。
- 关窗不退出：`windowShouldClose` 返回 false + `orderOut`，同时 `setActivationPolicy(.accessory)` 摘 Dock 图标；`showMainWindow` 恢复 `.regular` 并**复用已有窗口**（swiftc SwiftUI 的 WindowGroup 在 reopen 时会重建窗口导致双窗口——必须复用 + 多余的直接 close 去重）。
- 开机自启：`SMAppService.mainApp.register()`（登录项机制，`launchctl print` 查不到属正常）。

## 7. 状态持久化与启动恢复

UserDefaults 键：

- `hijackEnabled`（Bool）
- `proxyEnabledMap`（`["ip:port" : 本地桥端口]`）
- `proxyModeAuto`（Bool，默认 true；代理设置自动检测 vs 手动）
- `proxyKindHTTP`（Bool，默认 false；手动模式下的上游协议 false=SOCKS5 / true=HTTP）
- `proxyPortText`（String，默认 "7890"；手动模式代理端口）
- `manualDevices`（`[[String:String]]`；手动添加的设备持久化）

启动流程：`restoreProxyState()` 按映射逐个 `manager.enable(device, preferredLocalPort: 原端口)`（端口被占则重分配），全部恢复且劫持开启且 anchor 已装 → `reapplyHijackRules()` 重下发 pf；同时 `ensureHelperCurrent()` 检查助手版本，过旧则自动重装。`willTerminate` → 停所有桥 + `clearRules()`。

代理设置变更：`applyProxySettings()` 把自动/手动、协议、端口写入 `ProxyManager`；手动端口改动经 0.8s debounce 后 `restartAllBridges()` 重启所有运行中的桥；协议 Picker 不再因桥运行而被禁用。`refreshClashStatus()`（手动模式按自定义端口探测）在 apply 后与状态 tick 中调用，驱动状态栏绿灯/橙灯。

## 8. CLI 工具

`Sources/main.swift`（与 GUI 共用全部 Services 层）：

```
proxybridge detect                     # 探测 Clash SOCKS/HTTP 端口
proxybridge list [--rdp | --dir D | --windows-app]
proxybridge selftest                   # 内置回环自检（SOCKS 服务端模拟）
proxybridge proxy HOST:PORT --socks P [--local L]   # SOCKS5 上游
proxybridge proxy HOST:PORT --http P [--local L]    # HTTP CONNECT 上游
proxybridge pfapply HOST:PORT LOCALPORT [...]   # sudo
proxybridge pfclear                               # sudo
proxybridge export-rdp HOST:PORT --local L [--name N] [--user U] [--open]
proxybridge help
```

## 9. 构建

`Makefile` 目标：

- `cli`：`Sources/**`（除 `App/`）→ `build/proxybridge`
- `helper`：`Sources/Helper/main.swift` → `build/RDPProxyBridgeHelper`（特权助手，随 app bundle 分发）
- `app`（依赖 `helper`）：`Sources/**`（除 `main.swift`）+ `-parse-as-library` + `Info.plist` + `Resources/AppIcon.icns` + `scripts/uninstall-helper.sh` → `build/ProxyBridge.app`
- `dmg`（依赖 `app`）：`build/ProxyBridge.app` + `/Applications` 软链 → `build/RDP-Proxy-Bridge.dmg`（UDZO 压缩）
- `clean`：删 `build/`

`TARGET` 变量默认 `arm64-apple-macosx26.0`；可覆盖（如 CI 用 `make dmg TARGET=x86_64-apple-macosx14.0`）。注意 `make`（默认 cli 目标）**不**重建 helper，改动助手后须显式 `make helper` 或 `make app`。

不用 SPM 的原因：本机 SPM 的 BuildServerProtocol.framework 有 dyld 缺失符号（swiftc 6.3.3 / SDK MacOSX26.5 组合）。

### 9.1 CI 自动构建与发布（GitHub Actions）

`.github/workflows/release.yml`：

- 触发：推送 `v*` tag，或 Actions 页面手动 `workflow_dispatch`
- runner：`macos-15-intel`（免费账号无 macOS 14 ARM runner 配额）
- 步骤：checkout → 显示 toolchain → 按 `uname -m` 选 target（arm64→`arm64-apple-macosx14.0`，x86_64→`x86_64-apple-macosx14.0`）→ `make dmg` → `hdiutil verify` → `softprops/action-gh-release@v2` 上传 DMG
- 权限：`contents: write`
- 发布流程：`git tag v0.2.0 && git push origin v0.2.0`

坑：macosx13.0 target 编译失败（`LogPanel.swift:20` 的 `.onChange(of:)` 现代签名需 macOS 14+），故 target 下限 14.0。CI 产出为 x86_64 版，arm64 版需本地 `make dmg`。

## 10. 排障速查

| 症状 | 原因 | 处置 |
|---|---|---|
| 开关打开但连不上，桥日志无流量 | pf 陈旧状态吞 SYN | `pfctl -k <目标IP>`（apply 已内置） |
| 全部设备都 bypass（0 连接·0B） | pf 总开关被外部 `pfctl -d` 关掉 | `apply()` 后自动 `pfctl -s info` 检查，未启用则 `pfctl -E`（已自愈） |
| 全部设备都 bypass（0 连接·0B） | TCC 授权弹窗被忽略 → sqlite 扫描阻塞 → 设备列表空 | 27.3 上系统不自动弹框：app 会自弹文件夹选择器，选中即生效；或看 app.log 的 grant 轮询行 |
| 重装后端口劫持开关点不动、不弹密码 | osascript 未转义反斜杠导致助手安装瞬间失败 | 已修（先转义 `\` 再转义 `"` + 激活密码框前置 + 失败弹窗） |
| pass 规则 Evaluations=0 | pf.conf 缺 filter anchor | 补 `anchor "rdp-proxy-bridge"` |
| 关了劫持反而连不上 | `-F rules` 不清 rdr 残留 | 清空必须用 `-F all`（已修） |
| TCP 通、RDP 握手 ~100ms 被 FIN | 服务器拒绝（常见：Clash 出口 IP 不在白名单） | 查服务器防火墙/安全组 vs Clash 出口 IP |
| 桥一直 hang 无流量 | Clash 上游 dial 挂起，SOCKS/HTTP 握手永不返回 | 已修：握手 10s 超时后回落直连 |
| 设备列表 0 台 | sqlite 用 immutable 打开跳过了 WAL | 普通 READONLY 打开 |
| 出现开发测试 .rdp 设备 | 目录扫描 `enumerator` 递归导致 maxDepth 失效 | 已修：逐层 `contentsOfDirectory` + 严格 depth |
| 双窗口/双实例 | swiftc SwiftUI WindowGroup 重建 + 两实例互杀 | 已修：窗口复用去重 + 仅让位给更早 pid |
| 窗口 0×0 | `.defaultSize()`/`.commands` 触发 SDK bug | 见 §6 |
| 手动端口/协议切换无效 | 只改设置未重启运行中的桥 | 已修：0.8s debounce 自动 restartAllBridges |
| 图标没变新 | Launch Services 缓存 | `lsregister -f` 或重登 |
