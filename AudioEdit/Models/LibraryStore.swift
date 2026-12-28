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
    @Published var items: [AudioFileItem] = []
    @Published var errorMessage: String?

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
        refresh()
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
        do {
            let destination = try Self.copyImportedFile(from: source,
                                                        toFolder: folder)
            refresh()
            return items.first { $0.url == destination }
                ?? AudioFileItem(url: destination)
        } catch {
            errorMessage = "导入「\(source.lastPathComponent)」失败：\(error.localizedDescription)"
            return nil
        }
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
