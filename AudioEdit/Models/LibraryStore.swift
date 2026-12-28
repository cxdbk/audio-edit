import Foundation
import UniformTypeIdentifiers

struct AudioFileItem: Identifiable, Hashable {
    let url: URL
    var name: String { url.lastPathComponent }
    var baseName: String { url.deletingPathExtension().lastPathComponent }
    var format: String { url.pathExtension.uppercased() }
    var id: String { url.path }
    var size: Int64 = 0
    var duration: Double = 0
    var modified: Date = .distantPast
}

/// 文件库：音频存 Documents/Audio Edit（UIFileSharingEnabled 打开，
/// 文件 App 里可见）。导入一律拷贝进来，源文件不动。
final class LibraryStore: ObservableObject {
    /// 全局单例：AppDelegate / Scene 回调与 SwiftUI 界面共用同一份，
    /// 分享导入在界面还没建好时也能接住。
    static let shared = LibraryStore()

    @Published var items: [AudioFileItem] = []
    @Published var errorMessage: String?
    /// 外部打开导入成功后要跳到的编辑页文件。
    @Published var externalOpenItem: AudioFileItem?
    @Published var isImporting = false
    /// 导入诊断日志（本地文件持久化，用户可截图定位）。
    @Published var importLog: [String] = []

    private var lastExternalURL: (path: String, at: Date)?

    static let supportedExtensions: Set<String> = [
        "mp3", "m4a", "aac", "wav", "aiff", "aif", "flac", "caf", "mp4", "mov", "m4v",
    ]

    /// 文件选择器可选类型：public.audio 之外逐个列明常见扩展名，
    /// 避免 FLAC 等类型在「文件」App 里被置灰点不动。
    static var importableContentTypes: [UTType] {
        var types: [UTType] = [.audio, .movie]
        for ext in supportedExtensions.sorted() {
            if let type = UTType(filenameExtension: ext),
               !types.contains(type) {
                types.append(type)
            }
        }
        return types
    }

    let folder: URL

    init(folder: URL? = nil) {
        if let folder {
            self.folder = folder
        } else {
            let documents = FileManager.default.urls(for: .documentDirectory,
                                                     in: .userDomainMask)[0]
            self.folder = documents.appendingPathComponent("Audio Edit",
                                                           isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.folder,
                                                 withIntermediateDirectories: true)
        loadImportLog()
        refresh()
    }

    // MARK: - 导入诊断日志

    private var logFileURL: URL {
        folder.appendingPathComponent(".import-log.txt")
    }

    private func loadImportLog() {
        guard let text = try? String(contentsOf: logFileURL, encoding: .utf8)
        else { return }
        importLog = text.split(separator: "\n").map(String.init)
    }

    /// 记录一步导入过程。任何线程可调，界面更新切回主线程。
    func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(message)"
        let append = { [weak self] in
            guard let self else { return }
            self.importLog.append(line)
            if self.importLog.count > 300 {
                self.importLog.removeFirst(self.importLog.count - 300)
            }
            try? self.importLog.joined(separator: "\n")
                .write(to: self.logFileURL, atomically: true, encoding: .utf8)
        }
        if Thread.isMainThread { append() }
        else { DispatchQueue.main.async(execute: append) }
    }

    func clearImportLog() {
        importLog = []
        try? FileManager.default.removeItem(at: logFileURL)
        log("日志已清空")
    }

    func refresh() {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles])) ?? []
        var list: [AudioFileItem] = urls
            .filter { Self.supportedExtensions.contains($0.pathExtension.lowercased()) }
            .map { url in
                var item = AudioFileItem(url: url)
                let values = try? url.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey])
                item.size = Int64(values?.fileSize ?? 0)
                item.modified = values?.contentModificationDate ?? .distantPast
                return item
            }
        list.sort { $0.modified > $1.modified }
        items = list
        // 时长异步补齐，避免卡住界面。
        Task { [weak self] in
            guard let self else { return }
            for index in self.items.indices {
                if let info = try? await AudioInfo.load(url: self.items[index].url) {
                    await MainActor.run {
                        if index < self.items.count {
                            self.items[index].duration = info.duration
                        }
                    }
                }
            }
        }
    }

    /// 导入外部文件（文件选择器 / 其他 App「用…打开」），返回库内新文件。
    /// 失败时 errorMessage 必有可见原因，不静默。
    @discardableResult
    func importFile(from source: URL) -> AudioFileItem? {
        log("开始导入 \(source.lastPathComponent)")
        do {
            let destination = try Self.copyImportedFile(from: source,
                                                        toFolder: folder)
            refresh()
            log("导入成功 \(destination.lastPathComponent)，库内共 \(items.count) 个")
            return items.first { $0.url == destination }
                ?? AudioFileItem(url: destination)
        } catch {
            log("导入失败 \(source.lastPathComponent)：\(error.localizedDescription)")
            errorMessage = "导入「\(source.lastPathComponent)」失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// 批量异步导入（文件选择器 / 分享 / Inbox 共用），全程写诊断日志。
    /// completion 在主线程回调 (成功文件, 失败说明)。
    func importFiles(_ urls: [URL], source: String,
                     completion: @escaping ([AudioFileItem], [String]) -> Void) {
        log("\(source)：收到 \(urls.count) 个文件 \(urls.map(\.lastPathComponent).joined(separator: "、"))")
        guard !urls.isEmpty else {
            completion([], ["没有收到文件"])
            return
        }
        isImporting = true
        let folder = self.folder
        Task.detached(priority: .userInitiated) { [weak self] in
            var destinations: [URL] = []
            var failures: [String] = []
            for url in urls {
                do {
                    let destination = try Self.copyImportedFile(from: url,
                                                                toFolder: folder)
                    destinations.append(destination)
                    self?.log("拷贝成功 \(url.lastPathComponent) → \(destination.lastPathComponent)")
                } catch {
                    failures.append("「\(url.lastPathComponent)」\(error.localizedDescription)")
                    self?.log("拷贝失败 \(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isImporting = false
                self.refresh()
                self.log("\(source)：完成，成功 \(destinations.count)，失败 \(failures.count)，库内共 \(self.items.count) 个")
                if !failures.isEmpty {
                    self.errorMessage = "导入失败：\(failures.joined(separator: "；"))"
                }
                let imported = destinations.map { destination in
                    self.items.first { $0.url == destination }
                        ?? AudioFileItem(url: destination)
                }
                completion(imported, failures)
            }
        }
    }

    /// 其他 App「用 Audio Edit 打开」/ 分享导入的统一入口。
    /// onOpenURL 与 AppDelegate 可能重复回调同一 URL，5 秒内去重。
    func handleExternalURL(_ url: URL, source: String) {
        log("\(source)：收到外部打开 \(url.lastPathComponent)")
        guard url.isFileURL else {
            log("\(source)：不是文件 URL，忽略 \(url.absoluteString)")
            return
        }
        if let last = lastExternalURL, last.path == url.path,
           Date().timeIntervalSince(last.at) < 5 {
            log("\(source)：与刚才重复的回调，忽略")
            return
        }
        lastExternalURL = (url.path, Date())
        importFiles([url], source: source) { [weak self] imported, _ in
            if let item = imported.first {
                self?.externalOpenItem = item
            }
        }
    }

    /// LSSupportsOpeningDocumentsInPlace=false 时，系统把分享文件
    /// 拷贝到 Documents/Inbox。启动/回前台时扫一遍兜底导入，
    /// 即使 openURL 回调丢了文件也不会丢。
    func importInboxIfNeeded() {
        let documents = FileManager.default.urls(for: .documentDirectory,
                                                 in: .userDomainMask)[0]
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
        let urls = ((try? FileManager.default.contentsOfDirectory(
            at: inbox, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])) ?? [])
            .filter { Self.supportedExtensions.contains($0.pathExtension.lowercased()) }
        guard !urls.isEmpty else { return }
        log("Inbox 兜底：发现 \(urls.count) 个待导入文件")
        importFiles(urls, source: "Inbox") { imported, _ in
            // 入库成功后删掉 Inbox 里的系统拷贝，避免重复导入。
            for url in urls where imported.contains(where: {
                $0.name == url.lastPathComponent
            }) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// 生成 1 秒测试音入库，验证「入库 + 列表刷新」链路本身通不通。
    @discardableResult
    func makeTestAudio() -> AudioFileItem? {
        log("生成测试音频自检")
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("测试音-\(UUID().uuidString).wav")
        do {
            // AVAudioFile 靠析构落盘，writer 必须先出作用域再拷贝。
            do {
                let writer = try WAVWriter(url: temp, sampleRate: 44100,
                                           channels: 1)
                let frames = 44100
                let samples = (0..<frames).map { i in
                    Float(sin(2 * Double.pi * 440 * Double(i) / 44100) * 0.3)
                }
                try writer.write([samples])
            }
        } catch {
            log("测试音频生成失败：\(error.localizedDescription)")
            errorMessage = "测试音频生成失败：\(error.localizedDescription)"
            return nil
        }
        let item = saveResult(from: temp, suggestedName: "测试音 440Hz.wav")
        try? FileManager.default.removeItem(at: temp)
        log(item != nil ? "测试音频已入库，库内共 \(items.count) 个"
                        : "测试音频入库失败")
        return item
    }

    /// 拷贝导入文件到文件库（可后台线程调用）。
    /// 安全作用域 + NSFileCoordinator 协调读：iCloud 未下载文件会先下载，
    /// 其他 App 共享文件也能读到；不支持的扩展名直接抛错给用户看。
    static func copyImportedFile(from source: URL, toFolder folder: URL) throws -> URL {
        let ext = source.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else {
            throw AppError.cannotRead(source.lastPathComponent)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        // iCloud 文件未下载时先触发下载，协调读会等它就绪。
        if (try? source.resourceValues(forKeys: [.isUbiquitousItemKey]))?
            .isUbiquitousItem == true {
            try? fm.startDownloadingUbiquitousItem(at: source)
        }
        let destination = uniqueURL(in: folder, for: source.lastPathComponent)
        var copyError: Error?
        var coordError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: source,
                                       options: .withoutChanges,
                                       error: &coordError) { coordinated in
            do {
                try fm.copyItem(at: coordinated, to: destination)
            } catch {
                copyError = error
            }
        }
        if let copyError { throw copyError }
        if let coordError { throw coordError }
        guard fm.fileExists(atPath: destination.path) else {
            throw AppError.cannotWrite(source.lastPathComponent)
        }
        return destination
    }

    static func uniqueURL(in folder: URL, for fileName: String) -> URL {
        let fm = FileManager.default
        var candidate = folder.appendingPathComponent(fileName)
        if !fm.fileExists(atPath: candidate.path) { return candidate }
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var index = 2
        while true {
            let name = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            candidate = folder.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            index += 1
        }
    }

    /// 把处理结果（临时文件）存入库，返回库内文件。
    @discardableResult
    func saveResult(from tempURL: URL, suggestedName: String) -> AudioFileItem? {
        let destination = uniqueURL(for: suggestedName)
        do {
            try FileManager.default.copyItem(at: tempURL, to: destination)
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
            return nil
        }
        refresh()
        return items.first { $0.url == destination }
            ?? AudioFileItem(url: destination)
    }

    func delete(_ item: AudioFileItem) {
        do {
            try FileManager.default.removeItem(at: item.url)
            refresh()
        } catch {
            errorMessage = "删除「\(item.name)」失败：\(error.localizedDescription)"
        }
    }

    func rename(_ item: AudioFileItem, to newBaseName: String) {
        let trimmed = newBaseName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let ext = item.url.pathExtension
        let targetName = ext.isEmpty ? trimmed : "\(trimmed).\(ext)"
        guard targetName != item.name else { return }
        let destination = uniqueURL(for: targetName)
        do {
            try FileManager.default.moveItem(at: item.url, to: destination)
            refresh()
        } catch {
            errorMessage = "重命名失败：\(error.localizedDescription)"
        }
    }

    func uniqueURL(for fileName: String) -> URL {
        Self.uniqueURL(in: folder, for: fileName)
    }
}
