import Foundation
import Darwin

/// HTTP 代理 CONNECT 隧道客户端（与 Socks5Client 同接口，返回已建隧道的 socket fd）
enum HttpClient {
    struct HttpError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    /// 通过 HTTP 代理建立到 targetHost:targetPort 的 CONNECT 隧道
    static func connect(targetHost: String, targetPort: Int,
                        proxyHost: String = "127.0.0.1", proxyPort: Int,
                        timeout: Int = 10) throws -> Int32 {
        let fd = try Socks5Client.openTCP(host: proxyHost, port: proxyPort, timeout: TimeInterval(timeout))
        // CONNECT host:port HTTP/1.1
        let req = "CONNECT \(targetHost):\(targetPort) HTTP/1.1\r\nHost: \(targetHost):\(targetPort)\r\n\r\n"
        do {
            try Socks5Client.writeAll(fd, Array(req.utf8))
            // 读响应直到 \r\n\r\n（状态行 + 头部）
            var resp: [UInt8] = []
            var buf = [UInt8](repeating: 0, count: 1)
            var headerEnd = false
            let deadline = Date().addingTimeInterval(TimeInterval(timeout))
            while !headerEnd {
                if Date() > deadline { throw HttpError(message: "HTTP 代理响应超时") }
                let n = read(fd, &buf, 1)
                if n <= 0 { throw HttpError(message: "HTTP 代理连接被断开") }
                resp.append(buf[0])
                if resp.count >= 4, Array(resp.suffix(4)) == [13, 10, 13, 10] { headerEnd = true }
                if resp.count > 16384 { throw HttpError(message: "HTTP 代理响应头过大") }
            }
            // 解析状态行: HTTP/1.x 200 ...
            let head = String(bytes: resp, encoding: .isoLatin1) ?? ""
            guard let statusLine = head.split(separator: "\r\n").first else {
                throw HttpError(message: "HTTP 代理响应无效")
            }
            let parts = statusLine.split(separator: " ")
            guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), Int(parts[1]) == 200 else {
                throw HttpError(message: "HTTP 代理拒绝 CONNECT: \(statusLine)")
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }
}
