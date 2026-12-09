// App/ContentView.swift — 主界面
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var state: AppState
    @State private var showAddSheet = false
    @State private var showLogs = false

    var body: some View {
        VStack(spacing: 0) {
            clashBar
            Divider()
            deviceList
            Divider()
            bottomBar
        }
        .frame(minWidth: 560, minHeight: 420)
        .onAppear { state.start() }
        .onDisappear { state.stop() }
        .sheet(isPresented: $showAddSheet) { AddDeviceSheet() }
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
                    Text(verbatim: "SOCKS :\(p)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { showLogs.toggle() } label: {
                    Image(systemName: showLogs ? "chevron.up" : "chevron.down")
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
                    let bridgesBusy = state.devices.contains { $0.proxyEnabled }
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
                    .disabled(bridgesBusy)
                    .help(bridgesBusy ? "有桥在运行时需先全部关闭才能切换" : "")
                    TextField("端口", text: Binding(
                        get: { state.proxyPortText },
                        set: { newValue in
                            state.proxyPortText = newValue
                            state.applyProxySettings()
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
                    .font(.caption.monospaced())
                }
                Spacer()
            }
            if showLogs {
                LogPanel(logs: state.logs)
            }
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
            if showLogs {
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
                showAddSheet = true
            } label: {
                Label("添加连接", systemImage: "plus")
            }
            .keyboardShortcut("n", modifiers: .command)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.bar)
    }
}
