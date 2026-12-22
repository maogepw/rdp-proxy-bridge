// Sources/Helper/main.swift — RDP Proxy Bridge 特权助手（LaunchDaemon，root 常驻）
// 方案 A（Clash 同款）：安装时弹一次管理员密码把本服务装进
// /Library/LaunchDaemons/local.yg.rdp-proxy-bridge.helper.plist，之后 GUI 通过
// Unix socket 发 JSON 指令让 root 执行 pf 操作，不再弹框。
//
// 协议（一行 JSON 请求 → 一行 JSON 应答）：
//   {"cmd":"ping"}                                  → {"ok":true,"version":1}
//   {"cmd":"apply","rules":[{"target":"1.2.3.4","port":3389,"localPort":19000},…]}
//                                                   → {"ok":true} | {"ok":false,"error":"…"}
//   {"cmd":"clear"}                                 → {"ok":true}
//   {"cmd":"status"}                                → {"ok":true,"nat":"pfctl -s nat 原文"}
//   {"cmd":"scan","db":"<sqlite 路径>"}              → {"ok":true,"rows":[{列名:值},…]}
//     （root 读 Windows App 容器库；launchd 守护进程无 responsible app，TCC 不拦）
//
// 开机行为：RunAtLoad 启动 → 确保 /etc/pf.conf anchor 在位 → 若上次持久化了
// 规则（rules.json）则自动重新下发（比 GUI 登录还早，登录前劫持即生效）。
// 规则文本与 pf 实测结论见 Utilities/PfController.swift 文件头（route-to lo0 +
// rdr on lo0 + port != 17890 防回环，同结构）。
import Foundation
import Darwin

let kAnchor = "rdp-proxy-bridge"
let kSockPath = "/var/run/rdp-proxy-bridge.sock"
let kRulesFile = "/Library/Application Support/RDPProxyBridge/rules.json"
let kLoopBreakPort = 17890   // 必须与 Forwarder.loopBreakPort 一致
let kVersion = 3

/// shell 单引号安全包裹
func shq(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

// MARK: - 基础工具

@discardableResult
func sh(_ cmd: String) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", cmd]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run(); p.waitUntilExit() } catch { return (-1, "\(error)") }
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return (p.terminationStatus, out)
}

func log(_ m: String) {
    FileHandle.standardError.write(("[helper] " + m + "\n").data(using: .utf8)!)
}

/// 默认路由接口 IPv4（route-to 需要）
func localInterfaceIP() -> String? {
    let (st, out) = sh("/sbin/route -n get default 2>/dev/null")
    guard st == 0 else { return nil }
    guard let iface = out.components(separatedBy: "\n")
            .compactMap({ line -> String? in
                let t = line.trimmingCharacters(in: .whitespaces)
                return t.hasPrefix("interface:") ? String(t.dropFirst("interface:".count)).trimmingCharacters(in: .whitespaces) : nil
            }).first
    else { return nil }
    let (st2, ip) = sh("/usr/sbin/ipconfig getifaddr \(iface) 2>/dev/null")
    let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
    return (st2 == 0 && !trimmed.isEmpty) ? trimmed : nil
}

// MARK: - pf 操作（root 直跑，无需认证）

func isAnchorInstalled() -> Bool {
    guard let conf = try? String(contentsOfFile: "/etc/pf.conf", encoding: .utf8) else { return false }
    return conf.contains("rdr-anchor \"\(kAnchor)\"") && conf.contains("\nanchor \"\(kAnchor)\"")
}

/// 开机自愈：anchor 不在就补装（与 PfController.ensureAnchorInstalled 同逻辑）
func ensureAnchorQuietly() {
    guard !isAnchorInstalled() else { return }
    let cmd = """
    cp /etc/pf.conf /etc/pf.conf.rdpbak && \
    awk '/^rdr-anchor "com\\.apple\\/\\*"/ { print; print "rdr-anchor \\"\(kAnchor)\\""; next } \
         /^anchor "com\\.apple\\/\\*"/ { print; print "anchor \\"\(kAnchor)\\""; next } { print }' \
      /etc/pf.conf.rdpbak > /etc/pf.conf && \
    if pfctl -nf /etc/pf.conf 2>/dev/null; then \
      pfctl -Ef /etc/pf.conf >/dev/null 2>&1 || true; \
    else \
      mv /etc/pf.conf.rdpbak /etc/pf.conf; exit 1; \
    fi
    """
    let (st, out) = sh(cmd)
    log("anchor 自愈: \(st == 0 ? "ok" : "失败 " + out.prefix(200))")
}

struct Rule: Codable { let target: String; let port: Int; let localPort: Int }

func applyRules(_ rules: [Rule]) -> (Bool, String) {
    guard !rules.isEmpty else { return clearRules() }
    guard let localIP = localInterfaceIP() else { return (false, "取不到本机出口 IP") }
    var lines: [String] = []
    for r in rules {
        lines.append("rdr on lo0 inet proto tcp from any to \(r.target) port \(r.port) -> 127.0.0.1 port \(r.localPort)")
    }
    for r in rules {
        lines.append("pass out route-to (lo0 \(localIP)) inet proto tcp from any port != \(kLoopBreakPort) to \(r.target) port \(r.port) keep state")
    }
    let tmp = "/tmp/rdp-bridge-helper.rules"
    do { try (lines.joined(separator: "\n") + "\n").write(toFile: tmp, atomically: true, encoding: .utf8) }
    catch { return (false, "写规则文件失败: \(error)") }
    // 先杀目标残留 state（旧 localPort 的 state 会吞新 SYN，实测坑）
    for r in rules { _ = sh("pfctl -k \(r.target) >/dev/null 2>&1; true") }
    let (st, out) = sh("pfctl -a \(kAnchor) -f \(tmp) 2>&1")
    if st != 0 { return (false, out.trimmingCharacters(in: .whitespacesAndNewlines)) }
    // pf 总开关自愈：被外部关闭时规则在但不生效（实测坑：其他软件/手动 pfctl -d 后流量旁路 → 0连接·0B）
    let (infoSt, infoOut) = sh("pfctl -s info 2>/dev/null")
    if infoSt == 0, !infoOut.contains("Status: Enabled") {
        _ = sh("pfctl -E >/dev/null 2>&1; true")
        log("pf 总开关被关，已重新启用")
    }
    // 持久化供开机恢复
    try? FileManager.default.createDirectory(atPath: (kRulesFile as NSString).deletingLastPathComponent,
                                             withIntermediateDirectories: true)
    if let data = try? JSONEncoder().encode(rules) { try? data.write(to: URL(fileURLWithPath: kRulesFile)) }
    return (true, "")
}

func clearRules() -> (Bool, String) {
    // 从 nat 表提取目标逐个 -k，再清规则（与 PfController.clearRules 同逻辑）
    _ = sh("pfctl -a \(kAnchor) -s nat 2>/dev/null | awk '/rdr on lo0/ {for(i=1;i<=NF;i++) if($i==\"to\") print $(i+1)}' | while read h; do pfctl -k \"$h\" >/dev/null 2>&1; done")
    let (st, out) = sh("pfctl -a \(kAnchor) -F all 2>&1")   // -F rules 不清 nat：rdr 会残留（实测坑）
    try? FileManager.default.removeItem(atPath: kRulesFile)
    return (st == 0, out.trimmingCharacters(in: .whitespacesAndNewlines))
}

// MARK: - 请求处理

func handle(_ line: String) -> String {
    guard let data = line.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let cmd = obj["cmd"] as? String else {
        return "{\"ok\":false,\"error\":\"bad json\"}"
    }
    switch cmd {
    case "ping":
        return "{\"ok\":true,\"version\":\(kVersion)}"
    case "apply":
        guard let arr = obj["rules"] as? [[String: Any]] else { return "{\"ok\":false,\"error\":\"missing rules\"}" }
        var rules: [Rule] = []
        for d in arr {
            guard let t = d["target"] as? String, let p = d["port"] as? Int, let lp = d["localPort"] as? Int else { continue }
            rules.append(Rule(target: t, port: p, localPort: lp))
        }
        ensureAnchorQuietly()
        let (ok, err) = applyRules(rules)
        log("apply \(rules.count) 条 → \(ok ? "ok" : err)")
        return ok ? "{\"ok\":true}" : "{\"ok\":false,\"error\":\"\(err.replacingOccurrences(of: "\"", with: "'"))\"}"
    case "clear":
        let (ok, err) = clearRules()
        log("clear → \(ok ? "ok" : err)")
        return ok ? "{\"ok\":true}" : "{\"ok\":false,\"error\":\"\(err.replacingOccurrences(of: "\"", with: "'"))\"}"
    case "status":
        let (_, nat) = sh("pfctl -a \(kAnchor) -s nat 2>/dev/null")
        let escaped = nat.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: "\\n")
        return "{\"ok\":true,\"nat\":\"\(escaped)\"}"
    case "scan":
        guard let db = obj["db"] as? String, !db.isEmpty else {
            return "{\"ok\":false,\"error\":\"missing db\"}"
        }
        let sql = "SELECT b.ZFRIENDLYNAME, b.ZHOSTNAME, c.ZUSERNAME FROM ZBOOKMARKENTITY b LEFT JOIN ZCREDENTIALENTITY c ON b.ZCREDENTIAL = c.Z_PK ORDER BY b.Z_PK;"
        let (st, out) = sh("/usr/bin/sqlite3 -json \(shq(db)) \(shq(sql))")
        guard st == 0 else {
            let msg = out.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\"", with: "'")
            return "{\"ok\":false,\"error\":\"\(msg.prefix(300))\"}"
        }
        var rows: [[String: Any]] = []
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty,
           let parsed = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [[String: Any]] {
            rows = parsed
        }
        guard let data = try? JSONSerialization.data(withJSONObject: ["ok": true, "rows": rows]) else {
            return "{\"ok\":false,\"error\":\"encode failed\"}"
        }
        log("scan \(db) → \(rows.count) rows")
        return String(data: data, encoding: .utf8) ?? "{\"ok\":false,\"error\":\"utf8\"}"
    default:
        return "{\"ok\":false,\"error\":\"unknown cmd\"}"
    }
}

// MARK: - Unix socket 服务

func makeSocket() -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { log("socket() 失败"); exit(1) }
    unlink(kSockPath)
    var un = sockaddr_un()
    un.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &un.sun_path) { buf in
        memset(buf.baseAddress!, 0, buf.count)
        let bytes = Array(kSockPath.utf8)
        for i in 0..<min(bytes.count, buf.count - 1) { buf[i] = bytes[i] }
    }
    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    let bound = withUnsafePointer(to: &un) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
    }
    if bound != 0 { log("bind(\(kSockPath)) 失败: \(String(cString: strerror(errno)))"); exit(1) }
    listen(fd, 8)
    chmod(kSockPath, 0o666)   // pf 操作仅限本 anchor，任意本地用户可发指令，风险面可接受
    return fd
}

// 主流程：开机恢复 + 服务循环
ensureAnchorQuietly()
if let data = FileManager.default.contents(atPath: kRulesFile),
   let rules = try? JSONDecoder().decode([Rule].self, from: data), !rules.isEmpty {
    let (ok, err) = applyRules(rules)
    log("开机恢复 \(rules.count) 条规则 → \(ok ? "ok" : err)")
}
let lfd = makeSocket()
log("ready on \(kSockPath)")
while true {
    let cfd = accept(lfd, nil, nil)
    if cfd < 0 { continue }
    var tv = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var buf = [UInt8](repeating: 0, count: 65536)
    var received = ""
    while true {
        let n = recv(cfd, &buf, buf.count, 0)
        if n <= 0 { break }
        received += String(bytes: buf[0..<n], encoding: .utf8) ?? ""
        if received.contains("\n") { break }
    }
    let line = received.components(separatedBy: "\n").first ?? ""
    if !line.isEmpty {
        let resp = handle(line) + "\n"
        resp.withCString { _ = send(cfd, $0, strlen($0), 0) }
    }
    close(cfd)
}
