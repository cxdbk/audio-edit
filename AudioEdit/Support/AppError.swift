import Foundation

enum AppError: LocalizedError {
    case noAudioTrack(String)
    case cannotRead(String)
    case cannotWrite(String)
    case modelMissing(String)
    case invalidSelection
    case exportFailed(String)
    case cancelled
    case unsupportedOS(String)

    var errorDescription: String? {
        switch self {
        case .noAudioTrack(let name): return "「\(name)」里没有可用的音频轨道，无法处理。"
        case .cannotRead(let name): return "无法读取「\(name)」，文件可能已损坏或格式不支持。"
        case .cannotWrite(let name): return "无法写入「\(name)」，请检查剩余存储空间。"
        case .modelMissing(let name): return "模型文件「\(name)」未打包进 App，请重新安装完整版本。"
        case .invalidSelection: return "选区无效，请先拖动波形两端的把手选一段音频。"
        case .exportFailed(let detail): return "导出失败：\(detail)"
        case .cancelled: return "已取消。"
        case .unsupportedOS(let detail): return detail
        }
    }
}

enum Format {
    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    static func durationPrecise(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00.0" }
        let m = Int(seconds) / 60
        let s = seconds - Double(m * 60)
        return String(format: "%d:%04.1f", m, s)
    }

    static func fileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
