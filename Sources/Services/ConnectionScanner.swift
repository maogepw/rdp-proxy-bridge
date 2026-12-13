// Services/ConnectionScanner.swift
// 连接发现：扫描 .rdp 文件 + Windows App（Microsoft Remote Desktop）内部 Core Data 库。
import Foundation
import SQLite3

final class ConnectionScanner {
    // 扫描 .rdp 的根目录（可被设置页扩展）。
    var scanRoots: [URL] = {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        return [
            home.appendingPathComponent("Documents/RDP Files"),
            home.appendingPathComponent("Documents"),
            home.appendingPathComponent("Desktop"),
            home.appendingPathComponent("Downloads"),
        ]
    }()

    func scanRdpFiles(maxDepth: Int = 2) -> [RemoteDevice] {
        var found: [RemoteDevice] = []
        var seenHosts = Set<String>()

        for root in scanRoots where FileManager.default.fileExists(atPath: root.path) {
            let urls = rdpUrls(under: root, maxDepth: maxDepth)
            for url in urls {
                guard let dev = RdpParser.parseRdpFile(at: url) else { continue }
                let key = "\(dev.host):\(dev.port)"
                if seenHosts.contains(key) { continue }
                seenHosts.insert(key)
                found.append(dev)
            }
        }
        return found.sorted { $0.displayName < $1.displayName }
    }

    /// Windows App（原 Microsoft Remote Desktop）已保存的电脑。
    /// 数据在 App Sandbox 容器的 Core Data 库 ZBOOKMARKENTITY 表，
    /// ZHOSTNAME 可能形如 "host" 或 "host:port"。只读打开，不碰 WAL。
    ///
    /// ⚠️ TCC（kTCCServiceSystemPolicyAppData）门控 guarded_open_np：首次访问时系统把授权
    /// 请求排进 tccd，无人应答则 open 永久阻塞（实测 2026-12-13 开机：扫描线程 100% 卡在
    /// sqlite3BtreeOpen → unixOpen → guarded_open_np，整条 refresh 管线死亡，
    /// restoreProxyState 不执行 → 无监听、无 pf 规则）。
    /// 因此加硬超时：scanTimeout 秒内不返回即视为"未就绪"返回空数组，由上层用
    /// proxyEnabledMap 兜底恢复桥（AppState.restoreProxyState）。孤儿线程继续等 TCC，
    /// 授权完成后自然结束；若设了 onDelayedScanComplete 则回调 → 上层重扫，真名替换占位行。
    private static let scanTimeout: TimeInterval = 6

    private final class ScanBox {
        var result: [RemoteDevice] = []
        var timedOut = false
    }

    private let scanLock = NSLock()
    private var inFlightScan: ScanBox?

    /// 超时后的孤儿扫描线程完成时回调（即 TCC 授权刚刚放行）。
    var onDelayedScanComplete: (() -> Void)?

    func scanWindowsApp() -> [RemoteDevice] {
        // 上一次扫描还卡在 TCC → 不再起新线程，直接返回空（防止反复 refresh 堆积阻塞线程）。
        scanLock.lock()
        if inFlightScan != nil {
            scanLock.unlock()
            AppLog.write("scanWindowsApp: previous scan still pending (TCC), skip")
            return []
        }
        let box = ScanBox()
        inFlightScan = box
        scanLock.unlock()

        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.result = self.scanWindowsAppBlocking()
            let wasTimedOut: Bool
            self.scanLock.lock()
            if self.inFlightScan === box { self.inFlightScan = nil }
            wasTimedOut = box.timedOut
            self.scanLock.unlock()
            sem.signal()
            if wasTimedOut { self.onDelayedScanComplete?() }
        }
        if sem.wait(timeout: .now() + Self.scanTimeout) == .timedOut {
            scanLock.lock(); box.timedOut = true; scanLock.unlock()
            AppLog.write("scanWindowsApp TIMEOUT after \(Self.scanTimeout)s (TCC pending) — fallback to persisted map")
            return []
        }
        return box.result
    }

    /// 真正的库读取（可能被 TCC 授权无限期阻塞；由 scanWindowsApp 的线程调用）。
    private func scanWindowsAppBlocking() -> [RemoteDevice] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            "Library/Containers/com.microsoft.rdc.macos/Data/Library/Application Support/com.microsoft.rdc.macos/com.microsoft.rdc.application-data.sqlite",
            "Library/Group Containers/UBF8T346G9.com.microsoft.rdc/Library/Application Support/com.microsoft.rdc.application-data.sqlite",
        ]
        guard let dbPath = candidates
            .map({ home.appendingPathComponent($0).path })
            .first(where: { FileManager.default.fileExists(atPath: $0) }) else { return [] }

        var db: OpaquePointer?
        // 普通只读 open：Windows App 的 WAL 锁不阻塞只读打开（实测）；
        // ⚠️ 不能用 immutable=1 —— 它跳过 WAL 恢复，新写入（还在 -wal 里未 checkpoint）的连接会读不到（实测 0 行）。
        // 后台线程 + busy_timeout 兜底；TCC 授权弹窗可能让 open 等待，但不卡主线程。
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close_v2(db)
            return []
        }
        defer { sqlite3_close_v2(db) }
        sqlite3_busy_timeout(db, 500)

        let sql = """
        SELECT b.ZFRIENDLYNAME, b.ZHOSTNAME, c.ZUSERNAME
        FROM ZBOOKMARKENTITY b
        LEFT JOIN ZCREDENTIALENTITY c ON b.ZCREDENTIAL = c.Z_PK
        ORDER BY b.Z_PK;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return []
        }
        defer { sqlite3_finalize(stmt) }

        var found: [RemoteDevice] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let friendly = Self.textCol(stmt, 0)
            guard let hostField = Self.textCol(stmt, 1), !hostField.isEmpty else { continue }
            let user = Self.textCol(stmt, 2)
            let (host, port) = Self.splitHostPort(hostField)
            guard !host.isEmpty else { continue }
            found.append(RemoteDevice(
                name: friendly ?? host,
                host: host,
                port: port,
                username: (user?.isEmpty == false) ? user : nil,
                source: .windowsApp
            ))
        }
        return found
    }

    /// "host" / "host:port" / "[ipv6]:port" → (host, port)，默认 3389。
    static func splitHostPort(_ s: String) -> (String, Int) {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("[") {
            // [::1]:3390 或 [::1]
            if let close = trimmed.firstIndex(of: "]") {
                let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
                let rest = trimmed[trimmed.index(after: close)...]
                if rest.hasPrefix(":"), let p = Int(rest.dropFirst()), (1...65535).contains(p) {
                    return (host, p)
                }
                return (host, 3389)
            }
        }
        if let colon = trimmed.lastIndex(of: ":") {
            let hostPart = String(trimmed[..<colon])
            let portPart = String(trimmed[trimmed.index(after: colon)...])
            if !hostPart.isEmpty, !portPart.isEmpty,
               portPart.allSatisfy(\.isNumber), let p = Int(portPart), (1...65535).contains(p) {
                return (hostPart, p)
            }
        }
        return (trimmed, 3389)
    }

    private static func textCol(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
        guard let c = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: c)
    }

    /// includeWindowsApp=false 时完全不碰 Windows App 沙盒容器，避免触发
    /// macOS 的 "App 想访问其他 App 数据" 授权弹窗（重签名/重编后每次都会弹）。
    func scanAll(includeWindowsApp: Bool = true) -> [RemoteDevice] {
        var all = includeWindowsApp ? scanWindowsApp() : []
        var seen = Set(all.map { "\($0.host):\($0.port)" })
        for d in scanRdpFiles() where !seen.contains("\(d.host):\(d.port)") {
            seen.insert("\(d.host):\(d.port)")
            all.append(d)
        }
        return all.sorted { $0.displayName < $1.displayName }
    }

    // MARK: helpers

    private func rdpUrls(under dir: URL, maxDepth: Int) -> [URL] {
        var out: [URL] = []
        let fm = FileManager.default
        // 逐层遍历，depth 随目录层级递增；不再用 enumerator(at:)（它自身递归，depth 恒为 0，
        // 导致 maxDepth 形同虚设，把 ~/Documents 深层目录里的开发测试 .rdp 也扫进设备列表）。
        var stack: [(URL, Int)] = [(dir, 0)]
        while let (d, depth) = stack.popLast() {
            guard let entries = try? fm.contentsOfDirectory(
                at: d, includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]) else { continue }
            for url in entries {
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    if depth < maxDepth { stack.append((url, depth + 1)) }
                } else if url.pathExtension.lowercased() == "rdp" {
                    out.append(url)
                }
            }
        }
        return out
    }
}
