# AGENTS.md — AI 二次开发指南

> 目标：clone 本仓库后，AI 无需额外上下文即可定位、修改、构建、发布。
> 人类可读文档：[README.md](README.md)（用户向）+ [docs/TECHNICAL.md](docs/TECHNICAL.md)（架构与踩坑全记录）。

## 1. 项目一句话

macOS 菜单栏工具：把 Windows App（Microsoft Remote Desktop）保存的 RDP 连接逐个开关地走本地 Clash 代理。核心机制 = pf 端口劫持（rdr + route-to 防回环）+ 每设备一个 SOCKS5/HTTP 桥监听器（127.0.0.1:19000+）。

## 2. 构建与验证（改完必跑）

```bash
make cli        # CLI 自检二进制（最快，编译错误在这里先暴露）
make selftest   # 内置回环自检（SOCKS 服务端模拟，验证转发管线）
make app        # GUI → build/ProxyBridge.app（依赖 helper target）
make dmg        # 打包 DMG
```

- 工具链：纯 `swiftc` + Makefile，**无 SPM / 无 Xcode 工程**。改任何 .swift 后先 `make cli` 再 `make app`。
- `make`（默认 cli 目标）**不**重建 helper；改 `Sources/Helper/main.swift` 后须 `make helper` 或 `make app`。
- TARGET 默认 `arm64-apple-macosx26.0`；CI 用 `x86_64-apple-macosx14.0`。target 下限 14.0（`.onChange` 现代签名需 14+）。
- 签名：ad-hoc，`--requirements '=designated => identifier "local.yg.rdp-proxy-bridge"'`（固定 identifier，避免重编后 TCC 授权失效）。helper 必须先单独签名再签外层 bundle（macos-15 runner 的 swiftc 不自动签输出）。

## 3. 代码地图（改哪里看这里）

| 想改什么 | 文件 |
|---|---|
| 转发核心（每连接管道、防回环、握手超时） | `Sources/Services/Forwarder.swift` |
| 设备开关生命周期、端口分配、上游协议/端口 | `Sources/Services/ProxyManager.swift` |
| pf 规则生成/下发/清理、助手 socket 协议 | `Sources/Utilities/PfController.swift` |
| 特权助手（LaunchDaemon，root，JSON-line socket） | `Sources/Helper/main.swift`（`kVersion` 改动须同步 PfController.expectedHelperVersion） |
| Windows App sqlite 扫描 + .rdp 目录扫描 | `Sources/Services/ConnectionScanner.swift` |
| GUI 状态机、启动恢复、代理设置 | `Sources/App/AppState.swift` |
| 菜单栏/窗口/单实例/登录项 | `Sources/App/ProxyBridgeApp.swift` |
| 设备行 UI / 添加设备 / 日志面板 | `Sources/App/DeviceRow.swift` / `AddDeviceSheet.swift` / `LogPanel.swift` |
| SOCKS5 / HTTP CONNECT 客户端 | `Sources/Utilities/Socks5Client.swift` / `HttpClient.swift` |
| CLI 入口 | `Sources/main.swift` |

## 4. 关键不变量（破坏即 bug）

1. **pf 规则对**：每设备一对 `rdr on lo0 … -> 127.0.0.1 port <lp>` + `pass out route-to (lo0 <ip>) … port != 17890 … keep state`。`/etc/pf.conf` 必须同时有 `rdr-anchor` 和 `anchor` 两行；清空必须 `-F all`（`-F rules` 不清 rdr）。
2. **防回环**：Clash DIRECT 回弹的第 2+ 条重定向连接走 `directConnect`，源端口固定 17890 + SO_REUSEPORT；pf 规则 `port != 17890` 放行。改 loopBreakPort 须同步 PfController 与 Helper。
3. **sqlite 必须普通 READONLY**（WAL 模式，immutable 会读过期主库）；扫描放后台线程 + 6s 信号量超时（TCC 弹窗可能让 open 永久阻塞）；超时走 `proxyEnabledMap` 兜底恢复，授权放行后 `onDelayedScanComplete` 重扫合并真名。
4. **SwiftUI swiftc 坑**：Scene 不要 `.defaultSize()` / `.commands`；行不要用 `.id(计数器)`；数字用 `Text(verbatim:)`；关窗 `windowShouldClose` false + orderOut + accessory；reopen 无活窗时 return true 让 AppKit 建窗。
5. **状态持久化键**：`hijackEnabled` / `proxyEnabledMap` / `proxyModeAuto` / `proxyKindHTTP` / `proxyPortText` / `manualDevices` / `scanWindowsAppEnabled`（默认 false = 零 TCC 弹窗）。
6. **单实例**：只给 pid 更早的实例让位（同时启动互杀 bug 已修）。
7. **助手版本**：`kVersion`（Helper）与 `expectedHelperVersion`（PfController）必须同步递增，app 启动时 `ensureHelperCurrent()` 自动重装过旧助手。

## 5. 调试入口

- 文件日志：`~/Library/Logs/RDPProxyBridge/app.log`（NSLog 在部分启动路径丢失，诊断一律写这里）。
- pf 状态：`sudo pfctl -ss | grep 1900`；规则 dump：`sudo pfctl -a rdp-proxy-bridge -sr` / `-sn`。
- 监听：`lsof -iTCP:19000 -sTCP:LISTEN`（注意 lsof 截断进程名为 "ProxyBrid"）。
- 助手 socket：`/var/run/rdp-proxy-bridge.sock`，`{"cmd":"ping"}` 测活。
- TCC 授权：`tccd` 日志 `log show --predicate 'process == "tccd"' --last 5m` 搜 `AppData`。
- 手动提权测试：`PB_ADMIN_PASS=*** sudo -S` 路径。

## 6. 发布流程

```bash
# 1. 改 Info.plist 两个版本字段（CFBundleVersion + CFBundleShortVersionString）
# 2. 提交、打 tag、推送
git tag v0.1.3 && git push origin main && git push origin v0.1.3
# 3. CI 自动构建 DMG 并建 Release（macos-15-intel，x86_64）
gh run watch <id> --exit-status
# 4. 验证资产
gh release view v0.1.3 --json assets
```

注意：CI 产 x86_64；arm64 用户需本地 `make dmg`。Release notes 用 `gh release edit --notes` 补写。

## 7. 已知限制（别当 bug 修）

- pf 是 Apple 老分支：无 tag/divert-to，rdr 只评估入站 → 必须 route-to 配对。
- Windows App 大版本更新可能改 Core Data 表结构（当前适配 `ZBOOKMARKENTITY`）。
- Clash 节点出口 IP 变化 → 服务器防火墙拒绝（TCP 通但 RDP 握手 ~100ms 被 FIN）。
- pf Enabled 时直连 `127.0.0.1:1900x` 可能超时（内核 SYN-ACK 未被客户端收到的环回怪象）；用户真实路径（Windows App → 设备 IP → 劫持）不受影响。
