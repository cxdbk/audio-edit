import SwiftUI

@main
struct AudioEditApp: App {
    @StateObject private var store = LibraryStore()
    @State private var externalOpenItem: AudioFileItem?

    var body: some Scene {
        WindowGroup {
            LibraryView(externalOpenItem: $externalOpenItem)
                .environmentObject(store)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    // 其他 App「用 Audio Edit 打开」/ 文件 App 分享导入：
                    // 拷贝进文件库并直接跳到编辑页。
                    if let item = store.importFile(from: url) {
                        externalOpenItem = item
                    }
                }
        }
    }
}
