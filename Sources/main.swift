// main.swift — CLI 入口 / Phase 1 验收（@main 在 App 用，这里用顶层 main）
import Foundation
import Darwin

func printHelp() {
    print("""
    RDP Proxy Bridge — 代理桥 (CLI / Phase 1)

    用法:
      proxybridge detect                 检测 Clash 代理端口
      proxybridge list [--rdp|--dir <路径>|--windows-app]
                                        扫描连接（默认全部来源；--windows-app 仅读 Windows App 存储）
      proxybridge selftest               端到端自检（内置 mock SOCKS5+目标，不依赖 Clash）
      proxybridge proxy <host:port> --socks <p> [--local <p>]
                                       把本地端口经 SOCKS:p 转发到 host:port，Ctrl-C 停止

      proxybridge help
    """)
}

func parseHostPort(_ s: String) -> (String, Int)? {
    let seg = s.components(separatedBy: ":")
    guard seg.count == 2, let p = Int(seg[1]) else { return nil }
    return (seg[0], p)
}

let args = Array(CommandLine.arguments.dropFirst())
let cmd = args.first ?? "help"

func flagValue(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

signal(SIGINT) { _ in exit(0) }

func sourceLabel(_ s: RemoteDevice.Source) -> String {
    switch s {
    case .windowsApp: return "Windows App"
    case .rdpFile: return "RDP 文件"
    case .manual: return "手动"
    }
}

switch cmd {
case "help", "-h", "--help":
    printHelp()

case "detect":
    let c = ClashDetector().detect()
    print("Clash 状态: \(c.status.rawValue)")
    if let p = c.configPath { print("配置文件: \(p)") }
    print("HTTP :\(c.httpPort.map(String.init) ?? "-")")
    print("SOCKS:\(c.socksPort.map(String.init) ?? "-")")
    print("MIXED:\(c.mixedPort.map(String.init) ?? "-")")
    exit(c.status == .connected ? 0 : 1)

case "list":
    let scanner = ConnectionScanner()
    if let dir = flagValue("--dir") {
        // 仅扫描指定目录
        let url = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        var devices: [RemoteDevice] = []
        if let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil,
                                                   options: [.skipsHiddenFiles]) {
            for case let u as URL in en where u.pathExtension.lowercased() == "rdp" {
                if let d = RdpParser.parseRdpFile(at: u) { devices.append(d) }
            }
        }
        devices.sort { $0.displayName < $1.displayName }
        print("发现 \(devices.count) 个连接:")
        for d in devices { print("  • \(d.name)  →  \(d.rdpAddress)  (user: \(d.username ?? "-"))") }
    } else {
        if args.contains("--windows-app") {
            let devices = scanner.scanWindowsApp()
            print("Windows App 存储：发现 \(devices.count) 个连接:")
            for d in devices {
                print("  • \(d.name)  →  \(d.rdpAddress)  (user: \(d.username ?? "-"))")
            }
            exit(0)
        }
        let devices = args.contains("--rdp") ? scanner.scanRdpFiles() : scanner.scanAll()
        if devices.isEmpty {
            print("未发现 .rdp 连接（可在 ~/Documents/RDP Files 放置 .rdp，或读取 Windows App 存储）")
        } else {
            print("发现 \(devices.count) 个连接:")
            for d in devices { print("  • \(d.name)  →  \(d.rdpAddress)  [\(sourceLabel(d.source))]") }
        }
    }

case "export-rdp":
    // export-rdp <host:port> --local <本地代理端口> [--name 名称] [--user 用户名] [--open]
    guard args.count >= 2, let (host, port) = parseHostPort(args[1]) else {
        print("用法: proxybridge export-rdp <host:port> --local <端口> [--name n] [--user u] [--open]")
        exit(64)
    }
    guard let localS = flagValue("--local"), let localPort = Int(localS) else {
        print("需要 --local <本地代理端口>"); exit(64)
    }
    var dev = RemoteDevice(name: flagValue("--name") ?? host, host: host, port: port,
                           username: flagValue("--user"), source: .manual)
    dev.proxyPort = localPort
    do {
        let url = try RdpExporter.exportProxyRdp(device: dev, localPort: localPort)
        print("已生成: \(url.path)")
        print("内容:\n" + (try String(contentsOf: url, encoding: .utf8)).replacingOccurrences(of: "\r\n", with: "\n"))
        if args.contains("--open") {
            print("Windows App 打开: \(RdpExporter.openInWindowsApp(url) ? "OK" : "失败")")
        }
    } catch {
        print("导出失败: \(error)"); exit(1)
    }

case "selftest":
    exit(SelfTest.run() ? 0 : 2)

case "pfapply":
    // pfapply <host:port> <localPort> [more host:port localPort ...]  —— 调试用：下发劫持规则
    var rules: [PfRule] = []
    var i = 1
    while i + 1 < args.count {
        guard let (h, p) = parseHostPort(args[i]), let lp = Int(args[i + 1]) else {
            print("参数错误: \(args[i]) \(args[i+1])"); exit(64)
        }
        rules.append(PfRule(target: h, port: p, localPort: lp)); i += 2
    }
    guard !rules.isEmpty else { print("用法: pfapply <host:port> <localPort> ..."); exit(64) }
    guard PfController.ensureAnchorInstalled() else { print("anchor 安装失败/取消"); exit(1) }
    switch PfController.apply(rules: rules) {
    case .success: print("pf 规则已下发 (\(rules.count) 条)"); print(PfController.currentRules() ?? "")
    case .failure(let e): print("失败: \(e.localizedDescription)"); exit(1)
    }

case "pfclear":
    switch PfController.clearRules() {
    case .success: print("pf anchor 规则已清空")
    case .failure(let e): print("失败: \(e.localizedDescription)"); exit(1)
    }

case "helper":
    let sub = args.count >= 2 ? args[1] : "status"
    switch sub {
    case "install":
        print(PfController.installHelper() ? "助手已安装/更新" : "安装失败或取消"); exit(0)
    case "uninstall":
        print(PfController.uninstallHelper() ? "助手已卸载" : "卸载失败"); exit(0)
    default:
        if PfController.isHelperReachable() {
            print("助手在线（免密路径可用）")
            if case .success(let r) = PfController.helperCall(["cmd": "status"]), let nat = r["nat"] as? String {
                print("当前规则:\n" + nat)
            }
        } else {
            print("助手未运行"); exit(1)
        }
    }

case "proxy":
    guard args.count >= 2, let (host, port) = parseHostPort(args[1]) else {
        print("需要 host:port"); exit(64)
    }
    let socksS = flagValue("--socks")
    let httpS = flagValue("--http")
    let localS = flagValue("--local")
    var target = RemoteDevice(name: "cli", host: host, port: port, username: nil, source: .manual)
    var upPort = 0
    var upKind: Forwarder.ProxyKind = .socks5
    if let s = socksS, let sp = Int(s) { upPort = sp; upKind = .socks5 }
    else if let s = httpS, let sp = Int(s) { upPort = sp; upKind = .http }
    else {
        let c = ClashDetector().detect()
        if let p = c.socksPort ?? c.mixedPort { upPort = p; upKind = .socks5 }
        else if let p = c.httpPort { upPort = p; upKind = .http }
        else { print("未指定 --socks/--http，且未探到 Clash 端口"); exit(1) }
    }
    let mgr = ProxyManager()
    mgr.onLog = { print($0) }
    // 手动指定 local 端口：通过 allocator 不好塞，这里直接用 Forwarder
    if let ls = localS, let lp = Int(ls) {
        let f = Forwarder(localPort: lp, targetHost: host, targetPort: port, socksPort: upPort, proxyKind: upKind)
        f.onError = { print("ERR: \($0)") }
        do { try f.start() } catch { print("启动失败: \(error)"); exit(1) }
        print("监听 127.0.0.1:\(lp) → \(upKind == .http ? "HTTP" : "SOCKS"):\(upPort) → \(host):\(port)  (Ctrl-C 停止)")
        RunLoop.main.run()
    } else {
        mgr.customProxyKind = upKind
        mgr.customProxyHost = "127.0.0.1"
        mgr.customProxyPort = upPort
        do {
            let lp = try mgr.enable(&target)
            print("监听 127.0.0.1:\(lp) → \(upKind == .http ? "HTTP" : "SOCKS"):\(upPort) → \(host):\(port)  (Ctrl-C 停止)")
            RunLoop.main.run()
        } catch { print("启动失败: \(error)"); exit(1) }
    }

default:
    printHelp()
    exit(64)
}
