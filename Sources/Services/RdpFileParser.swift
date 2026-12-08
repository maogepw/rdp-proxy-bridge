// Services/RdpFileParser.swift
// 解析 .rdp（RDP 文本文件格式，每行 key:type:value）。
import Foundation

enum RdpParser {
    static func parse(text: String) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            // 形如  full address:s:10.0.0.1:3389
            let parts = line.components(separatedBy: ":")
            guard parts.count >= 3 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            // 中间是类型 s / i / b 等，丢弃；其余拼回为 value（value 内可能含冒号）
            let type = parts[1].trimmingCharacters(in: .whitespaces)
            let value = parts.dropFirst(2).joined(separator: ":")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            out["\(key)|\(type)"] = value   // 以 type 为后缀消歧；读取时按 key 模糊匹配
        }
        return out
    }

    /// 在字典里按 key 前缀找第一个匹配（忽略 type）。
    private static func value(_ dict: [String: String], key: String) -> String? {
        for (k, v) in dict where k.hasPrefix("\(key)|") { return v }
        return nil
    }

    static func parseRdpFile(at url: URL) -> RemoteDevice? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let d = parse(text: text)

        guard let addr = value(d, key: "full address") else { return nil }
        var host = addr, port = 3389
        // full address 可能含端口，或含 /v: 网关等前缀，做简单清洗
        let cleaned = addr.hasPrefix("/") ? String(addr.dropFirst()) : addr
        let seg = cleaned.components(separatedBy: ":")
        host = seg[0]
        if seg.count >= 2, let p = Int(seg[1]) { port = p }

        let name = value(d, key: "connection name") ?? url.deletingPathExtension().lastPathComponent
        let user = value(d, key: "username")

        var dev = RemoteDevice(name: name, host: host, port: port, username: user,
                               source: .rdpFile(url.path))
        dev.proxyEnabled = false
        return dev
    }
}
