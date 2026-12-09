// App/ProxyBridgeApp.swift — SwiftUI 入口 + 菜单栏常驻
import SwiftUI
import AppKit
import ServiceManagement

@main
struct ProxyBridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup("RDP Proxy Bridge") {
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

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    private weak var mainWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 单实例保护：重复启动时让已运行实例置前，自己退出（防止双实例抢端口/状态错乱）。
        // 竞态修复：两个实例几乎同时启动时若都"见对方就退"会互杀双双退出——
        // 只有当对方 pid 比自己小（对方更早启动、是正统实例）时才让位；否则对方是竞争中的新实例，由对方退出。
        let mine = NSRunningApplication.current
        for other in NSWorkspace.shared.runningApplications
        where other.bundleIdentifier == mine.bundleIdentifier && other.processIdentifier != mine.processIdentifier && other.processIdentifier < mine.processIdentifier {
            other.activate()
            NSApp.terminate(nil)
            return
        }
        setupStatusItem()
        // SwiftUI 窗口在 didFinishLaunching 之后才建，轮询找主窗口挂 delegate
        for delay in [0.3, 0.8, 1.5, 2.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.adoptMainWindow()
            }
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
        // 先找任何还活着的窗口（含被 orderOut 隐藏的）——绝不新建，
        // 否则 WindowGroup 会再开一个窗口（swiftc 构建下曾出现双窗口）。
        if let w = mainWindow ?? NSApp.windows.first(where: {
            $0.styleMask.contains(.titled) && $0.contentView != nil && !($0 is NSPanel)
        }) {
            mainWindow = w
            w.delegate = self
            w.makeKeyAndOrderFront(nil)
        } else {
            // 窗口被彻底释放的兜底：走 AppKit 的"新建窗口"（WindowGroup 会响应）
            NSApp.sendAction(Selector(("newDocument:")), to: nil, from: nil)
        }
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
        let titled = NSApp.windows.filter {
            $0.styleMask.contains(.titled) && $0.contentView != nil && !($0 is NSPanel)
        }
        if titled.count > 1, let keep = mainWindow ?? titled.first {
            for w in titled where w !== keep { w.close() }
        }
        guard mainWindow == nil else { return }
        NSLog("PB-DEBUG windows: %@", NSApp.windows.map { "\($0.className) titled=\($0.styleMask.contains(.titled)) frame=\($0.frame) visible=\($0.isVisible)" }.joined(separator: " | "))
        if let w = NSApp.windows.first(where: {
            $0.styleMask.contains(.titled) && $0.contentView != nil && !($0 is NSPanel)
        }) {
            mainWindow = w
            w.delegate = self
            w.isRestorable = false  // 防 0×0 frame 被持久化毒化下次启动（配合 Info.plist NSQuitAlwaysKeepsWindows）
            // swiftc 无 Xcode 构建下 SwiftUI 窗口间歇性停在 0×0 未布局状态（实测）：
            // 显式给尺寸并强制上屏，保证窗口一定可见。
            if w.frame.width < 100 || w.frame.height < 100 {
                w.setContentSize(NSSize(width: 900, height: 452))
                w.center()
            }
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        // 隐藏后转 accessory：Dock 图标消失，只留菜单栏入口（常驻托盘的标准体验）
        NSApp.setActivationPolicy(.accessory)
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 不论有无"可见"窗口都走 showMainWindow：它只复用已有窗口、绝不新建
        showMainWindow()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
