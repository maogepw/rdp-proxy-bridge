// App/ContentView.swift — 主界面
import SwiftUI
import AppKit
import Combine

final class ContentViewModel: ObservableObject {
    @Published var showAddSheet = false
    @Published var showLogs = false
}

struct ContentView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    @StateObject private var model = ContentViewModel()

    var body: some View {
        VStack(spacing: 0) {
            clashBar
            Divider()
            deviceList
            Divider()
            bottomBar
        }
        .frame(minWidth: 560, minHeight: 420)
        .onAppear {
            // 把 SwiftUI 的窗口重建能力注入 AppDelegate，替代会弹
            // "No document could be created." 的 newDocument: 兜底。
            if let app = NSApplication.shared.delegate as? AppDelegate {
                app.openMainWindow = { openWindow(id: "main") }
            }
            state.start()
        }
        .onDisappear { state.stop() }
        .sheet(isPresented: $model.showAddSheet) { AddDeviceSheet() }
    }

    // MARK: Clash / 上游代理状态栏

    private var clashBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Circle()
                    .fill(state.clash.status == .connected ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                Text(clashStatusText)
                    .font(.callout)
                if let p = state.clash.socksPort ?? state.clash.mixedPort {
                    Text(verbatim: "\(state.proxyModeAuto ? "自动" : "手动") \(state.proxyModeAuto ? "SOCKS" : (state.proxyKindHTTP ? "HTTP" : "SOCKS")) :\(p)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                } else if !state.proxyModeAuto, let p = Int(state.proxyPortText) {
                    Text(verbatim: "手动 \(state.proxyKindHTTP ? "HTTP" : "SOCKS") :\(p)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { model.showLogs.toggle() } label: {
                    Image(systemName: model.showLogs ? "chevron.up" : "chevron.down")
                }
                .help("日志")
            }
            // 上游代理设置行：自动检测 / 手动（HTTP·SOCKS5 + 端口）
            HStack(spacing: 8) {
                Text("代理")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: Binding(
                    get: { state.proxyModeAuto },
                    set: { newValue in
                        state.proxyModeAuto = newValue
                        state.applyProxySettings()
                        state.restartAllBridges()
                    }
                )) {
                    Text("自动检测 Clash").tag(true)
                    Text("手动设置").tag(false)
                }
                .labelsHidden()
                .frame(width: 140)
                if !state.proxyModeAuto {
                    Picker("", selection: Binding(
                        get: { state.proxyKindHTTP },
                        set: { newValue in
                            state.proxyKindHTTP = newValue
                            state.applyProxySettings()
                            state.restartAllBridges()
                        }
                    )) {
                        Text("SOCKS5").tag(false)
                        Text("HTTP").tag(true)
                    }
                    .labelsHidden()
                    .frame(width: 100)
                    .help("切换协议后自动重启所有运行中的桥")
                    TextField("端口", text: Binding(
                        get: { state.proxyPortText },
                        set: { newValue in
                            // 只允许数字，最多 5 位
                            let digits = newValue.filter { $0.isNumber }
                            guard digits.count <= 5, digits == newValue else { return }
                            state.proxyPortText = newValue
                            state.applyProxySettings()   // 状态栏实时反馈
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
                    .font(.caption.monospaced())
                    // 端口改完停顿 0.8s 自动重启运行中的桥，让它们改用新端口
                    // （逐字输入就重启会反复断连，故 debounce；不必按回车）
                    .onChange(of: state.proxyPortText) { state.schedulePortRestart() }
                }
                Spacer()
            }
            HStack(spacing: 8) {
                Toggle("允许读取 Windows App 连接", isOn: Binding(
                    get: { state.scanWindowsAppEnabled },
                    set: { newValue in state.scanWindowsAppEnabled = newValue }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .help("开启后可自动读取 Windows App 保存的电脑；关闭后不访问其他 App 数据，不会再弹授权框，用手动添加或 .rdp 文件即可")
                Text(state.scanWindowsAppEnabled ? "开启时每次重编重签后 macOS 会重新索要授权" : "已关闭：无需授权，连接来自手动添加 / .rdp")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            // LogPanel 只在 deviceList 的 overlay 里渲染一份（此前此处还有一份 → 双日志窗）
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.bar)
    }

    private var clashStatusText: String {
        switch state.clash.status {
        case .connected:   return "Clash 可用"
        case .configFound: return "Clash 配置已找到，但端口未响应"
        case .notRunning:  return "未检测到 Clash"
        }
    }

    // MARK: 设备列表

    private var deviceList: some View {
        Group {
            if state.devices.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 36)).foregroundStyle(.tertiary)
                    Text("暂无连接").foregroundStyle(.secondary)
                    Text("把 .rdp 放到 ~/Documents/RDP Files，或点右下角「添加」")
                        .font(.caption).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // List(data) 形式（非 List{ForEach}）；不要给行加 .id()——
                // 强制 id 会让 swiftc 构建的行内容错乱（全部渲染成第一行）。
                List(state.devices) { device in
                    DeviceRow(device: device)
                }
                .listStyle(.inset)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if model.showLogs {
                LogPanel(logs: state.logs)
            }
        }
    }

    // MARK: 底部工具栏

    private var bottomBar: some View {
        HStack {
            Button("刷新") { state.refresh() }
                .keyboardShortcut("r", modifiers: .command)
            Toggle(isOn: Binding(
                get: { state.hijackEnabled },
                set: { newValue in
                    DispatchQueue.main.async { state.toggleHijack(on: newValue) }
                }
            )) {
                Label("端口劫持", systemImage: "arrow.triangle.2.circlepath")
                    .font(.callout)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .help("开启后 Windows App 连设备原地址也会被自动重定向进代理桥（pf rdr，需管理员授权）")
            Spacer()
            Button {
                model.showAddSheet = true
            } label: {
                Label("添加连接", systemImage: "plus")
            }
            .keyboardShortcut("n", modifiers: .command)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.bar)
    }
}
