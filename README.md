# RDP Proxy Bridge

macOS 菜单栏小工具：把 **Windows App**（Microsoft Remote Desktop）里保存的 RDP 连接，逐个开关地走本地 **Clash 代理**。

![图标](docs/icon.png)

## 它解决什么问题

你有若干台远程 Windows 机器，有的直连很慢或不通，想让它们的 RDP 流量走代理（Clash / mihomo / 任何 SOCKS5），另一些保持直连。传统做法是给每台机器手动改地址、或者全局开 TUN——前者麻烦，后者影响所有软件。

RDP Proxy Bridge 的做法：

- 自动读取 Windows App 里已保存的设备列表（不用重新录入）
- 每个设备一个开关：打开 → 该设备的 RDP 流量走 Clash；关闭 → 直连
- 配合 macOS `pf` 端口劫持，**Windows App 里什么都不用改**，点开关即生效

## 功能特性

| 功能 | 说明 |
|---|---|
| 📋 设备列表 | 可选自动读取 Windows App 的 Core Data 数据库（设置里开关）；也可手动添加 / 放 `.rdp` 文件，全程不访问其他 App 数据 |
| 🔀 单设备代理开关 | 打开后本机监听 `127.0.0.1:19000+`，RDP 流量经 SOCKS5 或 HTTP 代理转发进 Clash |
| 🕳 端口劫持（pf） | 用 macOS pf 把发往目标 IP:3389 的流量重定向进桥接端口，Windows App 无需改地址 |
| 📡 Clash 代理设置 | 自动探测（SOCKS/mixed/HTTP）；也可手动选协议（SOCKS5/HTTP）+ 自定义端口，改完自动重启桥 |
| 🧾 RDP 导出 | 一键生成 `<设备名>-代理.rdp`（地址指向本地桥），可直接双击导入 Windows App |
| 🥆 菜单栏模式 | 关窗口不退出，常驻菜单栏；开机自启（SMAppService 登录项） |
| 💾 状态持久化 | 重启后自动恢复上次的开关、桥端口和 pf 规则 |
| ➕ 手动添加 | 列表之外的设备也可手动添加，行尾垃圾桶按钮可删除（带二次确认） |

## 使用方法

0. 顶部「允许读取 Windows App 连接」默认关闭：此时完全不访问其他 App 数据，macOS 不会再弹「ProxyBridge 想访问其他 App 的数据」。用「添加连接」手动录入，或把 `.rdp` 文件放进 `~/Documents/RDP Files` 即可。需要自动同步 Windows App 里保存的电脑时，再打开该开关并点一次「允许」（macOS 每次重建/重签 App 后会重新索要此授权）。
1. 配置代理：默认「自动检测 Clash」。若你的 Clash 用了非标准端口，把顶部「代理」切成「手动设置」，选择 SOCKS5 或 HTTP，并填入代理端口（改完自动重启已开的桥，状态栏实时反映）。
2. 打开目标设备的开关。
3. 二选一：
   - **端口劫持 ON**（推荐）：直接在 Windows App 里双击该设备连接，什么都不用改
   - **端口劫持 OFF**：点设备的「复制地址」或「导出 RDP」，把 Windows App 里该设备的地址改成 `127.0.0.1:19000`（端口以界面显示为准）
4. 菜单栏图标可查看状态、显示主窗口、切换开机自启。

首次开启端口劫持会弹出一次管理员授权——之后由常驻的**特权助手服务**（`local.yg.rdp-proxy-bridge.helper`，LaunchDaemon + unix socket，与 Clash Verge 同类机制）免密执行所有 pf 操作：开机自动恢复劫持规则，日常使用不再弹密码框。App 升级后若检测到助手版本过旧会自动重装。菜单栏「服务助手」里可卸载该服务。

## 下载安装

直接从 GitHub Releases 下载 DMG（v* tag 打上后由 GitHub Actions 自动构建发布）：

- Releases 页面：https://github.com/maogepw/rdp-proxy-bridge/releases
- 直接下载最新：https://github.com/maogepw/rdp-proxy-bridge/releases/latest

打开 DMG 把 `ProxyBridge.app` 拖进 `/Applications` 即可。首次运行若被 Gatekeeper 拦，右键 → 打开。

## 从源码构建

```bash
git clone git@github.com:maogepw/rdp-proxy-bridge.git
cd rdp-proxy-bridge
make app          # 构建 GUI → build/ProxyBridge.app
open build/ProxyBridge.app
make dmg          # 打包 DMG → build/RDP-Proxy-Bridge.dmg
```

要求：macOS 14+，Swift 6 工具链（`swiftc`，无需完整 Xcode）。默认按本机架构编译（`arm64-apple-macosx26.0`）；若要兼容旧系统可指定 `make app TARGET=arm64-apple-macosx14.0`（CI 用 `x86_64-apple-macosx14.0` 在 Intel runner 上构建）。

CLI 自检与调试：

```bash
make cli
./build/proxybridge selftest            # 内置自检
./build/proxybridge detect              # 探测本地 Clash SOCKS/HTTP 端口
./build/proxybridge list --windows-app  # 读取 Windows App 设备列表
./build/proxybridge proxy <ip>:<port> --socks 7890 --local 19500   # 单条桥（SOCKS5）
./build/proxybridge proxy <ip>:<port> --http 7892 --local 19500    # 单条桥（HTTP CONNECT）
sudo ./build/proxybridge pfapply <ip>:<port> <localPort>           # 手动下发 pf 规则
sudo ./build/proxybridge pfclear                                    # 清空本工具 pf 规则
```

## 架构一览

```
Windows App ──(pf 劫持 或 手动指向 127.0.0.1:1900x)──▶ 桥监听器
                                                        │ SOCKS5 CONNECT 或 HTTP CONNECT
                                                        ▼
                                                   Clash :7890 / :自定义端口
                                                        │ DIRECT/节点
                                                        ▼
                                                   目标 RDP 服务器
```

`pf` 劫持细节、防回环设计和踩坑记录见 [docs/TECHNICAL.md](docs/TECHNICAL.md)。AI 二次开发请先读 [AGENTS.md](AGENTS.md)（构建/验证/代码地图/不变量/发布流程一页通）。

## 目录结构

```
Sources/
  App/            SwiftUI 入口、AppState、菜单栏、设备行/添加/日志面板
  Models/         RemoteDevice / ClashInfo
  Services/       Forwarder(转发核心) ProxyManager ClashDetector
                  ConnectionScanner(Windows App + .rdp 扫描) RdpFileParser
  Utilities/      Socks5Client HttpClient NetworkProbe PortAllocator
                  PfController RdpExporter SelfTest
  Helper/         main.swift — 特权助手（LaunchDaemon）
  main.swift      CLI 入口
docs/             技术文档
scripts/          测试辅助脚本
.github/workflows/ release.yml — GitHub Actions 自动构建发布 DMG
```

## 已知限制

- pf 劫持需要管理员权限；macOS 的 pf 是 Apple 老分支，规则写法受限（技术文档有完整说明）
- Windows App 大版本更新可能改变 Core Data 表结构（当前适配 `ZBOOKMARKENTITY`）
- Clash 节点出口 IP 变化可能导致目标服务器防火墙拒绝连接（表现为 TCP 通但 RDP 握手被断）；若上游代理长时间挂起不响应，桥会在握手阶段 10 秒超时后回落直连
- CI 发布的 DMG 由 Intel runner 构建为 x86_64 版；arm64 版需自行 `make dmg` 本地构建

## License

MIT
