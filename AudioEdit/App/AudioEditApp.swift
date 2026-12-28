import SwiftUI
import UIKit

/// 分享/「用 Audio Edit 打开」的 UIKit 入口，与 SwiftUI onOpenURL
/// 双路接住（store 内去重），再加 Documents/Inbox 扫描兜底。
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions:
                        [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        LibraryStore.shared.log("App 启动")
        return true
    }

    func application(_ app: UIApplication, open url: URL,
                     options: [UIApplication.OpenURLOptionsKey: Any] = [:])
        -> Bool {
        LibraryStore.shared.handleExternalURL(url, source: "AppDelegate")
        return url.isFileURL
    }
}

@main
struct AudioEditApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = LibraryStore.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environmentObject(store)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    store.handleExternalURL(url, source: "onOpenURL")
                }
                .onChange(of: scenePhase) { phase in
                    if phase == .active {
                        store.importInboxIfNeeded()
                        store.refresh()
                    }
                }
        }
    }
}
