// App/ProxyBridgeApp.swift — SwiftUI 入口 + 菜单栏常驻
import SwiftUI
import AppKit
import ServiceManagement

@main
struct ProxyBridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var state = AppState()

    var body: some Scene {
        // id 固定：让 showMainWindow 的 openWindow(id:) 兜底能精确重建这一个窗口
        WindowGroup("RDP Proxy Bridge", id: "main") {
            ContentView()
                .environmentObject(state)
        }
        // macOS 26 beta + swiftc（无 Xcode）下实测两个 SwiftUI bug：
        // `.defaultSize` 或 `.commands` 任一存在都会让窗口变 0×0 不显示。
        // 已用最小样例复现（见 /tmp/swtest/hello11/12.swift）。
        // 窗口尺寸由 ContentView 的 .frame(minWidth:minHeight:) 决定；
        // Cmd+Q 走系统默认退出，清理逻辑挂在 AppState 的 willTerminateNotification。
    }
}

/// 文件日志：NSLog 在 launchd/登录项拉起的进程里实测不进 unified log（0 条），
/// 开机诊断必须写盘。路径 ~/Library/Logs/RDPProxyBridge/app.log
enum AppLog {
    static func write(_ msg: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/RDPProxyBridge", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("app.log")
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm:ss.SSS"
        let line = "\(fmt.string(from: Date())) pid=\(ProcessInfo.processInfo.processIdentifier) \(msg)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            fh.write(data)
        } else {
            try? data.write(to: url)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    // 必须强引用：开机自启时 SwiftUI 可能先建窗再回收，weak 引用会变 nil，
    // 导致 delegate 挂不上、windowShouldClose 不触发、关窗销毁窗口 → Dock 残留。
    private var mainWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLog.write("didFinishLaunching")
        // 单实例保护：重复启动时让已运行实例置前，自己退出（防止双实例抢端口/状态错乱）。
        // 竞态修复：两个实例几乎同时启动时若都"见对方就退"会互杀双双退出——
        // 只有当对方 pid 比自己小（对方更早启动、是正统实例）时才让位；否则对方是竞争中的新实例，由对方退出。
        let mine = NSRunningApplication.current
        for other in NSWorkspace.shared.runningApplications
        where other.bundleIdentifier == mine.bundleIdentifier && other.processIdentifier != mine.processIdentifier && other.processIdentifier < mine.processIdentifier {
            AppLog.write("single-instance: yielding to pid \(other.processIdentifier)")
            other.activate()
            NSApp.terminate(nil)
            return
        }
        setupStatusItem()
        // SwiftUI 窗口在 didFinishLaunching 之后才建。
        // 开机自启时系统忙、窗口可能晚于固定轮询出现，所以除几次即时轮询外，
        // 再监听 NSWindow.didBecomeKeyNotification：窗口一上屏立刻挂 delegate。
        for delay in [0.3, 0.8, 1.5, 2.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.adoptMainWindow()
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let w = note.object as? NSWindow, self?.isMainWindow(w) == true else { return }
            self?.adoptMainWindow()
        }
        // 兜底：开机自启时系统可能不把 open 事件送达 SwiftUI（实测登录项启动后
        // 0 窗口、Dock/菜单点击全空转）。启动 3 秒后仍无主窗口就主动让
        // LaunchServices 重发打开事件，走 reopen→return true 让系统建窗。
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self else { return }
            if NSApp.windows.contains(where: self.isMainWindow) == false {
                AppLog.write("safety-net: no window 3s after launch, re-opening via LaunchServices")
                self.reopenViaLaunchServices()
            }
        }
    }

    /// 让 LaunchServices 向本应用重发打开事件（rapp/oapp）→ applicationShouldHandleReopen
    /// 的 return-true 路径由 AppKit/SwiftUI 自建窗口。不依赖任何视图注入的闭包，
    /// 破解"无窗→无 ContentView→闭包 nil"的死锁。
    private func reopenViaLaunchServices() {
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL,
                                           configuration: NSWorkspace.OpenConfiguration()) { _, err in
            AppLog.write("openApplication callback err=\(String(describing: err))")
        }
    }

    // MARK: - 菜单栏

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "network",
                                     accessibilityDescription: "RDP Proxy Bridge")
        let menu = NSMenu()
        menu.addItem(withTitle: "显示主窗口", action: #selector(showMainWindow), keyEquivalent: "")
        let login = NSMenuItem(title: "开机自启", action: #selector(toggleLoginItem), keyEquivalent: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        // 服务助手卸载入口（放菜单里防误点：点击弹确认框）
        let helper = NSMenuItem(title: "服务助手(卸载)", action: #selector(uninstallHelperItem), keyEquivalent: "")
        menu.addItem(helper)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 RDP Proxy Bridge", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp  // terminate: 在 NSApp 上，不能指 self（否则 validate 失败灰掉）
        menu.addItem(quit)
        menu.items.filter { $0.action != #selector(NSApplication.terminate(_:)) }.forEach { $0.target = self }
        item.menu = menu
        statusItem = item
    }

    @objc private func showMainWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // 先找任何还活着的窗口（含被 orderOut 隐藏的）——绝不盲目新建，
        // 否则 WindowGroup 会再开一个窗口（swiftc 构建下曾出现双窗口）。
        if let w = liveMainWindow() {
            mainWindow = w
            w.delegate = self
            w.makeKeyAndOrderFront(nil)
            AppLog.write("showMainWindow: reused window \(w)")
            return
        }
        // 窗口被彻底释放的兜底：由 SwiftUI 视图注入的 openWindow(id:) 精确重建。
        // 绝不能发 newDocument: —— 本 app 无 document 架构，会弹
        // "No document could be created."（用户实测的 Dock 报错根因）。
        if let reopen = openMainWindow {
            AppLog.write("showMainWindow: no live window, using injected openWindow")
            reopen()
            // 闭包可能是视图销毁后的过期引用，openWindow 静默失败过（实测）：
            // 0.6 秒后仍无窗就改走 LaunchServices 重发打开事件。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self else { return }
                if NSApp.windows.contains(where: self.isMainWindow) == false {
                    AppLog.write("showMainWindow: openWindow did not create window, falling back to LaunchServices")
                    self.reopenViaLaunchServices()
                }
            }
            return
        }
        // 闭包也是 nil（无窗→ContentView 从未出现→onAppear 没跑过）：
        // 改走 LaunchServices 重发打开事件，由系统建窗。
        AppLog.write("showMainWindow: no live window and no closure, re-opening via LaunchServices")
        reopenViaLaunchServices()
    }

    /// SwiftUI 视图通过 @Environment(\.openWindow) 注入的窗口重建闭包
    var openMainWindow: (() -> Void)?

    /// 是否是我们关心的主窗口（与 adoptMainWindow 的判定保持一致）
    func isMainWindow(_ w: NSWindow) -> Bool {
        w.styleMask.contains(.titled) && w.contentView != nil && !(w is NSPanel)
    }

    /// 找出仍活着的主窗口（含被 orderOut 隐藏的）
    private func liveMainWindow() -> NSWindow? {
        if let w = mainWindow, w.contentView != nil { return w }
        return NSApp.windows.first(where: isMainWindow)
    }

    @objc private func toggleLoginItem(_ sender: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
            sender.state = SMAppService.mainApp.status == .enabled ? .on : .off
        } catch {
            NSSound.beep()
        }
    }

    // 卸载特权助手：菜单入口 + 确认框（防误点导致反复弹密码）。
    @objc private func uninstallHelperItem(_ sender: NSMenuItem) {
        let alert = NSAlert()
        alert.messageText = "卸载特权助手？"
        alert.informativeText = "将停止并删除系统服务（pf 规则一并清理）。之后开关劫持会重新弹密码安装助手。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "卸载")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if PfController.uninstallHelper() {
            logHelperResult("✅ 特权助手已卸载")
        } else {
            logHelperResult("❌ 卸载失败（可能已不存在）")
        }
    }

    private func logHelperResult(_ m: String) {
        NSLog("PB-DEBUG helper: %@", m)
    }

    // MARK: - 主窗口：点红叉只隐藏，不销毁（常驻菜单栏体验）

    private func adoptMainWindow() {
        // 去重：swiftc 构建下 WindowGroup 可能开出多个 titled 窗口（实测），
        // 只保留 mainWindow，其余直接关掉。
        let titled = NSApp.windows.filter(isMainWindow)
        // 必须先选好"保留谁"再去重，且只能用仍活着的 mainWindow：
        // 不能去重后再取 titled.first——那个可能正是刚被 close 掉的新窗口（顺序不定）。
        let keep = (mainWindow.flatMap { $0.contentView != nil ? $0 : nil }) ?? titled.first
        AppLog.write("adoptMainWindow: titled=\(titled.count) keep=\(keep.map { "\($0)" } ?? "nil") windows=\(NSApp.windows.map { "\($0.className):titled=\($0.styleMask.contains(.titled)):vis=\($0.isVisible)" }.joined(separator: ","))")
        if titled.count > 1, let keep = keep {
            for w in titled where w !== keep {
                AppLog.write("adoptMainWindow: closing duplicate \(w)")
                w.close()
            }
        }
        // 每次都重新挂 delegate 并刷新强引用（开窗/关窗后 SwiftUI 可能换 delegate）。
        // 不能 guard mainWindow != nil 提前返回——这正是开机自启时 delegate 丢失的根源。
        guard let w = keep, w.contentView != nil else { return }
        if mainWindow !== w {
            mainWindow = w
            w.isRestorable = false  // 防 0×0 frame 被持久化毒化下次启动（配合 Info.plist NSQuitAlwaysKeepsWindows）
        }
        w.delegate = self
        NSLog("PB-DEBUG windows: %@", NSApp.windows.map { "\($0.className) titled=\($0.styleMask.contains(.titled)) frame=\($0.frame) visible=\($0.isVisible)" }.joined(separator: " | "))
        // swiftc 无 Xcode 构建下 SwiftUI 窗口间歇性停在 0×0 未布局状态（实测）：
        // 显式给尺寸并强制上屏，保证窗口一定可见。
        if w.frame.width < 100 || w.frame.height < 100 {
            w.setContentSize(NSSize(width: 900, height: 452))
            w.center()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        AppLog.write("windowShouldClose → orderOut + accessory")
        sender.orderOut(nil)
        // 隐藏后转 accessory：Dock 图标消失，只留菜单栏入口（常驻托盘的标准体验）
        NSApp.setActivationPolicy(.accessory)
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let live = liveMainWindow() != nil
        AppLog.write("reopen hasVisibleWindows=\(flag) live=\(live)")
        if live {
            // 有活窗口（含被 orderOut 隐藏的）：自己显示它，返回 false 阻止
            // SwiftUI WindowGroup 在 reopen 时再建一个新窗口（实测双窗口根因）。
            showMainWindow()
            // reopen 后异步再清理一次：WindowGroup 若抢先建了第二个窗口，延迟关掉。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.adoptMainWindow()
            }
            return false
        }
        // 完全无窗（开机自启首开 / 窗口被销毁）：返回 true 让 AppKit/SwiftUI
        // 自建窗口。之前无条件 return false 把 _reopenWindowsAsNecessary 整个否决，
        // 正是"开机后 Dock/菜单点击都出不来窗口"的根因。
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
