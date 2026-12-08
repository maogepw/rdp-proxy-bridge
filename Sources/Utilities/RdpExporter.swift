// Utilities/RdpExporter.swift
// 生成指向本地代理端口的 .rdp 文件，供 Windows App「导入电脑」使用。
import Foundation
import AppKit

enum RdpExporter {
    /// 生成 "通过代理" 的 .rdp 文件并返回 URL。
    /// - Parameters:
    ///   - device: 原始设备（提供用户名等信息）
    ///   - localPort: 本地代理监听端口（转发器已启动）
    ///   - to dir: 输出目录，默认 ~/Documents/RDP Files
    static func exportProxyRdp(device: RemoteDevice, localPort: Int, to dir: URL? = nil) throws -> URL {
        let outDir = dir ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/RDP Files")
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let safeName = device.name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let url = outDir.appendingPathComponent("\(safeName)-代理.rdp")

        var lines: [String] = [
            "full address:s:127.0.0.1:\(localPort)",
            "screen mode id:i:2",
            "use multimon:i:0",
            "session bpp:i:32",
            "audiomode:i:2",
            "redirectclipboard:i:1",
            "redirectprinters:i:0",
            "compression:i:1",
            "enablecredsspsupport:i:1",
            "authentication level:i:0",
            "prompt for credentials:i:0",
            "negotiate security layer:i:1",
        ]
        if let u = device.username, !u.isEmpty {
            lines.append("username:s:\(u)")
        }
        try lines.joined(separator: "\r\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// 用 Windows App 打开 .rdp（弹出导入/连接对话框）。
    static func openInWindowsApp(_ url: URL) -> Bool {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        NSWorkspace.shared.open([url],
                                withApplicationAt: URL(fileURLWithPath: "/Applications/Windows App.app"),
                                configuration: cfg) { _, error in
            ok = error == nil
            sem.signal()
        }
        sem.wait()
        return ok
    }
}
