// Services/ClashDetector.swift
// 发现本机 Clash / mihomo(Clash Meta) / Clash Verge 的代理端口。
// 策略：读常见配置文件提取端口字段（正则，无 Yaml 依赖）→ 探测端口可达性。
import Foundation

final class ClashDetector {
    // 常见配置文件位置（Clash Verge / Verge Rev / mihomo / 原版 clash）
    private var configSearchPaths: [String] {
        let home = NSHomeDirectory()
        return [
            "\(home)/.config/mihomo/config.yaml",
            "\(home)/.config/clash/config.yaml",
            "\(home)/.config/clash/config.yml",
            "\(home)/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/config.yaml",
            "\(home)/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/clash-verge.yaml",
            "\(home)/Library/Application Support/clash-verge/config.yaml",
            "\(home)/Library/Application Support/com.west2online.ClashX/config.yaml",
            "\(home)/.config/mihomo/config.yml",
        ]
    }

    // 常见监听端口（配置没找到时探测）
    private let commonPorts = [7890, 7891, 7892, 7893, 1080, 1087, 33210]

    func detect() -> ClashInfo {
        var info = ClashInfo()

        // 1. 读配置
        for path in configSearchPaths {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            info.configPath = path
            if let p = intField("mixed-port", from: text) { info.mixedPort = p }
            if let p = intField("socks-port", from: text) { info.socksPort = p }
            if let p = intField("port", from: text) { info.httpPort = p }
            break
        }

        // 2. 探测可达性
        var reachable: [Int: Bool] = [:]
        func ok(_ p: Int?) -> Bool { guard let p else { return false }; return reachable[p] ?? { let v = NetworkProbe.tcpReachable(port: p); reachable[p] = v; return v }() }

        if ok(info.socksPort) || ok(info.mixedPort) || ok(info.httpPort) {
            info.status = .connected
        } else if info.configPath != nil {
            info.status = .configFound
        }

        // 3. 配置里没端口 → 探测常见端口补全
        if info.socksPort == nil {
            for p in commonPorts where NetworkProbe.tcpReachable(port: p) {
                // 常见约定：7891=SOCKS, 7890=HTTP, 7892/7893=mixed；探测只知可达，无法定类型，
                // 一律先标 socks（本项目只用 SOCKS5）。
                info.socksPort = p
                info.status = .connected
                break
            }
        }

        return info
    }

    /// 从 YAML 文本提取 "key: <int>" 的整数（忽略注释、忽略嵌套缩进的常见误匹配）。
    private func intField(_ key: String, from text: String) -> Int? {
        let pattern = "(?m)^\\s*\(NSRegularExpression.escapedPattern(for: key))\\s*:\\s*(\\d+)\\s*(?:#.*)?$"
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return Int(text[r])
    }
}
