import SwiftUI
import UIKit

/// 导入诊断日志：导入没反应时打开这里截图，就能定位断在哪一步。
struct ImportLogView: View {
    @EnvironmentObject var store: LibraryStore
    @State private var copied = false

    var body: some View {
        List {
            Section {
                Button("生成测试音频（自检入库）") {
                    store.makeTestAudio()
                }
                Button(copied ? "日志已复制" : "复制全部日志") {
                    UIPasteboard.general.string =
                        store.importLog.joined(separator: "\n")
                    copied = true
                }
                Button("清空日志", role: .destructive) {
                    store.clearImportLog()
                    copied = false
                }
            } footer: {
                Text("导入没反应时，把这一页截图发出来即可定位。日志只存在本机。")
            }
            Section("记录（新在上）") {
                if store.importLog.isEmpty {
                    Text("暂无记录").foregroundColor(.secondary)
                } else {
                    ForEach(Array(store.importLog.reversed().enumerated()),
                            id: \.offset) { _, line in
                        Text(line)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .navigationTitle("导入日志")
        .navigationBarTitleDisplayMode(.inline)
    }
}
