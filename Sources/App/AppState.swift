// App/AppState.swift — GUI 状态层：串联 Scanner / ProxyManager / ClashDetector。
import Foundation
import AppKit
import Combine

final class AppState: ObservableObject {
    @Published var devices: [RemoteDevice] = []
    @Published var clash: ClashInfo = ClashInfo()
    @Published var logs: [String] = []
    @Published var statusTick = 0          // 周期自增，驱动 UI 刷新转发器统计
    @Published var hijackEnabled = false {  // pf 端口劫持模式
        didSet { UserDefaults.standard.set(hijackEnabled, forKey: "hijackEnabled") }
    }

    // 上游代理：auto = 自动检测 Clash；manual = 用户自选模式+端口
    @Published var proxyModeAuto = true {
        didSet { UserDefaults.standard.set(proxyModeAuto, forKey: "proxyModeAuto") }
    }
    @Published var proxyKindHTTP = false {   // false=SOCKS5, true=HTTP
        didSet { UserDefaults.standard.set(proxyKindHTTP, forKey: "proxyKindHTTP") }
    }
    @Published var proxyPortText = "7890" {
        didSet { UserDefaults.standard.set(proxyPortText, forKey: "proxyPortText") }
    }
    /// 是否允许读取 Windows App（Microsoft Remote Desktop）沙盒容器里的连接列表。
    /// 关闭后完全不触碰别的 App 数据，macOS 就不会再弹
    /// "ProxyBridge 想访问其他 App 的数据"，连接从手动添加 / .rdp 文件来。
    @Published var scanWindowsAppEnabled = false {
        didSet {
            UserDefaults.standard.set(scanWindowsAppEnabled, forKey: "scanWindowsAppEnabled")
            // 立刻重扫一次，勾选/取消后列表同步变化
            refresh()
        }
    }

    let manager = ProxyManager()
    let scanner = ConnectionScanner()
    private var timer: Timer?
    private var portRestartWork: DispatchWorkItem?

    init() {
        manager.onLog = { [weak self] m in self?.log(m) }
        scanner.onDelayedScanComplete = { [weak self] in
            // TCC 授权刚刚放行（超时孤儿扫描完成）→ 重扫，真设备名替换占位行。
            DispatchQueue.main.async { self?.refresh() }
        }
        hijackEnabled = UserDefaults.standard.bool(forKey: "hijackEnabled")
        proxyModeAuto = UserDefaults.standard.object(forKey: "proxyModeAuto") as? Bool ?? true
        proxyKindHTTP = UserDefaults.standard.bool(forKey: "proxyKindHTTP")
        proxyPortText = UserDefaults.standard.string(forKey: "proxyPortText") ?? "7890"
        scanWindowsAppEnabled = UserDefaults.standard.bool(forKey: "scanWindowsAppEnabled")
        applyProxySettings()
        // 退出时清理转发器（commands 闭包不能引用 @StateObject，见 ProxyBridgeApp 注释）
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.stop()
            // 桥已停，残留 rdr 会把设备流量导进不存在的端口 → 必须清
            if PfController.isAnchorInstalled() { _ = PfController.clearRules() }
        }
    }

    /// 把界面上的代理模式/端口应用到 ProxyManager（切换后需重启各桥生效）
    func applyProxySettings() {
        if proxyModeAuto {
            manager.customProxyHost = nil
            manager.customProxyPort = nil
            manager.customProxyKind = nil
        } else {
            let kind: Forwarder.ProxyKind = proxyKindHTTP ? .http : .socks5
            manager.customProxyKind = kind
            manager.customProxyHost = "127.0.0.1"
            manager.customProxyPort = Int(proxyPortText.trimmingCharacters(in: .whitespaces))
        }
        refreshClashStatus()
    }

    /// 手动模式下，状态栏要反映用户自设的代理端口而不是 ClashDetector 的自动探测结果
    /// （mihomo-party 等自定义端口不在 detector 的配置路径/常见端口列表里，自动探测永远"未检测到"）。
    func refreshClashStatus() {
        if !proxyModeAuto, let p = manager.customProxyPort, p > 0 {
            let reachable = NetworkProbe.tcpReachable(port: p)
            var info = ClashInfo()
            if proxyKindHTTP {
                info.httpPort = p
            } else {
                info.socksPort = p
            }
            info.configPath = "手动设置"
            info.status = reachable ? .connected : .configFound
            clash = info
            lastClashStatus = info.status
        } else {
            clash = manager.refreshClash()
            lastClashStatus = clash.status
        }
    }

    func start() {
        guard timer == nil else { return }
        // 启动即保证特权助手为当前版本（旧/缺失时弹一次密码框安装）；
        // 装完后重扫一次，让 Windows App 设备列表静默填充（TCC 拒绝时走助手 root 读库）。
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let before = PfController.helperVersion()
            PfController.ensureHelperCurrent()
            let after = PfController.helperVersion()
            if before != after {
                DispatchQueue.main.async { self.refresh() }
            }
        }
        refresh { _ in
            self.restoreProxyState()
            // 上次异常退出（崩溃/强杀）可能留下指向死桥的 rdr → 启动时静默检测并清理。
            // 仅 hijackEnabled=false 时清理：劫持开着时规则是合法的（helper 开机恢复或 restore 刚下发），
            // 之前无脑清理会把 restore 刚补发的规则删掉（竞态 bug，0连接·0B 的根因之一）。
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self, !self.hijackEnabled, PfController.isAnchorInstalled() else { return }
                if let nat = PfController.currentRules(), nat.contains("rdr") {
                    self.log("⚠️ 检测到残留 pf 规则（上次未正常清理），正在清除…")
                    if case .failure(let e) = PfController.clearRules() {
                        self.log("⚠️ 清理残留 pf 规则失败: \(e.localizedDescription)")
                    }
                }
            }
        }
        // 调试：PB_TEST_ON=设备名 自动打开该设备代理（验证 UI 打开态渲染）
        if let target = ProcessInfo.processInfo.environment["PB_TEST_ON"] {
            refresh { devices in
                if let d = devices.first(where: { $0.name == target }) {
                    self.toggle(d, on: true)
                }
            }
        }
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate(); timer = nil
        manager.stopAll()
    }

    /// 周期：刷新 Clash 状态 + UI tick；Clash 掉线时提示（仅状态变化时提示一次）。
    private var lastClashStatus: ClashInfo.Status = .notRunning
    private func tick() {
        refreshClashStatus()
        if clash.status != lastClashStatus {
            if clash.status == .notRunning || clash.status == .configFound {
                log("⚠️ 代理状态变化: \(clash.status.rawValue)")
            }
            lastClashStatus = clash.status
        }
        statusTick += 1
    }

    /// 端口输入 debounce：停顿 0.8s 后重启所有桥，使新端口生效。
    func schedulePortRestart() {
        portRestartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.proxyModeAuto else { return }
            self.restartAllBridges()
        }
        portRestartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    /// 重新扫描连接列表，保留已有设备的代理状态。
    /// 扫描在后台线程（sqlite/文件 IO 可能阻塞，主线程阻塞会让 SwiftUI 窗口卡在 0×0——实测）。
    func refresh(completion: (([RemoteDevice]) -> Void)? = nil) {
        clash = manager.refreshClash()
        lastClashStatus = clash.status
        let includeWindowsApp = self.scanWindowsAppEnabled
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let discovered = self.scanner.scanAll(includeWindowsApp: includeWindowsApp, autoAdmin: true)
            // 手动设备并入（同 host:port 以扫描到的为准）
            let discoveredKeys = Set(discovered.map { "\($0.host):\($0.port)" })
            let manual = self.loadManualDevices().filter { !discoveredKeys.contains("\($0.host):\($0.port)") }
            DispatchQueue.main.async {
                var old: [String: RemoteDevice] = [:]
                for d in self.devices { old["\(d.host):\(d.port)"] = d }
                self.devices = (discovered + manual).map { d in
                    var m = d
                    if let o = old["\(d.host):\(d.port)"] {
                        m.id = o.id
                        m.proxyEnabled = o.proxyEnabled
                        m.proxyPort = o.proxyPort
                    }
                    return m
                }
                NSLog("PB-DEBUG refresh: %d devices: %@", self.devices.count,
                      self.devices.map { "\($0.name)@http://\($0.host):\($0.port) en=\($0.proxyEnabled) p=\($0.proxyPort.map(String.init) ?? "-")" }.joined(separator: " | "))
                completion?(self.devices)
            }
        }
    }

    /// 手动添加设备。
    func addManual(name: String, host: String, port: Int) {
        var d = RemoteDevice(name: name, host: host, port: port, username: nil, source: .manual)
        d.proxyEnabled = false
        devices.append(d)
        devices.sort { $0.displayName < $1.displayName }
        saveManualDevices()
        log("已添加: \(d.displayName)")
    }

    // MARK: 手动设备持久化（重启/刷新后不丢）

    func loadManualDevices() -> [RemoteDevice] {
        guard let arr = UserDefaults.standard.array(forKey: "manualDevices") as? [[String: String]] else { return [] }
        return arr.compactMap { dict in
            guard let name = dict["name"], let host = dict["host"], let portStr = dict["port"], let port = Int(portStr) else { return nil }
            return RemoteDevice(name: name, host: host, port: port, username: nil, source: .manual)
        }
    }

    private func saveManualDevices() {
        let arr: [[String: String]] = devices.filter { $0.source == .manual }.map {
            ["name": $0.name, "host": $0.host, "port": String($0.port)]
        }
        UserDefaults.standard.set(arr, forKey: "manualDevices")
    }

    /// 上游代理设置变更后重启所有运行中的桥（端口复用，Windows App 地址不变）。
    func restartAllBridges() {
        let running = devices.enumerated().filter { $0.element.proxyEnabled }.map { $0.offset }
        guard !running.isEmpty else { return }
        for idx in running {
            let d = devices[idx]
            manager.disable(&devices[idx])
            do {
                _ = try manager.enable(&devices[idx], preferredLocalPort: d.proxyPort)
            } catch {
                log("⚠️ \(d.name) 重启失败: \(error.localizedDescription)")
            }
        }
        persistProxyState()
        if hijackEnabled { reapplyHijackRules() }
        log("🔁 已按新代理设置重启 \(running.count) 个桥")
    }

    /// 开关某设备的代理。
    func toggle(_ device: RemoteDevice, on: Bool) {
        guard let idx = devices.firstIndex(where: { $0.id == device.id }) else { return }
        if on {
            do {
                let port = try manager.enable(&devices[idx])
                persistProxyState()
                log("✅ \(device.name) → 127.0.0.1:\(port) 已就绪")
            } catch {
                log("❌ \(device.name): \(error.localizedDescription)")
            }
        } else {
            manager.disable(&devices[idx])
            persistProxyState()
        }
        if hijackEnabled { reapplyHijackRules() }
    }

    /// 代理开关持久化：host:port → localPort，重启后自动恢复桥。
    private func persistProxyState() {
        var map: [String: Int] = [:]
        for d in devices where d.proxyEnabled { map["\(d.host):\(d.port)"] = d.proxyPort ?? 0 }
        UserDefaults.standard.set(map, forKey: "proxyEnabledMap")
    }

    private func restoreProxyState() {
        let map = (UserDefaults.standard.dictionary(forKey: "proxyEnabledMap") as? [String: Int]) ?? [:]
        var restored = false
        for d in devices where d.proxyEnabled == false {
            if let lp = map["\(d.host):\(d.port)"], lp > 0 {
                guard let idx = devices.firstIndex(where: { $0.id == d.id }) else { continue }
                do {
                    let port = try manager.enable(&devices[idx], preferredLocalPort: lp)
                    log("🔄 \(devices[idx].name) → 127.0.0.1:\(port) 已恢复")
                    restored = true
                } catch {
                    log("⚠️ \(devices[idx].name) 恢复失败: \(error.localizedDescription)")
                }
            }
        }
        // 兜底：proxyEnabledMap 里没匹配到任何扫描到的设备的条目 → 合成占位设备并恢复桥。
        // 场景：开机时 TCC「访问其他 App 数据」授权未点 → scanWindowsApp 超时返回空 → devices 为空；
        // 没有这段兜底就无监听、无 pf 规则，Windows App 连不上（实测 2026-12-13 开机后故障）。
        // 授权点掉后孤儿扫描完成 → onDelayedScanComplete 触发重扫 → 占位行按 host:port 合并被真名替换。
        let knownKeys = Set(devices.map { "\($0.host):\($0.port)" })
        let synthStart = devices.count
        for (key, lp) in map where lp > 0 && !knownKeys.contains(key) {
            guard let colon = key.lastIndex(of: ":"),
                  let port = Int(key[key.index(after: colon)...]),
                  (1...65535).contains(port) else { continue }
            let host = String(key[..<colon])
            devices.append(RemoteDevice(name: key, host: host, port: port, username: nil, source: .windowsApp))
            let idx = devices.count - 1
            do {
                let p = try manager.enable(&devices[idx], preferredLocalPort: lp)
                log("🔄 \(key) → 127.0.0.1:\(p) 已恢复（设备扫描未就绪，按持久化映射恢复）")
                restored = true
            } catch {
                log("⚠️ \(key) 恢复失败: \(error.localizedDescription)")
            }
        }
        if devices.count > synthStart { devices.sort { $0.displayName < $1.displayName } }
        // 劫持持久化为开：无论是否恢复到设备都重发一次 pf 规则，保证「规则 = 当前启用设备」不变量。
        // （helper 开机会恢复旧 rules.json 快照；若本次没有设备被恢复，旧快照会把流量引到无桥端口 → 拒连。）
        _ = restored
        NSLog("PB-DEBUG restoreProxyState: restored=%d hijack=%d anchor=%d map=%d", restored ? 1 : 0, hijackEnabled ? 1 : 0, PfController.isAnchorInstalled() ? 1 : 0, map.count)
        if hijackEnabled && PfController.isAnchorInstalled() {
            PfController.ensureHelperCurrent()   // app 升级后系统 helper 可能过旧（缺 pf 自愈），静默重装
            reapplyHijackRules()
        }
    }

    // MARK: - pf 劫持模式

    /// 打开/关闭端口劫持。首次开启弹一次管理员密码安装特权助手服务，
    /// 之后全部走助手免密（与 Clash 行为一致）。
    func toggleHijack(on: Bool) {
        if on {
            if !PfController.isHelperReachable() {
                log("🛠 安装特权助手服务（需要一次管理员密码）…")
                NSApp.activate(ignoringOtherApps: true)
                guard PfController.installHelper() else {
                    log("⚠️ 助手服务安装失败或已取消")
                    Self.alert("助手服务未安装", "端口劫持需要特权助手服务。若取消了密码授权，可再次打开开关重试。")
                    return
                }
                log("✅ 助手服务已安装 — 以后不再询问密码")
            }
            PfController.ensureHelperCurrent()   // 升级后旧 helper 缺 pf 自愈，版本过旧时重装
            guard PfController.isAnchorInstalled() || PfController.ensureAnchorInstalled() else {
                log("⚠️ pf anchor 安装失败或已取消")
                Self.alert("pf anchor 未安装", "写入 /etc/pf.conf 锚点需要管理员权限。若取消了密码授权，可再次打开开关重试。")
                return
            }
            reapplyHijackRules()
            hijackEnabled = true
            log("🔌 端口劫持已开启：发往设备地址的流量自动进桥")
        } else {
            let r = PfController.clearRules()
            if case .failure(let e) = r { log("⚠️ 清除 pf 规则失败: \(e.localizedDescription)"); return }
            hijackEnabled = false
            log("🔌 端口劫持已关闭")
        }
    }

    /// 按当前"已开代理"的设备重算 anchor 规则。
    private func reapplyHijackRules() {
        let rules = devices.compactMap { d -> PfRule? in
            guard d.proxyEnabled, let lp = d.proxyPort else { return nil }
            return PfRule(target: d.host, port: d.port, localPort: lp)
        }
        NSLog("PB-DEBUG reapplyHijackRules: %d rules", rules.count)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if case .failure(let e) = PfController.apply(rules: rules) {
                self?.log("⚠️ pf 规则下发失败: \(e.localizedDescription)")
            }
        }
    }

    func remove(_ device: RemoteDevice) {
        if device.proxyEnabled {
            if let idx = devices.firstIndex(where: { $0.id == device.id }) {
                manager.disable(&devices[idx])
            }
        }
        devices.removeAll { $0.id == device.id }
        saveManualDevices()
        persistProxyState()          // 清掉该设备的持久化条目，防止重启后恢复出孤儿桥
        if hijackEnabled { reapplyHijackRules() }  // 同步删除其 pf 规则，防止残留规则劫持已删设备
        log("已移除: \(device.displayName)")
    }

    func log(_ m: String) {
        DispatchQueue.main.async {
            let line = "[\(Self.timeFmt.string(from: Date()))] \(m)"
            self.logs.append(line)
            if self.logs.count > 200 { self.logs.removeFirst(self.logs.count - 200) }
        }
    }

    /// 模态提示（主线程）：用于权限类失败，日志面板收起时用户也能看到原因
    static func alert(_ title: String, _ body: String) {
        DispatchQueue.main.async {
            let a = NSAlert()
            a.alertStyle = .warning
            a.messageText = title
            a.informativeText = body
            a.addButton(withTitle: "好")
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
        }
    }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()
}
