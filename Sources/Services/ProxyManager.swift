// Services/ProxyManager.swift
// 编排：管理所有 Forwarder 的生命周期 + 端口分配 + 偏好持久化。
import Foundation

final class ProxyManager {
    private var forwarders: [UUID: Forwarder] = [:]
    private let allocator = PortAllocator()
    private let detector = ClashDetector()
    private let lock = NSLock()

    private(set) var clash: ClashInfo = ClashInfo()

    var onLog: ((String) -> Void)?

    func refreshClash() -> ClashInfo {
        lock.lock(); clash = detector.detect(); lock.unlock()
        return clash
    }

    /// 为设备开启代理：分配端口、起 Forwarder，回写 device.proxyPort。
    /// preferredLocalPort：恢复场景优先复用原端口（保持 Windows App 里的地址不变）。
    @discardableResult
    func enable(_ device: inout RemoteDevice, preferredLocalPort: Int? = nil) throws -> Int {
        if let existing = forwarders[device.id], existing.isRunning {
            device.proxyPort = existing.localPort
            return existing.localPort
        }
        let clashInfo = refreshClash()
        guard let (socksPort, _) = bestSocks(clashInfo) else {
            throw pmError("Clash 不可用（SOCKS 端口未探到），无法开启代理")
        }
        var port: Int?
        if let p = preferredLocalPort, PortAllocator.isFree(port: p) { port = p }
        if port == nil { port = allocator.allocate() }
        guard let port else {
            throw pmError("无可用本地端口（范围已用尽）")
        }
        let f = Forwarder(localPort: port, targetHost: device.host, targetPort: device.port,
                         socksPort: socksPort)
        f.onError = { [weak self] m in self?.log(m) }
        try f.start()
        lock.lock(); forwarders[device.id] = f; lock.unlock()

        device.proxyEnabled = true
        device.proxyPort = port
        log("已启动: \(device.name) → 127.0.0.1:\(port) → SOCKS:\(socksPort) → \(device.host):\(device.port)")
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

    private func bestSocks(_ info: ClashInfo) -> (Int, ClashInfo.ProxyKind)? {
        if let p = info.socksPort { return (p, .socks5) }
        if let p = info.mixedPort { return (p, .socks5) }
        return nil
    }

    private func log(_ m: String) { onLog?(m) }

    private func pmError(_ m: String) -> NSError {
        NSError(domain: "ProxyManager", code: 1, userInfo: [NSLocalizedDescriptionKey: m])
    }
}
