import Foundation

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

    let folder: URL

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory,
                                                 in: .userDomainMask)[0]
        folder = documents.appendingPathComponent("Audio Edit", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder,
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
    @discardableResult
    func importFile(from source: URL) -> AudioFileItem? {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let destination = uniqueURL(for: source.lastPathComponent)
        do {
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            errorMessage = "导入「\(source.lastPathComponent)」失败：\(error.localizedDescription)"
            return nil
        }
        refresh()
        return items.first { $0.url == destination }
            ?? AudioFileItem(url: destination)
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
}
