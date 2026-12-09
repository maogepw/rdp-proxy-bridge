// Utilities/Socks5Client.swift
// SOCKS5 协议实现：通过 SOCKS5 代理建立到目标 host:port 的 TCP 隧道。
// 纯 POSIX socket，无第三方依赖。
import Foundation
import Darwin

struct Socks5Error: Error, CustomStringConvertible {
    let message: String
    var description: String { "SOCKS5: \(message)" }
    
    static func greetingFailed(_ detail: String) -> Socks5Error { .init(message: "greeting failed: \(detail)") }
    static func connectRejected(_ code: UInt8) -> Socks5Error { .init(message: "connect rejected, status=0x\(String(code, radix: 16))") }
    static func io(_ detail: String) -> Socks5Error { .init(message: "IO error: \(detail)") }
    static func invalidResponse(_ detail: String) -> Socks5Error { .init(message: "invalid response: \(detail)") }
}

enum Socks5Client {
    /// 握手读超时：代理 TCP 可达但上游 dial 挂起时快速失败（触发桥直连回退），不再永久阻塞。
    static let handshakeTimeout: TimeInterval = 10
    /// 通过 SOCKS5 代理连接到目标，返回已握手的 socket fd（调用方负责关闭）。
    static func connect(targetHost: String,
                       targetPort: Int,
                       proxyHost: String = "127.0.0.1",
                       proxyPort: Int,
                       timeout: TimeInterval = 10) throws -> Int32 {
        let fd = try openTCP(host: proxyHost, port: proxyPort, timeout: timeout)
        do {
            try handshake(fd: fd, host: targetHost, port: targetPort)
            // 握手完成 → 清除收发超时（转发阶段 RDP 空闲可远超 10s，由 Forwarder 管理生命周期）
            var zero = timeval(tv_sec: 0, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &zero, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &zero, socklen_t(MemoryLayout<timeval>.size))
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    // MARK: - TCP

    static func openTCP(host: String, port: Int, timeout: TimeInterval) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Socks5Error.io("socket(): \(String(cString: strerror(errno)))") }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port)).bigEndian
        addr.sin_addr = inet_in_addr(host)

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 && errno != EINPROGRESS {
            close(fd)
            throw Socks5Error.io("connect(\(host):\(port)): \(String(cString: strerror(errno)))")
        }

        if rc != 0 { // EINPROGRESS → 等待可写
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pr = poll(&pfd, 1, Int32(timeout * 1000))
            if pr <= 0 { close(fd); throw Socks5Error.io("connect timeout") }
            var soErr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len)
            if soErr != 0 { close(fd); throw Socks5Error.io("connect: \(String(cString: strerror(soErr)))") }
        }

        _ = fcntl(fd, F_SETFL, flags) // 恢复阻塞
        // 握手阶段收发超时（数据转发阶段由 Forwarder 管理）
        var tv = timeval(tv_sec: Int(handshakeTimeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    // MARK: - Handshake

    private static func handshake(fd: Int32, host: String, port: Int) throws {
        // 1. greeting: VER=5, NMETHODS=1, METHOD=0 (none)
        try writeAll(fd, [0x05, 0x01, 0x00])
        let greeting = try readExact(fd, 2)
        guard greeting[0] == 0x05 else { throw Socks5Error.invalidResponse("ver=\(greeting[0])") }
        if greeting[1] != 0x00 {
            throw Socks5Error.greetingFailed("server requires method 0x\(String(greeting[1], radix: 16)), only no-auth supported")
        }

        // 2. request: VER=5, CMD=1(CONNECT), RSV=0, ATYP, ADDR, PORT
        var req: [UInt8] = [0x05, 0x01, 0x00]
        if let v4 = ipv4Bytes(host) {
            req.append(0x01); req.append(contentsOf: v4)
        } else {
            let bytes = Array(host.utf8)
            guard bytes.count <= 255 else { throw Socks5Error.io("hostname too long") }
            req.append(0x03); req.append(UInt8(bytes.count)); req.append(contentsOf: bytes)
        }
        req.append(UInt8((port >> 8) & 0xFF))
        req.append(UInt8(port & 0xFF))
        try writeAll(fd, req)

        // 3. response: VER, STATUS, RSV, ATYP, BIND.ADDR(变长), BIND.PORT(2)
        let head = try readExact(fd, 4)
        guard head[0] == 0x05 else { throw Socks5Error.invalidResponse("ver=\(head[0])") }
        if head[1] != 0x00 { throw Socks5Error.connectRejected(head[1]) }

        switch head[3] {
        case 0x01: _ = try readExact(fd, 4 + 2)   // IPv4 + port
        case 0x03:                                   // 域名: 1 字节长度 + 域名 + 2 字节端口
            let lenByte = try readExact(fd, 1)
            _ = try readExact(fd, Int(lenByte[0]) + 2)
        case 0x04: _ = try readExact(fd, 16 + 2)  // IPv6 + port
        default: throw Socks5Error.invalidResponse("atyp=\(head[3])")
        }
    }

    // MARK: - IO helpers

    static func writeAll(_ fd: Int32, _ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { buf in
            var off = 0
            while off < bytes.count {
                let n = send(fd, buf.baseAddress!.advanced(by: off), bytes.count - off, 0)
                if n <= 0 { throw Socks5Error.io("send: \(String(cString: strerror(errno)))") }
                off += n
            }
        }
    }

    static func readExact(_ fd: Int32, _ count: Int) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        var off = 0
        while off < count {
            // 握手响应必须有超时：代理可达但上游 dial 挂起（如服务器防火墙 DROP 出口 IP）时，
            // 无超时 recv 会永久阻塞，桥连接挂死且不触发直连回退（实测 Clash→43.154:33890 DROP）。
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = poll(&pfd, 1, Int32(handshakeTimeout * 1000))
            if pr == 0 { throw Socks5Error.io("handshake read timeout after \(Int(handshakeTimeout))s") }
            if pr < 0 {
                if errno == EINTR { continue }
                throw Socks5Error.io("poll: \(String(cString: strerror(errno)))")
            }
            let n = recv(fd, &out[off], count - off, 0)
            if n == 0 { throw Socks5Error.io("connection closed while reading") }
            if n < 0 {
                if errno == EINTR { continue }
                throw Socks5Error.io("recv: \(String(cString: strerror(errno)))")
            }
            off += n
        }
        return out
    }

    // MARK: - address helpers

    private static func inet_in_addr(_ host: String) -> in_addr {
        var addr = in_addr()
        if inet_pton(AF_INET, host, &addr) == 1 { return addr }
        // 域名 → 解析
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM,
                             ai_protocol: IPPROTO_TCP, ai_addrlen: 0, ai_canonname: nil,
                             ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        if getaddrinfo(host, nil, &hints, &res) == 0, let r = res, r.pointee.ai_family == AF_INET,
           let sa = r.pointee.ai_addr {
            defer { freeaddrinfo(res) }
            return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        }
        return in_addr(s_addr: 0)
    }

    private static func ipv4Bytes(_ host: String) -> [UInt8]? {
        var addr = in_addr()
        guard inet_pton(AF_INET, host, &addr) == 1 else { return nil }
        var v = addr.s_addr
        return withUnsafeBytes(of: &v) { Array($0) }
    }
}
