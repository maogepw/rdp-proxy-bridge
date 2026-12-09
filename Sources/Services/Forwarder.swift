// Services/Forwarder.swift
// 单设备 TCP 转发器：本地监听 → 每条连接经 SOCKS5 隧道连到目标，双向透传。
import Foundation
import Darwin

final class Forwarder {
    /// 防环直连固定源端口；PfController 的 pf 规则用 `port != 该值` 排除回流。
    /// 上游代理类型
    enum ProxyKind {
        case socks5
        case http
    }

    static let loopBreakPort = 17890

    let localPort: Int
    let targetHost: String
    let targetPort: Int
    let socksHost: String
    let socksPort: Int
    /// 上游代理类型：socks5（默认）或 http（CONNECT 隧道）
    let proxyKind: ProxyKind

    private var listenFD: Int32 = -1
    private var acceptThread: Thread?
    private var stopped = false
    private let lock = NSLock()
    private var clientFDs: Set<Int32> = []

    // pf 劫持防环：pf 重定向进来的连接 peer ≠ 127.0.0.1。
    // 第 1 条（如 Windows App 被劫持）走 Clash；Clash 若 DIRECT 直连目标会被 pf 弹回成第 2 条，
    // 该回流连接改为 **直连目标且源端口固定 17890**（pf 规则 `port != 17890` 已排除它，不再弹回）。
    // 用户显式连 127.0.0.1:<port> 的连接（peer=127.0.0.1）不受此逻辑影响，永远走 Clash。
    private var redirectedActive = 0

    private(set) var activeConnections = 0
    private(set) var bytesTransferred: UInt64 = 0
    var onError: ((String) -> Void)?

    init(localPort: Int, targetHost: String, targetPort: Int,
         socksHost: String = "127.0.0.1", socksPort: Int,
         proxyKind: ProxyKind = .socks5) {
        self.localPort = localPort
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.socksHost = socksHost
        self.socksPort = socksPort
        self.proxyKind = proxyKind
    }

    // MARK: 生命周期

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw fwdError("socket: \(str(errno))") }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(localPort)).bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let bindRC = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            close(fd); throw fwdError("bind 127.0.0.1:\(localPort): \(str(errno))")
        }
        guard listen(fd, 16) == 0 else {
            close(fd); throw fwdError("listen: \(str(errno))")
        }

        listenFD = fd
        stopped = false

        let t = Thread { [weak self] in self?.acceptLoop() }
        t.name = "fwd-\(localPort)"
        t.start()
        acceptThread = t
    }

    func stop() {
        lock.lock(); stopped = true; lock.unlock()
        if listenFD >= 0 {
            shutdown(listenFD, SHUT_RDWR)
            close(listenFD)
            listenFD = -1
        }
        lock.lock()
        let fds = Array(clientFDs)
        clientFDs.removeAll()
        lock.unlock()
        fds.forEach { shutdown($0, SHUT_RDWR); close($0) }
        activeConnections = 0
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return listenFD >= 0 && !stopped
    }

    private func acceptLoop() {
        while true {
            lock.lock(); let stop = stopped; let lfd = listenFD; lock.unlock()
            if stop || lfd < 0 { break }

            var caddr = sockaddr(); var len = socklen_t(MemoryLayout<sockaddr>.size)
            let cfd = withUnsafeMutablePointer(to: &caddr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(lfd, sa, &len)
                }
            }
            if cfd < 0 {
                if errno == EINTR || errno == EBADF || errno == EINVAL { continue }
                break
            }

            // pf 重定向进来的连接 peer = 本机网卡 IP；用户显式连 127.0.0.1 的 peer = 127.0.0.1
            let peerIsLoopback: Bool
            if caddr.sa_family == sa_family_t(AF_INET) {
                peerIsLoopback = withUnsafePointer(to: &caddr) { p in
                    p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr == inet_addr("127.0.0.1") }
                }
            } else {
                peerIsLoopback = true
            }

            lock.lock(); activeConnections += 1; clientFDs.insert(cfd); lock.unlock()
            let t = Thread { [weak self] in self?.handle(cfd, redirected: !peerIsLoopback) }
            t.start()
        }
    }

    // MARK: 每条连接

    private func handle(_ clientFD: Int32, redirected: Bool) {
        defer { closeClient(clientFD) }

        var up: Int32 = -1
        defer { if up >= 0 { shutdown(up, SHUT_RDWR); close(up) } }

        // 防环决策（见文件头注释）：仅对 pf 重定向连接生效
        var isBounce = false
        var countedRedirect = false
        if redirected {
            lock.lock()
            redirectedActive += 1
            isBounce = redirectedActive >= 2
            lock.unlock()
            countedRedirect = true
        }
        defer {
            if countedRedirect {
                lock.lock(); redirectedActive -= 1; lock.unlock()
            }
        }

        do {
            if isBounce {
                up = try directConnect(srcPort: Forwarder.loopBreakPort)
            } else {
                do {
                    switch proxyKind {
                    case .socks5:
                        up = try Socks5Client.connect(
                            targetHost: targetHost, targetPort: targetPort,
                            proxyHost: socksHost, proxyPort: socksPort)
                    case .http:
                        up = try HttpClient.connect(
                            targetHost: targetHost, targetPort: targetPort,
                            proxyHost: socksHost, proxyPort: socksPort)
                    }
                } catch {
                    // Clash 挂了但 pf 仍在弹流 → 重定向连接兜底直连
                    if redirected {
                        onError?("\(proxyKind == .http ? "HTTP" : "SOCKS") \(socksHost):\(socksPort) 失败(\(error))，重定向连接改直连 \(targetHost):\(targetPort)")
                        up = try directConnect(srcPort: Forwarder.loopBreakPort)
                    } else {
                        throw error
                    }
                }
            }
        } catch {
            onError?("connect \(targetHost):\(targetPort) 失败: \(error)")
            return
        }

        // 任一方向 EOF/结束后立即 shutdown 两端，解除另一方向的阻塞。两个方向都结束（信号×2）
        // 后才返回，由 handle 的 defer 真正 close——避免对仍在被另一线程使用的 fd 提前 close。
        // stop() 关 listenFD/clientFD 也能解除阻塞。
        let a = clientFD, b = up
        let done = DispatchSemaphore(value: 0)
        let pipeDone = {
            shutdown(a, SHUT_RDWR); shutdown(b, SHUT_RDWR)
            done.signal()
        }
        Thread { self.pipe(from: a, to: b); pipeDone() }.start()
        Thread { self.pipe(from: b, to: a); pipeDone() }.start()
        done.wait()
        done.wait()
    }

    /// 单向透传：recv 到 EOF/错误即返回；调用方关闭两端会解除阻塞。
    private func pipe(from src: Int32, to dst: Int32) {
        let bufSize = 8192
        var buf = [UInt8](repeating: 0, count: bufSize)
        while true {
            let n = recv(src, &buf, bufSize, 0)
            if n <= 0 { return }            // EOF 或错误（含 stop 时 fd 被关闭）
            var failed = false
            buf.withUnsafeBytes { raw in
                var off = 0
                while off < n {
                    let w = send(dst, raw.baseAddress!.advanced(by: off), n - off, 0)
                    if w <= 0 { failed = true; return }
                    off += w
                }
            }
            if failed { return }
            lock.lock(); bytesTransferred &+= UInt64(n); lock.unlock()
        }
    }

    /// 直连目标（不经 Clash），源端口固定 srcPort——pf 劫持规则 `port != srcPort` 排除它，防止回流再入环。
    private func directConnect(srcPort: Int) throws -> Int32 {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM,
                             ai_protocol: IPPROTO_TCP, ai_addrlen: 0, ai_canonname: nil,
                             ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        let ga = getaddrinfo(targetHost, String(targetPort), &hints, &res)
        guard ga == 0, let ai = res else {
            throw fwdError("解析 \(targetHost):\(targetPort) 失败: \(String(cString: gai_strerror(ga)))")
        }
        defer { freeaddrinfo(res) }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw fwdError("socket: \(str(errno))") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))

        var la = sockaddr_in()
        la.sin_family = sa_family_t(AF_INET)
        la.sin_port = in_port_t(UInt16(srcPort)).bigEndian
        la.sin_addr.s_addr = INADDR_ANY
        if withUnsafePointer(to: &la, { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }) != 0 {
            // 端口被占（理论不该发生，REUSEPORT 已开）→ 退回随机端口
            var la2 = sockaddr_in()
            la2.sin_family = sa_family_t(AF_INET)
            la2.sin_port = 0
            la2.sin_addr.s_addr = INADDR_ANY
            _ = withUnsafePointer(to: &la2) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }

        var sa = ai.pointee
        let cr = withUnsafePointer(to: &sa) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, ai.pointee.ai_addrlen) }
        }
        if cr != 0 {
            let e = errno
            close(fd)
            throw fwdError("直连 \(targetHost):\(targetPort): \(String(cString: strerror(e)))")
        }
        return fd
    }

    private func closeClient(_ fd: Int32) {
        shutdown(fd, SHUT_RDWR); close(fd)
        lock.lock()
        clientFDs.remove(fd)
        if activeConnections > 0 { activeConnections -= 1 }
        lock.unlock()
    }

    private func fwdError(_ m: String) -> NSError {
        NSError(domain: "Forwarder", code: 1, userInfo: [NSLocalizedDescriptionKey: m])
    }
    private func str(_ e: Int32) -> String { String(cString: strerror(e)) }
}
