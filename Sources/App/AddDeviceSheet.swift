// App/AddDeviceSheet.swift — 手动添加连接
import SwiftUI

struct AddDeviceSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var host = ""
    @State private var port = "3389"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("添加远程连接").font(.headline)

            Form {
                TextField("名称", text: $name, prompt: Text("例如：公司服务器"))
                TextField("主机地址", text: $host, prompt: Text("IP 或域名"))
                TextField("端口", text: $port)
                    .frame(width: 100)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("添加") {
                    let h = host.trimmingCharacters(in: .whitespaces)
                    guard !h.isEmpty, let p = Int(port), (1...65535).contains(p) else { return }
                    state.addManual(name: name.isEmpty ? h : name, host: h, port: p)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}
