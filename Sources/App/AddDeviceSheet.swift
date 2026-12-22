// App/AddDeviceSheet.swift — 手动添加连接
import SwiftUI
import Combine

final class AddDeviceSheetModel: ObservableObject {
    @Published var name = ""
    @Published var host = ""
    @Published var port = "3389"
}

struct AddDeviceSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = AddDeviceSheetModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("添加远程连接").font(.headline)

            Form {
                TextField("名称", text: $model.name, prompt: Text("例如：公司服务器"))
                TextField("主机地址", text: $model.host, prompt: Text("IP 或域名"))
                TextField("端口", text: $model.port)
                    .frame(width: 100)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("添加") {
                    let h = model.host.trimmingCharacters(in: .whitespaces)
                    guard !h.isEmpty, let p = Int(model.port), (1...65535).contains(p) else { return }
                    state.addManual(name: model.name.isEmpty ? h : model.name, host: h, port: p)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.host.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}
