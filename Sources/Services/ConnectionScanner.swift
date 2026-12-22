// Services/ConnectionScanner.swift
// 连接发现：扫描 .rdp 文件 + Windows App（Microsoft Remote Desktop）内部 Core Data 库。
import Foundation
import SQLite3
import AppKit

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
    /// 最近一次 scanWindowsAppBlocking 的 sqlite open 被 TCC 拒绝（macOS 27.3 起 result=23 立即拒绝、不弹窗）。
    private var windowsAppDenied = false
    /// 本次启动内提权扫描结果缓存：同一次启动里后续 refresh 不再重复弹密码框。
    private var cachedAdminDevices: [RemoteDevice]?
    /// 提权扫描单飞：并发 refresh 只弹一个密码框，其余调用者等结果。
    private let adminGate = NSLock()
    private var adminInFlight = false
    private var adminDoneSem: DispatchSemaphore?

    /// 超时后的孤儿扫描线程完成时回调（即 TCC 授权刚刚放行）。
    var onDelayedScanComplete: (() -> Void)?

    func scanWindowsApp() -> [RemoteDevice] {
        // 上一次扫描还卡在 TCC → 不再起新线程，直接返回空（防止反复 refresh 堆积阻塞线程）。
        scanLock.lock()
        windowsAppDenied = false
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

    /// GUI 扫描入口：先普通读取；若 TCC 拒绝（macOS 27.3 不再弹授权窗），自动提权——
    /// 弹系统密码框（支持 Touch ID），授权后以 root 跑 sqlite3 读库（root 不受 TCC 容器限制）。
    /// 同一次启动内缓存提权结果，后续 refresh 不重复弹密码框；重新启动会再弹。
    func scanWindowsAppAuto() -> [RemoteDevice] {
        let normal = scanWindowsApp()
        if !normal.isEmpty { return normal }
        adminGate.lock()
        let denied = windowsAppDenied
        let cached = cachedAdminDevices
        var waitSem: DispatchSemaphore?
        if denied && cached == nil {
            if adminInFlight {
                waitSem = adminDoneSem
            } else {
                adminInFlight = true
                adminDoneSem = DispatchSemaphore(value: 0)
            }
        }
        adminGate.unlock()
        guard denied else { return normal }
        if let cached {
            AppLog.write("scanWindowsApp: TCC denied → reuse cached admin scan (\(cached.count) devices)")
            return cached
        }
        if let waitSem {
            // 并发 refresh：等第一个密码框出结果，不叠第二个框。
            _ = waitSem.wait(timeout: .now() + 180)
            adminGate.lock(); let c = cachedAdminDevices; adminGate.unlock()
            return c ?? []
        }
        // 助手版本过旧/缺失：ensureHelperCurrent 正在弹安装密码框 → 不叠第二个框，等装完重扫。
        let hv = PfController.helperVersion()
        if hv == nil || hv! < PfController.expectedHelperVersion {
            AppLog.write("scanWindowsApp: TCC denied → helper v\(hv.map(String.init) ?? "none") pending, skip without extra prompt")
            adminGate.lock(); adminInFlight = false; let sem = adminDoneSem; adminDoneSem = nil; adminGate.unlock()
            sem?.signal()
            return []
        }
        // 先走 root 助手（静默）；macOS 27.3 实测助手同样被 TCC 拦，失败转系统弹窗轮询。
        if let dbPath = Self.windowsAppDbCandidates().first(where: { FileManager.default.fileExists(atPath: $0) }),
           case .success(let rows) = PfController.helperScan(dbPath: dbPath) {
            let found = Self.parseDeviceRows(rows)
            AppLog.write("scanWindowsApp: TCC denied → helper root scan ok (\(found.count) devices)")
            adminGate.lock(); cachedAdminDevices = found; adminInFlight = false; let sem = adminDoneSem; adminDoneSem = nil; adminGate.unlock()
            sem?.signal()
            return found
        }
        // 完整流程：reset 失效授权 → 触发访问尝试让系统弹授权框（绕过系统保护=密码）→
        // 轮询等用户操作生效；系统框没弹则 app 自己弹文件夹选择器兜底。
        var found: [RemoteDevice] = []
        var granted = false
        PfController.tccReset()
        scanLock.lock(); windowsAppDenied = false; scanLock.unlock()
        _ = scanWindowsAppBlocking(quiet: true)   // 触发系统授权框
        scanLock.lock(); granted = !windowsAppDenied; scanLock.unlock()
        if !granted {
            AppLog.write("scanWindowsApp: TCC denied → polling for system grant up to 60s")
            for _ in 0..<30 {
                Thread.sleep(forTimeInterval: 2)
                scanLock.lock(); windowsAppDenied = false; scanLock.unlock()
                found = scanWindowsAppBlocking(quiet: true)
                scanLock.lock(); granted = !windowsAppDenied; scanLock.unlock()
                if granted { break }
            }
        }
        if !granted, let url = promptFolderPanel() {
            saveFolderBookmark(url)
            AppLog.write("scanWindowsApp: folder granted via panel: \(url.path)")
            scanLock.lock(); windowsAppDenied = false; scanLock.unlock()
            found = scanWindowsAppBlocking(quiet: true)
            scanLock.lock(); granted = !windowsAppDenied; scanLock.unlock()
        }
        adminGate.lock()
        if granted { cachedAdminDevices = found }
        adminInFlight = false
        let sem = adminDoneSem
        adminDoneSem = nil
        adminGate.unlock()
        sem?.signal()
        AppLog.write(granted ? "scanWindowsApp: grant took effect, \(found.count) devices"
                             : "scanWindowsApp: no grant within window")
        return found
    }

    /// sqlite3 -json 原始行 → [RemoteDevice]（helper scan 与密码框兜底共用）。
    static func parseDeviceRows(_ rows: [[String: Any]]) -> [RemoteDevice] {
        var found: [RemoteDevice] = []
        for row in rows {
            guard let hostField = row["ZHOSTNAME"] as? String, !hostField.isEmpty else { continue }
            let (host, port) = splitHostPort(hostField)
            guard !host.isEmpty else { continue }
            let friendly = row["ZFRIENDLYNAME"] as? String
            let user = row["ZUSERNAME"] as? String
            found.append(RemoteDevice(
                name: (friendly?.isEmpty == false) ? friendly! : host,
                host: host,
                port: port,
                username: (user?.isEmpty == false) ? user : nil,
                source: .windowsApp
            ))
        }
        return found
    }

    /// Windows App 容器库候选路径（普通扫描与提权扫描共用）。
    private static func windowsAppDbCandidates() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            "Library/Containers/com.microsoft.rdc.macos/Data/Library/Application Support/com.microsoft.rdc.macos/com.microsoft.rdc.application-data.sqlite",
            "Library/Group Containers/UBF8T346G9.com.microsoft.rdc/Library/Application Support/com.microsoft.rdc.application-data.sqlite",
        ].map { home.appendingPathComponent($0).path }
    }

    // MARK: - 文件夹授权（powerbox）：系统不自动弹授权框，app 自己弹；选中即授权，bookmark 持久化后续免弹。

    private let folderBookmarkKey = "windowsAppFolderBookmark"

    func savedFolderURL() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: folderBookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if stale { saveFolderBookmark(url) }
        return url
    }

    func saveFolderBookmark(_ url: URL) {
        if let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(data, forKey: folderBookmarkKey)
        }
    }

    /// 候选库路径：已授权文件夹优先，其次默认容器路径。
    private func dbCandidates() -> [String] {
        var list: [String] = []
        if let url = savedFolderURL() {
            // bookmark 可能指向库所在文件夹（直接命中）或容器根（嵌套路径）。
            list.append(url.appendingPathComponent("com.microsoft.rdc.application-data.sqlite").path)
            list.append(url.appendingPathComponent("Data/Library/Application Support/com.microsoft.rdc.macos/com.microsoft.rdc.application-data.sqlite").path)
        }
        list.append(contentsOf: Self.windowsAppDbCandidates())
        return list
    }

    /// 主线程弹文件夹选择器：选中 Windows App 数据文件夹即 powerbox 授权，立即生效。
    private func promptFolderPanel() -> URL? {
        var result: URL?
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.message = "选取 Windows App 的数据文件夹，ProxyBridge 即可读取设备列表（选中后立即生效，无需重启）"
            panel.prompt = "授权"
            let home = FileManager.default.homeDirectoryForCurrentUser
            panel.directoryURL = home.appendingPathComponent("Library/Containers/com.microsoft.rdc.macos/Data/Library/Application Support/com.microsoft.rdc.macos")
            if panel.runModal() == .OK, let url = panel.url { result = url }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 180)
        return result
    }

    /// 真正的库读取（可能被 TCC 授权无限期阻塞；由 scanWindowsApp 的线程调用）。
    /// quiet=true 时不写 AppLog（授权轮询循环每 2s 调一次，避免刷屏）。
    private func scanWindowsAppBlocking(quiet: Bool = false) -> [RemoteDevice] {
        func log(_ m: String) { if !quiet { AppLog.write(m) } }
        guard let dbPath = dbCandidates().first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            log("scanWindowsApp: no candidate db found")
            return []
        }
        log("scanWindowsApp: db found at \(dbPath)")

        var db: OpaquePointer?
        // 普通只读 open：Windows App 的 WAL 锁不阻塞只读打开（实测）；
        // ⚠️ 不能用 immutable=1 —— 它跳过 WAL 恢复，新写入（还在 -wal 里未 checkpoint）的连接会读不到（实测 0 行）。
        // 后台线程 + busy_timeout 兜底；TCC 授权弹窗可能让 open 等待，但不卡主线程。
        let openResult = sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil)
        log("scanWindowsApp: sqlite3_open_v2 result=\(openResult)")
        guard openResult == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            log("scanWindowsApp: open failed: \(msg)")
            if openResult == SQLITE_AUTH || msg.contains("denied") || msg.contains("not authorized") {
                scanLock.lock(); windowsAppDenied = true; scanLock.unlock()
            }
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
        let prepResult = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        log("scanWindowsApp: prepare result=\(prepResult)")
        guard prepResult == SQLITE_OK else {
            log("scanWindowsApp: prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            sqlite3_finalize(stmt)
            return []
        }
        defer { sqlite3_finalize(stmt) }

        var found: [RemoteDevice] = []
        var rowCount = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            rowCount += 1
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
        log("scanWindowsApp: scanned \(rowCount) rows, \(found.count) devices")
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
    func scanAll(includeWindowsApp: Bool = true, autoAdmin: Bool = false) -> [RemoteDevice] {
        var all = includeWindowsApp ? (autoAdmin ? scanWindowsAppAuto() : scanWindowsApp()) : []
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
