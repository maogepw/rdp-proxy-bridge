import Foundation

/// 文件日志：NSLog 在 launchd/登录项拉起的进程里实测不进 unified log（0 条），
/// 开机诊断必须写盘。路径 ~/Library/Logs/RDPProxyBridge/app.log
/// 放在 Utilities 而非 App/，让 CLI target（排除 App/）也能用。
enum AppLog {
    static func write(_ msg: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/RDPProxyBridge", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("app.log")
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm:ss.SSS"
        let line = "\(fmt.string(from: Date())) pid=\(ProcessInfo.processInfo.processIdentifier) \(msg)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            fh.write(data)
        } else {
            try? data.write(to: url)
        }
    }
}
