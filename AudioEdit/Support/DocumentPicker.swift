import UIKit
import UniformTypeIdentifiers

/// UIKit 文件选择器，绕开 SwiftUI fileImporter 的呈现/回调被吞问题。
/// asCopy: true 让系统先把选中文件拷贝进 App 沙盒临时目录，
/// 回调拿到的 URL 可直接读，不依赖安全作用域授权。
enum DocumentPickerPresenter {
    private static var retainedDelegate: PickerDelegate?

    static func present(allowsMultiple: Bool = true,
                        onPick: @escaping ([URL]) -> Void,
                        onCancel: @escaping () -> Void,
                        onError: @escaping (String) -> Void) {
        let store = LibraryStore.shared
        store.log("打开文件选择器（UIKit，asCopy）")
        guard let top = topViewController() else {
            store.log("文件选择器打开失败：找不到可呈现的窗口")
            onError("找不到可呈现的窗口，请重启 App 再试。")
            return
        }
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: LibraryStore.importableContentTypes,
            asCopy: true)
        picker.allowsMultipleSelection = allowsMultiple
        picker.shouldShowFileExtensions = true
        let delegate = PickerDelegate { urls in
            DispatchQueue.main.async { retainedDelegate = nil }
            if let urls {
                store.log("文件选择器回调：选中 \(urls.count) 个")
                onPick(urls)
            } else {
                store.log("文件选择器回调：用户取消")
                onCancel()
            }
        }
        retainedDelegate = delegate
        picker.delegate = delegate
        top.present(picker, animated: true) {
            store.log("文件选择器已呈现")
        }
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow }
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

private final class PickerDelegate: NSObject, UIDocumentPickerDelegate {
    private let completion: ([URL]?) -> Void
    private var finished = false

    init(completion: @escaping ([URL]?) -> Void) {
        self.completion = completion
    }

    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        guard !finished else { return }
        finished = true
        completion(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        guard !finished else { return }
        finished = true
        completion(nil)
    }
}
