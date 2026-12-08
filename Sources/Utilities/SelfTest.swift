// Utilities/SelfTest.swift
// Phase 1 端到端自检：不依赖 Clash。
// 拓扑: client → Forwarder(local) → [mock SOCKS5] → [mock echo target] → 回来。
// 验证 SOCKS5 握手 + 双向透传正确。
import Foundation
import Darwin

enum SelfTest {
    static func run() -> Bool {
        do {
            // 1. mock echo target
            let (targetFD, targetPort) = try listenOnEphemeral()
            let targetThread = Thread { acceptThenEcho(targetFD); close(targetFD) }
            targetThread.start()

            // 2. mock SOCKS5 → 转发到 targetPort 后透传
            let (socksFD, socksPort) = try listenOnEphemeral()
            let socksThread = Thread { acceptThenSocksThenRelay(socksFD, realHost: "127.0.0.1", realPort: targetPort) }
            socksThread.start()

            // 3. Forwarder: local → SOCKS(socksPort) → 任意 host（mock 忽略 host，连到 target）
            let localPort = 19000 + Int.random(in: 0..<900)
            let f = Forwarder(localPort: localPort, targetHost: "ignored.test", targetPort: 3389,
                              socksPort: socksPort)
            var fwdErr: String?
            f.onError = { fwdErr = $0 }
            try f.start()
            defer { f.stop() }

            // 4. client 裸 TCP 连 local，发数据，期望原样回
            let conn = try connectLocal(localPort)

            let payload = Array("hello-rdp-bridge-42".utf8)
            try Socks5Client.writeAll(conn, payload)
            let got = try Socks5Client.readExact(conn, payload.count)

            close(conn)
            f.stop()
            shutdown(socksFD, SHUT_RDWR)
            shutdown(targetFD, SHUT_RDWR)

            if got == payload {
                print("selftest: OK — 链路 \(payload.count) 字节回显一致")
                if let e = fwdErr { print("  (转发器告警: \(e))") }
                return true
            } else {
                print("selftest: FAIL — 期望 \(String(decoding: payload, as: UTF8.self))，收到 \(String(decoding: got, as: UTF8.self))")
                if let e = fwdErr { print("  转发器错误: \(e)") }
                return false
            }
        } catch {
            print("selftest: ERROR — \(error)")
            return false
        }
    }

    // MARK: mock 服务器

    private static func acceptThenEcho(_ listenFD: Int32) {
        while true {
            let c = acceptOne(listenFD)
            if c < 0 { return }
            let t = Thread { echoOnce(c); close(c) }
            t.start()
        }
    }

    private static func echoOnce(_ fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { return }
            var failed = false
            buf.withUnsafeBytes { raw in
                var off = 0
                while off < n {
                    let w = send(fd, raw.baseAddress!.advanced(by: off), n - off, 0)
                    if w <= 0 { failed = true; return }
                    off += w
                }
            }
            if failed { return }
        }
    }

    private static func acceptThenSocksThenRelay(_ listenFD: Int32, realHost: String, realPort: Int) {
        while true {
            let c = acceptOne(listenFD)
            if c < 0 { return }
            let t = Thread {
                defer { close(c) }
                // 握手
                guard handshakeSocks(c) else { return }
                // 连真目标（mock 忽略请求里的 host，固定连 echo target）
                let targetFD = connectLocalReal(realHost, realPort)
                guard targetFD >= 0 else { return }
                defer { shutdown(targetFD, SHUT_RDWR); close(targetFD) }
                // 透传两方向
                let done = DispatchSemaphore(value: 0)
                Thread { pipe(c, targetFD); done.signal() }.start()
                Thread { pipe(targetFD, c); done.signal() }.start()
                done.wait(); done.wait()
                shutdown(c, SHUT_RDWR); shutdown(targetFD, SHUT_RDWR)
            }
            t.start()
        }
    }

    // mock socks: 读 greeting + request, 直接回 成功，不连上游（上游已确定）。
    private static func handshakeSocks(_ fd: Int32) -> Bool {
        do {
            let g = try Socks5Client.readExact(fd, 3)   // VER, NMETHODS, METHOD
            guard g[0] == 0x05 else { return false }
            try Socks5Client.writeAll(fd, [0x05, 0x00]) // accept no-auth
            let r = try Socks5Client.readExact(fd, 4)   // VER, CMD, RSV, ATYP
            guard r[0] == 0x05, r[1] == 0x01 else { return false }
            // 读 addr
            switch r[3] {
            case 0x01: _ = try Socks5Client.readExact(fd, 4)
            case 0x03:
                let lenByte = try Socks5Client.readExact(fd, 1)
                _ = try Socks5Client.readExact(fd, Int(lenByte[0]))
            case 0x04: _ = try Socks5Client.readExact(fd, 16)
            default: return false
            }
            _ = try Socks5Client.readExact(fd, 2)        // port
            // 回成功: VER,STATUS,RSV,ATYP(0x01),addr(4),port(2)
            try Socks5Client.writeAll(fd, [0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
            return true
        } catch { return false }
    }

    private static func pipe(_ a: Int32, _ b: Int32) {
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = recv(a, &buf, buf.count, 0)
            if n <= 0 { shutdown(b, SHUT_WR); return }
            var failed = false
            buf.withUnsafeBytes { raw in
                var off = 0
                while off < n {
                    let w = send(b, raw.baseAddress!.advanced(by: off), n - off, 0)
                    if w <= 0 { failed = true; return }
                    off += w
                }
            }
            if failed { return }
        }
    }

    // MARK: socket helpers

    private static func listenOnEphemeral() throws -> (Int32, Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posix("socket") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let bindRC = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else { close(fd); throw posix("bind") }
        guard listen(fd, 16) == 0 else { close(fd); throw posix("listen") }
        var bound = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        let port = Int(UInt16(bigEndian: bound.sin_port))
        return (fd, port)
    }

    private static func acceptOne(_ listenFD: Int32) -> Int32 {
        var addr = sockaddr(); var len = socklen_t(MemoryLayout<sockaddr>.size)
        return withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                accept(listenFD, sa, &len)
            }
        }
    }

    private static func connectLocal(_ port: Int) throws -> Int32 {
        // 裸 TCP 连 127.0.0.1:port（不带 SOCKS）。复用 Socks5Client.openTCP 逻辑——直接复制。
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posix("socket") }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port)).bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 { close(fd); throw posix("connect local \(port)") }
        return fd
    }

    private static func connectLocalReal(_ host: String, _ port: Int) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port)).bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 { close(fd); return -1 }
        return fd
    }

    private static func posix(_ op: String) -> NSError {
        NSError(domain: "SelfTest", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "\(op): \(String(cString: strerror(errno)))"])
    }
}
