// Services/ProxyManager.swift
// 编排：管理所有 Forwarder 的生命周期 + 端口分配 + 偏好持久化。
import Foundation

final class ProxyManager {
    private var forwarders: [UUID: Forwarder] = [:]
    private let allocator = PortAllocator()
    private let detector = ClashDetector()
    private let lock = NSLock()

    private(set) var clash: ClashInfo = ClashInfo()

    /// 用户自定义上游代理（nil = 自动检测 Clash）
    var customProxyHost: String?
    var customProxyPort: Int?
    var customProxyKind: Forwarder.ProxyKind?

    var onLog: ((String) -> Void)?

    func refreshClash() -> ClashInfo {
        lock.lock(); clash = detector.detect(); lock.unlock()
        return clash
    }

    /// 解析上游代理（优先用户自定义，其次 Clash 自动检测）
    private func resolveUpstream() throws -> (host: String, port: Int, kind: Forwarder.ProxyKind) {
        if let p = customProxyPort, let k = customProxyKind {
            return (customProxyHost ?? "127.0.0.1", p, k)
        }
        let clashInfo = refreshClash()
        if let p = clashInfo.socksPort { return ("127.0.0.1", p, .socks5) }
        if let p = clashInfo.mixedPort { return ("127.0.0.1", p, .socks5) }
        if let p = clashInfo.httpPort { return ("127.0.0.1", p, .http) }
        throw pmError("Clash 不可用（SOCKS/HTTP 端口未探到），无法开启代理")
    }

    /// 为设备开启代理：分配端口、起 Forwarder，回写 device.proxyPort。
    /// preferredLocalPort：恢复场景优先复用原端口（保持 Windows App 里的地址不变）。
    @discardableResult
    func enable(_ device: inout RemoteDevice, preferredLocalPort: Int? = nil) throws -> Int {
        if let existing = forwarders[device.id], existing.isRunning {
            device.proxyPort = existing.localPort
            return existing.localPort
        }
        let upstream = try resolveUpstream()
        var port: Int?
        if let p = preferredLocalPort, PortAllocator.isFree(port: p) { port = p }
        if port == nil { port = allocator.allocate() }
        guard let port else {
            throw pmError("无可用本地端口（范围已用尽）")
        }
        let f = Forwarder(localPort: port, targetHost: device.host, targetPort: device.port,
                         socksHost: upstream.host, socksPort: upstream.port,
                         proxyKind: upstream.kind)
        f.onError = { [weak self] m in self?.log(m) }
        try f.start()
        lock.lock(); forwarders[device.id] = f; lock.unlock()

        device.proxyEnabled = true
        device.proxyPort = port
        let kindLabel = upstream.kind == .http ? "HTTP" : "SOCKS"
        log("已启动: \(device.name) → 127.0.0.1:\(port) → \(kindLabel):\(upstream.port) → \(device.host):\(device.port)")
        return port
    }

    func disable(_ device: inout RemoteDevice) {
        lock.lock(); let f = forwarders.removeValue(forKey: device.id); lock.unlock()
        f?.stop()
        device.proxyEnabled = false
        device.proxyPort = nil
        log("已停止: \(device.name)")
    }

    func stopAll() {
        lock.lock(); let all = forwarders; forwarders = [:]; lock.unlock()
        all.values.forEach { $0.stop() }
    }

    func status(_ id: UUID) -> (running: Bool, active: Int, bytes: UInt64, port: Int)? {
        lock.lock(); let f = forwarders[id]; lock.unlock()
        guard let f else { return nil }
        return (f.isRunning, f.activeConnections, f.bytesTransferred, f.localPort)
    }

    // 当前所有运行中的代理：id -> localPort
    func runningProxies() -> [UUID: Int] {
        lock.lock(); defer { lock.unlock() }
        return forwarders.filter { $0.value.isRunning }.mapValues { $0.localPort }
    }

    // MARK: helpers

    private func log(_ m: String) { onLog?(m) }

    private func pmError(_ m: String) -> NSError {
        NSError(domain: "ProxyManager", code: 1, userInfo: [NSLocalizedDescriptionKey: m])
    }
}
