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
| 📋 设备列表 | 自动读取 Windows App 的 Core Data 数据库，显示所有已保存设备（名称/地址/用户名） |
| 🔀 单设备代理开关 | 打开后本机监听 `127.0.0.1:19000+`，RDP 流量经 SOCKS5 转发进 Clash |
| 🕳 端口劫持（pf） | 用 macOS pf 把发往目标 IP:3389 的流量重定向进桥接端口，Windows App 无需改地址 |
| 📡 Clash 自动探测 | 自动从 mihomo/Clash 配置找 SOCKS/mixed 端口，带连通性探测 |
| 🧾 RDP 导出 | 一键生成 `<设备名>-代理.rdp`（地址指向本地桥），可直接双击导入 Windows App |
| 🥆 菜单栏模式 | 关窗口不退出，常驻菜单栏；开机自启（SMAppService 登录项） |
| 💾 状态持久化 | 重启后自动恢复上次的开关、桥端口和 pf 规则 |
| ➕ 手动添加 | 列表之外的设备也可手动添加 |

## 使用方法

1. 打开 RDP Proxy Bridge（主窗口自动列出 Windows App 已保存设备）
2. 打开目标设备的开关
3. 二选一：
   - **端口劫持 ON**（推荐）：直接在 Windows App 里双击该设备连接，什么都不用改
   - **端口劫持 OFF**：点设备的「复制地址」或「导出 RDP」，把 Windows App 里该设备的地址改成 `127.0.0.1:19000`（端口以界面显示为准）
4. 菜单栏图标可查看状态、显示主窗口、切换开机自启

首次开启端口劫持会弹出一次管理员授权——之后由常驻的**特权助手服务**（`local.yg.rdp-proxy-bridge.helper`，与 Clash Verge 同类机制）免密执行所有 pf 操作：开机自动恢复劫持规则，日常使用不再弹密码框。菜单栏「卸载特权助手」可移除该服务。

## 快速开始（从源码）

```bash
git clone git@github.com:maogepw/rdp-proxy-bridge.git
cd rdp-proxy-bridge
make app          # 构建 GUI → build/ProxyBridge.app
open build/ProxyBridge.app
```

要求：Apple Silicon Mac，macOS 14+，Swift 6 工具链（`swiftc`，无需完整 Xcode）。

CLI 自检与调试：

```bash
make cli
./build/proxybridge selftest            # 内置自检
./build/proxybridge detect              # 探测本地 Clash SOCKS 端口
./build/proxybridge list --windows-app  # 读取 Windows App 设备列表
./build/proxybridge proxy <ip>:<port> --socks 7890 --local 19500   # 单条桥
sudo ./build/proxybridge pfapply <ip>:<port> <localPort>           # 手动下发 pf 规则
sudo ./build/proxybridge pfclear                                    # 清空本工具 pf 规则
```

## 架构一览

```
Windows App ──(pf 劫持 或 手动指向 127.0.0.1:1900x)──▶ 桥监听器
                                                        │ SOCKS5 CONNECT
                                                        ▼
                                                   Clash :7890
                                                        │ DIRECT/节点
                                                        ▼
                                                   目标 RDP 服务器
```

`pf` 劫持细节、防回环设计和踩坑记录见 [docs/TECHNICAL.md](docs/TECHNICAL.md)。

## 目录结构

```
Sources/
  App/            SwiftUI 入口、AppState、菜单栏
  Models/         RemoteDevice / ClashInfo
  Services/       Forwarder(转发核心) ProxyManager ClashDetector
                  ConnectionScanner(Windows App 读取) RdpExporter PfController
  Utilities/      Socks5Client NetworkProbe PortAllocator SelfTest
  main.swift      CLI 入口
docs/             技术文档
scripts/          测试辅助脚本
test-rdp/         测试用 .rdp 样本
```

## 已知限制

- pf 劫持需要管理员权限；macOS 的 pf 是 Apple 老分支，规则写法受限（技术文档有完整说明）
- Windows App 大版本更新可能改变 Core Data 表结构（当前适配 `ZBOOKMARKENTITY`）
- Clash 节点出口 IP 变化可能导致目标服务器防火墙拒绝连接（表现为 TCP 通但 RDP 握手被断）

## License

MIT
