// App/DeviceRow.swift — 单设备行：名称/地址 + 代理开关 + 本地代理地址（可复制）
import SwiftUI
import Combine

final class DeviceRowModel: ObservableObject {
    @Published var confirmDelete = false
}

struct DeviceRow: View {
    @EnvironmentObject var state: AppState
    let device: RemoteDevice
    @StateObject private var model = DeviceRowModel()

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .foregroundStyle(device.proxyEnabled ? .green : .secondary)

            VStack(alignment: .leading, spacing: 2) {
                Text(device.name.isEmpty ? device.host : device.name)
                    .font(.body)
                Text(device.rdpAddress)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                if device.proxyEnabled, let p = device.proxyPort {
                    HStack(spacing: 4) {
                        Text(verbatim: "→ 127.0.0.1:\(p)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.green)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("127.0.0.1", forType: .string)
                        } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless)
                        .help("复制地址（Windows App 里主机填 127.0.0.1，端口填 \(p)）")
                        Button {
                            exportRdp(port: p)
                        } label: { Image(systemName: "square.and.arrow.up.on.square") }
                        .buttonStyle(.borderless)
                        .help("生成指向 127.0.0.1:\(p) 的 .rdp 并让 Windows App 导入")
                    }
                }
            }

            Spacer()

            if device.proxyEnabled, let st = state.manager.status(device.id) {
                Text("\(st.active) 连接 · \(Self.fmtBytes(st.bytes))")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
            }

            // 仅手动添加的设备可删除（Windows App / .rdp 来源由数据源管理）
            if case .manual = device.source {
                Button {
                    model.confirmDelete = true
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("删除这条手动添加的连接")
                .confirmationDialog("删除“\(device.name.isEmpty ? device.host : device.name)”？", isPresented: $model.confirmDelete) {
                    Button("删除", role: .destructive) { state.remove(device) }
                    Button("取消", role: .cancel) {}
                }
            }

            Toggle("", isOn: Binding(
                get: { device.proxyEnabled },
                set: { newValue in
                    DispatchQueue.main.async { state.toggle(device, on: newValue) }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
        }
        .padding(.vertical, 4)
        // 注意：不要加 .id(state.statusTick)——多行同 id 会让 swiftc 构建的
        // List 行复用错乱（全部渲染成第一行内容）。statusTick 是 @Published，
        // 变化本身就会驱动本行重渲染（body 里读了它）。
    }

    private func exportRdp(port: Int) {
        var dev = device
        dev.proxyPort = port
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let url = try RdpExporter.exportProxyRdp(device: dev, localPort: port)
                DispatchQueue.main.async {
                    state.log("已导出 \(url.lastPathComponent)")
                    if !RdpExporter.openInWindowsApp(url) {
                        state.log("Windows App 打开失败，可手动导入 \(url.path)")
                    }
                }
            } catch {
                DispatchQueue.main.async { state.log("导出失败: \(error.localizedDescription)") }
            }
        }
    }

    static func fmtBytes(_ b: UInt64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var v = Double(b); var i = 0
        while v >= 1024 && i < units.count - 1 { v /= 1024; i += 1 }
        return i == 0 ? "\(b)B" : String(format: "%.1f%@", v, units[i])
    }
}
