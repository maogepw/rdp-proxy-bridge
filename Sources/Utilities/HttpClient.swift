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
        // CONNECT 响应读必须有超时：代理可达但上游 dial 挂起（服务器防火墙 DROP）时 read 会永久阻塞。
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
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
            // 隧道建立 → 清除收发超时（转发阶段由 Forwarder 管理）
            var zero = timeval(tv_sec: 0, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &zero, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &zero, socklen_t(MemoryLayout<timeval>.size))
            return fd
        } catch {
            close(fd)
            throw error
        }
    }
}
