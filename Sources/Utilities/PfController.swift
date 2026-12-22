// Utilities/PfController.swift — pf 端口劫持：把"发往 设备IP:端口 且属于当前用户"的
// TCP 流量重定向到本地代理桥端口（anchor "rdp-proxy-bridge"）。
// 需要管理员权限：通过 osascript "with administrator privileges" 弹系统密码框执行。
//
// macOS pf 实测结论（本机 macOS 26，Apple 老 pf fork）：
//  1. rdr 规则只在 **入向(inbound)** 包上评估；本机发起的出向包永远不命中 rdr。
//     → 必须先用 `pass out route-to (lo0 <本机IP>)` 把本机出向包重新注入 lo0 入向，
//       再配 `rdr on lo0 ...` 才能命中（Surge for Mac pf 模式同款结构）。
//  2. 主规则集 /etc/pf.conf 必须同时有 `rdr-anchor "X"`（translation 段）和
//     `anchor "X"`（filtering 段）两行，anchor 里的 pass 规则才会被评估。
//  3. pf 无 match/tag/divert-to；LOCAL_PEERCRED 在重定向连接上恒报 uid=0、
//     LOCAL_PEERPID 不可用 → 无法在 pf/套接字层区分进程（Clash 核心与 GUI 同为用户）。
//  4. 防"桥→Clash→DIRECT→pf 弹回桥"死循环：pass 规则加 `port != 17890` 排除
//     源端口 17890（`port != 单端口` 语法可用；`port != a:b` 范围+否定不可用）。
//     Forwarder 对回流连接（同目标第 2+ 条重定向连接）改直连目标且 bind 源端口 17890
//     （SO_REUSEADDR|SO_REUSEPORT 允许多条同端口不同目的的连接），实测端到端通过。
//  5. bind 源地址 127.0.0.1 连外网 → EADDRNOTAVAIL（内核拒绝 loopback 源走外网路由），
//     所以用源端口排除而不是源地址排除。
import Foundation
import AppKit

struct PfRule: Equatable {
    let target: String   // IP 或主机名（pfctl 加载时解析）
    let port: Int
    let localPort: Int
}

enum PfError: LocalizedError {
    case notInstalled
    case noLocalIP
    case applyFailed(String)
    var errorDescription: String? {
        switch self {
        case .notInstalled: return "pf anchor 未安装"
        case .noLocalIP: return "取不到本机出口 IP（route-to 需要）"
        case .applyFailed(let m): return "pf 规则应用失败: \(m)"
        }
    }
}

final class PfController {
    static let anchorName = "rdp-proxy-bridge"
    private static let anchorFile = NSTemporaryDirectory() + "rdp-bridge-pf.rules"

    // MARK: - 特权助手（LaunchDaemon，方案 A：只在安装时弹一次密码）

    static let helperLabel = "local.yg.rdp-proxy-bridge.helper"
    static let helperBin = "/Library/PrivilegedHelperTools/RDPProxyBridgeHelper"
    static let helperPlist = "/Library/LaunchDaemons/local.yg.rdp-proxy-bridge.helper.plist"
    static let helperSock = "/var/run/rdp-proxy-bridge.sock"

    /// 向助手发一条 JSON 指令并取回应答（socket 不存在 = 立即失败，不阻塞）
    static func helperCall(_ payload: [String: Any], timeoutSec: Int = 8) -> Result<[String: Any], Error> {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(PfError.applyFailed("socket() 失败")) }
        defer { close(fd) }
        var un = sockaddr_un()
        un.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &un.sun_path) { buf in
            memset(buf.baseAddress!, 0, buf.count)
            let bytes = Array(helperSock.utf8)
            for i in 0..<min(bytes.count, buf.count - 1) { buf[i] = bytes[i] }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connected: Int32 = withUnsafePointer(to: &un) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
        }
        if connected != 0 { return .failure(PfError.applyFailed("助手未运行")) }
        var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        guard let reqData = try? JSONSerialization.data(withJSONObject: payload) else {
            return .failure(PfError.applyFailed("json 编码失败"))
        }
        var req = reqData
        req.append(UInt8(ascii: "\n"))
        let sent = req.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        if sent < 0 { return .failure(PfError.applyFailed("send 失败")) }
        var buf = [UInt8](repeating: 0, count: 65536)
        var received = ""
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            received += String(bytes: buf[0..<n], encoding: .utf8) ?? ""
            if received.contains("\n") { break }
        }
        let line = received.components(separatedBy: "\n").first ?? ""
        guard let data = line.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(PfError.applyFailed("助手应答解析失败"))
        }
        if (obj["ok"] as? Bool) == true { return .success(obj) }
        return .failure(PfError.applyFailed(obj["error"] as? String ?? "助手返回失败"))
    }

    /// 助手在跑且可用（不弹框路径）
    static func isHelperReachable() -> Bool {
        if case .success = helperCall(["cmd": "ping"], timeoutSec: 2) { return true }
        return false
    }

    /// 助手版本（ping 返回 version；不可达返回 nil）
    static func helperVersion() -> Int? {
        if case .success(let r) = helperCall(["cmd": "ping"], timeoutSec: 2) {
            return r["version"] as? Int
        }
        return nil
    }

    /// 期望的助手版本（与 Helper kVersion 同步）
    static let expectedHelperVersion = 3

    /// 让 root 助手读 Windows App 容器库（launchd 守护进程无 responsible app，TCC 不拦），
    /// 返回 sqlite3 -json 的原始行。助手不可达/旧版本时 .failure。
    static func helperScan(dbPath: String, timeoutSec: Int = 10) -> Result<[[String: Any]], Error> {
        switch helperCall(["cmd": "scan", "db": dbPath], timeoutSec: timeoutSec) {
        case .success(let r): return .success((r["rows"] as? [[String: Any]]) ?? [])
        case .failure(let e): return .failure(e)
        }
    }

    /// 助手版本过旧时重装（升级 app 后系统 helper 不会自动更新——实测坑：旧 helper 缺 pf 自愈）
    static func ensureHelperCurrent() {
        let v = helperVersion()
        guard v == nil || v! < expectedHelperVersion else { return }
        NSLog("PB-DEBUG ensureHelperCurrent: helper v\(v.map(String.init) ?? "none") < \(expectedHelperVersion)，安装/重装")
        _ = installHelper()
    }

    /// 安装助手服务：一次管理员认证完成 拷贝二进制+plist、anchor 补装、launchd 启动。
    /// 正式运行弹一次系统密码框；PB_ADMIN_PASS 环境（测试）走 sudo -S。
    static func installHelper() -> Bool {
        // GUI: bundle 内 Contents/MacOS/；CLI: 与可执行文件同目录
        var bundleHelper = Bundle.main.bundlePath + "/Contents/MacOS/RDPProxyBridgeHelper"
        if !FileManager.default.isExecutableFile(atPath: bundleHelper),
           let exe = Bundle.main.executablePath {
            bundleHelper = (exe as NSString).deletingLastPathComponent + "/RDPProxyBridgeHelper"
        }
        guard FileManager.default.isExecutableFile(atPath: bundleHelper) else {
            NSLog("PB-DEBUG installHelper: bundle 内无 \(bundleHelper)")
            return false
        }
        let plistXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>Label</key><string>\(helperLabel)</string>
        \t<key>ProgramArguments</key>
        \t<array><string>\(helperBin)</string></array>
        \t<key>RunAtLoad</key><true/>
        \t<key>KeepAlive</key><true/>
        \t<key>ProcessType</key><string>Background</string>
        \t<key>StandardOutPath</key><string>/Library/Logs/RDPProxyBridge/helper.log</string>
        \t<key>StandardErrorPath</key><string>/Library/Logs/RDPProxyBridge/helper.log</string>
        </dict>
        </plist>
        """
        let cmd = """
        mkdir -p /Library/PrivilegedHelperTools '/Library/Application Support/RDPProxyBridge' /Library/Logs/RDPProxyBridge && \
        cp \(shQuote(bundleHelper)) \(helperBin) && chmod 755 \(helperBin) && \
        cat > \(helperPlist) <<'PLISTEOF'
        \(plistXML)
        PLISTEOF
        chown root:wheel \(helperPlist) \(helperBin) && chmod 644 \(helperPlist) && \
        grep -q 'rdr-anchor "\(anchorName)"' /etc/pf.conf || { \
          cp /etc/pf.conf /etc/pf.conf.rdpbak && \
          awk '/^rdr-anchor "com\\.apple\\/\\*"/ { print; print "rdr-anchor \\"\(anchorName)\\""; next } \
               /^anchor "com\\.apple\\/\\*"/ { print; print "anchor \\"\(anchorName)\\""; next } { print }' \
            /etc/pf.conf.rdpbak > /etc/pf.conf && \
          if pfctl -nf /etc/pf.conf 2>/tmp/rdp-pf-check.err; then \
            pfctl -Ef /etc/pf.conf >/dev/null 2>&1 || true; \
          else mv /etc/pf.conf.rdpbak /etc/pf.conf; cat /tmp/rdp-pf-check.err 1>&2; exit 1; fi; } && \
        /bin/launchctl bootout system/\(helperLabel) 2>/dev/null; \
        /bin/launchctl bootstrap system \(helperPlist)
        """
        if case .success = adminShell(cmd) {
            // 等助手起来（launchd 拉起 + bind socket 需要一点时间）
            for _ in 0..<20 {
                if isHelperReachable() { NSLog("PB-DEBUG installHelper: 助手就绪"); return true }
                Thread.sleep(forTimeInterval: 0.25)
            }
            NSLog("PB-DEBUG installHelper: 已安装但 socket 未就绪")
            return true   // 安装本身成功；apply 会回退 adminShell
        }
        return false
    }

    /// 卸载助手服务（清规则 + bootout + 删文件，一次管理员认证）
    static func uninstallHelper() -> Bool {
        let cmd = """
        pfctl -a \(anchorName) -s nat 2>/dev/null | awk '/rdr on lo0/ {for(i=1;i<=NF;i++) if($i=="to") print $(i+1)}' | while read h; do pfctl -k "$h" >/dev/null 2>&1; done; \
        pfctl -a \(anchorName) -F all >/dev/null 2>&1; \
        /bin/launchctl bootout system/\(helperLabel) 2>/dev/null; \
        rm -f \(helperPlist) \(helperBin) /var/run/rdp-proxy-bridge.sock '/Library/Application Support/RDPProxyBridge/rules.json'; \
        rmdir '/Library/Application Support/RDPProxyBridge' 2>/dev/null; true
        """
        if case .success = adminShell(cmd) { return true }
        return false
    }

    // MARK: - 管理员 shell（系统密码框）

    @discardableResult
    static func adminShell(_ script: String) -> Result<String, Error> {
        // 测试便利：设了 PB_ADMIN_PASS 就走 sudo -S（无 GUI 弹窗）；正式运行弹系统密码框
        if let pass = ProcessInfo.processInfo.environment["PB_ADMIN_PASS"], !pass.isEmpty {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "printf '%s' \(shQuote(pass)) | /usr/bin/sudo -S -p '' /bin/sh -c \(shQuote(script))"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            do {
                try p.run(); p.waitUntilExit()
                let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                if p.terminationStatus == 0 { return .success(out) }
                return .failure(PfError.applyFailed(out.trimmingCharacters(in: .whitespacesAndNewlines)))
            } catch { return .failure(error) }
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        // AppleScript 字符串字面量里反斜杠是转义符：必须先转义 \ 再转义 "，否则 awk 正则的 \. \* \/ 会被吃掉
        let escaped = script
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        p.arguments = ["-e", "do shell script \"\(escaped)\" with administrator privileges"]
        // 菜单栏 accessory 模式下密码框可能不前置 → 用户以为"没提示"，120s 超时开关回弹。先激活本 app。
        NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps])
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
            p.waitUntilExit()
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            if p.terminationStatus == 0 { return .success(out) }
            return .failure(PfError.applyFailed(out.trimmingCharacters(in: .whitespacesAndNewlines)))
        } catch {
            return .failure(error)
        }
    }

    /// shell 单引号安全包裹
    static func shQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 清掉本 app 的失效 TCC 授权（ad-hoc 重编后 cdhash 变化会让旧授权作废），
    /// 让下一次访问尝试重新触发系统授权框。
    static func tccReset() {
        let id = Bundle.main.bundleIdentifier ?? "local.yg.rdp-proxy-bridge"
        for svc in ["SystemPolicyAppData", "SystemPolicyAllFiles"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            p.arguments = ["reset", svc, id]
            try? p.run()
            p.waitUntilExit()
        }
    }

    /// 普通 shell（无密码）
    private static func shell(_ launch: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launch)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run(); p.waitUntilExit() } catch { return nil }
        guard p.terminationStatus == 0 else { return nil }
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 默认路由接口的 IPv4（route-to 网关地址）。DHCP 变化后需重新 apply。
    static func localInterfaceIP() -> String? {
        guard let out = shell("/sbin/route", ["-n", "get", "default"]),
              let iface = out.components(separatedBy: "\n")
                .compactMap({ line -> String? in
                    let t = line.trimmingCharacters(in: .whitespaces)
                    return t.hasPrefix("interface:") ? String(t.dropFirst("interface:".count)).trimmingCharacters(in: .whitespaces) : nil
                }).first
        else { return nil }
        let ip = shell("/usr/sbin/ipconfig", ["getifaddr", iface])
        return (ip?.isEmpty == false) ? ip : nil
    }

    // MARK: - anchor 安装（往 /etc/pf.conf 插入 rdr-anchor + anchor 两行，备份+校验+重载）

    static func isAnchorInstalled() -> Bool {
        guard let conf = try? String(contentsOfFile: "/etc/pf.conf", encoding: .utf8) else { return false }
        return conf.contains("rdr-anchor \"\(anchorName)\"") &&
               conf.contains("\nanchor \"\(anchorName)\"")
    }

    /// 安装 anchor。返回 false = 用户取消或失败。
    @discardableResult
    static func ensureAnchorInstalled() -> Bool {
        if isAnchorInstalled() { return true }
        // awk 在 com.apple 对应行后插入我们的两行（保持 pf 段顺序：translation 在 filtering 前）；
        // pfctl -nf 校验通过才 -Ef 重载；失败自动回滚备份。
        let cmd = """
        cp /etc/pf.conf /etc/pf.conf.rdpbak && \\
        awk '/^rdr-anchor "com\\.apple\\/\\*"/ { print; print "rdr-anchor \\"\(anchorName)\\""; next } \\
             /^anchor "com\\.apple\\/\\*"/ { print; print "anchor \\"\(anchorName)\\""; next } { print }' \\
          /etc/pf.conf.rdpbak > /etc/pf.conf && \\
        if pfctl -nf /etc/pf.conf 2>/tmp/rdp-pf-check.err; then \\
          pfctl -Ef /etc/pf.conf >/dev/null 2>&1 || true; \\
        else \\
          mv /etc/pf.conf.rdpbak /etc/pf.conf; cat /tmp/rdp-pf-check.err 1>&2; exit 1; \\
        fi
        """
        if case .success = adminShell(cmd) { return true }
        return false
    }

    // MARK: - 规则下发 / 清空

    /// 用给定规则集替换 anchor 内全部规则（hijack 打开时每次设备开关变化调用）。
    /// 每台设备两行（顺序：translation 在 filtering 前）：
    ///   rdr on lo0  … -> 127.0.0.1 port <localPort>              （lo0 入向重定向）
    ///   pass out route-to (lo0 <本机IP>) … port != 17890         （本机出向注入 lo0；
    //     排除防环直连的固定源端口 17890 = Forwarder.loopBreakPort，见文件头实测结论 5）
    static func apply(rules: [PfRule]) -> Result<Void, Error> {
        guard !rules.isEmpty else { return clearRules() }
        // 1) 特权助手路径（免认证；助手内部会自愈 anchor）
        let helperRules: [[String: Any]] = rules.map {
            ["target": $0.target, "port": $0.port, "localPort": $0.localPort]
        }
        if case .success = helperCall(["cmd": "apply", "rules": helperRules]) {
            NSLog("PB-DEBUG PfController.apply: via helper (\(rules.count) 条)")
            return .success(())
        }
        // 2) 回退：一次性管理员认证路径
        guard isAnchorInstalled() else { return .failure(PfError.notInstalled) }
        guard let localIP = localInterfaceIP() else { return .failure(PfError.noLocalIP) }
        var lines: [String] = []
        for r in rules {
            lines.append("rdr on lo0 inet proto tcp from any to \(r.target) port \(r.port) -> 127.0.0.1 port \(r.localPort)")
        }
        for r in rules {
            lines.append("pass out route-to (lo0 \(localIP)) inet proto tcp from any port != \(Forwarder.loopBreakPort) to \(r.target) port \(r.port) keep state")
        }
        let text = lines.joined(separator: "\n") + "\n"
        do {
            try text.write(toFile: anchorFile, atomically: true, encoding: .utf8)
        } catch { return .failure(error) }
        // 先杀掉目标主机的残留 state：旧 state（尤其 localPort 变更前的）会把新连接 SYN 当旧包吞掉（实测踩坑）
        let kills = rules.map { "pfctl -k \($0.target) >/dev/null 2>&1; true" }.joined(separator: " ")
        // pf 总开关自愈：被外部关闭时规则在但不生效（实测坑：其他软件/手动 pfctl -d 后流量旁路 → 0连接·0B）
        let pfEnable = "if pfctl -s info 2>/dev/null | grep -q 'Status: Enabled'; then :; else pfctl -E >/dev/null 2>&1; fi; "
        return adminShell("\(kills); \(pfEnable)pfctl -a \(anchorName) -f \(anchorFile) >/dev/null 2>&1").map { _ in () }
    }

    /// 清空 anchor 规则（关 hijack；pf 总开关保持原状不动）。同时杀掉目标残留 state。
    static func clearRules() -> Result<Void, Error> {
        // 1) 助手路径（免认证）
        if case .success = helperCall(["cmd": "clear"]) {
            NSLog("PB-DEBUG PfController.clearRules: via helper")
            return .success(())
        }
        // 2) 回退：一次性管理员认证
        return adminShell("pfctl -a \(anchorName) -s nat 2>/dev/null | awk '/rdr on lo0/ {for(i=1;i<=NF;i++) if($i==\"to\") print $(i+1)}' | while read h; do pfctl -k \"$h\" >/dev/null 2>&1; done; pfctl -a \(anchorName) -F all >/dev/null 2>&1; true").map { _ in () }
    }

    /// 当前 anchor 内 translation 规则（调试/状态展示用；pfctl -s nat 需 root，失败返回 nil）
    static func currentRules() -> String? {
        return shell("/sbin/pfctl", ["-a", anchorName, "-s", "nat"])
    }
}
