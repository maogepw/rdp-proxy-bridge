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

    // MARK: - 管理员 shell（系统密码框）

    @discardableResult
    private static func adminShell(_ script: String) -> Result<String, Error> {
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
        p.arguments = ["-e", "do shell script \"\(script.replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"]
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
    private static func shQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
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
        guard isAnchorInstalled() else { return .failure(PfError.notInstalled) }
        guard !rules.isEmpty else { return clearRules() }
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
        return adminShell("\(kills); pfctl -a \(anchorName) -f \(anchorFile) >/dev/null 2>&1").map { _ in () }
    }

    /// 清空 anchor 规则（关 hijack；pf 总开关保持原状不动）。同时杀掉目标残留 state。
    static func clearRules() -> Result<Void, Error> {
        return adminShell("pfctl -a \(anchorName) -s nat 2>/dev/null | awk '/rdr on lo0/ {for(i=1;i<=NF;i++) if($i==\"to\") print $(i+1)}' | while read h; do pfctl -k \"$h\" >/dev/null 2>&1; done; pfctl -a \(anchorName) -F rules >/dev/null 2>&1; true").map { _ in () }
    }

    /// 当前 anchor 内 translation 规则（调试/状态展示用；pfctl -s nat 需 root，失败返回 nil）
    static func currentRules() -> String? {
        return shell("/sbin/pfctl", ["-a", anchorName, "-s", "nat"])
    }
}
