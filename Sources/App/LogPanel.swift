// App/LogPanel.swift — 浮动日志面板
import SwiftUI

struct LogPanel: View {
    let logs: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption.monospaced())
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: logs.count) {
                    if let last = logs.indices.last { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
        }
        .frame(width: 460, height: 180)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))
        .padding(8)
    }
}
