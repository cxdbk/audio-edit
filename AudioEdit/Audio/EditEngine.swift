import Foundation

/// 采样级剪辑：全部流式处理（解码分块 → 变换 → 写 WAV），不整曲载入内存。
/// 每个操作输出一个新 WAV 文件；progress 回调 0...1；支持 Task 取消。
enum EditEngine {
    typealias Progress = @Sendable (Double) -> Void
    private static let chunkFrames = 16384

    private static func tempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("audioedit-\(name)-\(UUID().uuidString).wav")
    }

    /// 通用单文件变换：transform(绝对帧号, 采样) -> 新采样；keep 决定帧是否保留。
    private static func process(input: URL, output: URL,
                                keep: (Int) -> Bool,
                                transform: (Int, Float) -> Float,
                                progress: Progress?) async throws -> URL {
        let reader = try await AudioStreamReader(url: input)
        let writer = try WAVWriter(url: output, sampleRate: reader.sampleRate,
                                   channels: reader.channels)
        let total = max(reader.estimatedTotalFrames, 1)
        var frameIndex = 0
        while let chunk = reader.nextChunk(maxFrames: chunkFrames) {
            if Task.isCancelled { throw AppError.cancelled }
            let frames = chunk[0].count
            var out: [[Float]] = Array(repeating: [], count: reader.channels)
            for i in 0..<frames {
                let abs = frameIndex + i
                guard keep(abs) else { continue }
                for ch in 0..<reader.channels {
                    out[ch].append(transform(abs, chunk[ch][i]))
                }
            }
            if !out[0].isEmpty { try writer.write(out) }
            frameIndex += frames
            progress?(min(Double(frameIndex) / Double(total), 1))
        }
        progress?(1)
        return output
    }

    /// 转成 WAV（保持原采样率/声道，最多立体声）。
    static func convertToWAV(input: URL, progress: Progress? = nil) async throws -> URL {
        try await process(input: input, output: tempURL("convert"),
                          keep: { _ in true }, transform: { _, s in s },
                          progress: progress)
    }

    /// 裁剪：只保留 [start, end) 秒。
    static func trim(input: URL, start: Double, end: Double,
                     progress: Progress? = nil) async throws -> URL {
        let info = try await AudioInfo.load(url: input)
        let total = info.estimatedFrames
        let a = DSP.frame(forSeconds: start, sampleRate: info.sampleRate, total: total)
        let b = DSP.frame(forSeconds: end, sampleRate: info.sampleRate, total: total)
        guard b > a else { throw AppError.invalidSelection }
        return try await process(input: input, output: tempURL("trim"),
                                 keep: { $0 >= a && $0 < b },
                                 transform: { _, s in s }, progress: progress)
    }

    /// 删除选区 [start, end) 秒，其余拼接。
    static func deleteRange(input: URL, start: Double, end: Double,
                            progress: Progress? = nil) async throws -> URL {
        let info = try await AudioInfo.load(url: input)
        let total = info.estimatedFrames
        let a = DSP.frame(forSeconds: start, sampleRate: info.sampleRate, total: total)
        let b = DSP.frame(forSeconds: end, sampleRate: info.sampleRate, total: total)
        guard b > a, total - (b - a) > 0 else { throw AppError.invalidSelection }
        return try await process(input: input, output: tempURL("delete"),
                                 keep: { $0 < a || $0 >= b },
                                 transform: { _, s in s }, progress: progress)
    }

    /// 在 at 秒处分割为两个文件。
    static func split(input: URL, at: Double,
                      progress: Progress? = nil) async throws -> (URL, URL) {
        let info = try await AudioInfo.load(url: input)
        let total = info.estimatedFrames
        let cut = DSP.frame(forSeconds: at, sampleRate: info.sampleRate, total: total)
        guard cut > 0, cut < total else { throw AppError.invalidSelection }
        let reader = try await AudioStreamReader(url: input)
        let first = try WAVWriter(url: tempURL("split-a"), sampleRate: reader.sampleRate,
                                  channels: reader.channels)
        let second = try WAVWriter(url: tempURL("split-b"), sampleRate: reader.sampleRate,
                                   channels: reader.channels)
        var frameIndex = 0
        while let chunk = reader.nextChunk(maxFrames: chunkFrames) {
            if Task.isCancelled { throw AppError.cancelled }
            let frames = chunk[0].count
            var outA: [[Float]] = Array(repeating: [], count: reader.channels)
            var outB: [[Float]] = Array(repeating: [], count: reader.channels)
            for i in 0..<frames {
                let target = (frameIndex + i) < cut ? 0 : 1
                for ch in 0..<reader.channels {
                    if target == 0 { outA[ch].append(chunk[ch][i]) }
                    else { outB[ch].append(chunk[ch][i]) }
                }
            }
            if !outA[0].isEmpty { try first.write(outA) }
            if !outB[0].isEmpty { try second.write(outB) }
            frameIndex += frames
            progress?(min(Double(frameIndex) / Double(max(total, 1)), 1))
        }
        progress?(1)
        return (first.url, second.url)
    }

    /// 合并多个文件（统一转 48kHz，声道取各文件最大值、上限立体声）。
    static func merge(inputs: [URL], progress: Progress? = nil) async throws -> URL {
        guard inputs.count >= 2 else { throw AppError.invalidSelection }
        var channels = 1
        var totalDuration = 0.0
        for url in inputs {
            let info = try await AudioInfo.load(url: url)
            channels = max(channels, min(info.channels, 2))
            totalDuration += info.duration
        }
        let sampleRate = 48000.0
        let output = tempURL("merge")
        let writer = try WAVWriter(url: output, sampleRate: sampleRate, channels: channels)
        var doneDuration = 0.0
        for url in inputs {
            let info = try await AudioInfo.load(url: url)
            let reader = try await AudioStreamReader(url: url,
                                                     targetSampleRate: sampleRate,
                                                     targetChannels: channels)
            while let chunk = reader.nextChunk(maxFrames: chunkFrames) {
                if Task.isCancelled { throw AppError.cancelled }
                try writer.write(chunk)
                let frac = (doneDuration + Double(reader.framesRead) / sampleRate)
                    / max(totalDuration, 0.001)
                progress?(min(frac, 1))
            }
            doneDuration += info.duration
        }
        progress?(1)
        return output
    }

    /// 音量增益（dB，可正可负；超限部分在写 WAV 时截断）。
    static func gain(input: URL, db: Float, progress: Progress? = nil) async throws -> URL {
        let factor = DSP.dbToLinear(db)
        return try await process(input: input, output: tempURL("gain"),
                                 keep: { _ in true },
                                 transform: { _, s in s * factor }, progress: progress)
    }

    /// 淡入/淡出（秒，曲线可选）。任一为 0 表示该侧不淡。
    static func fade(input: URL, fadeInSeconds: Double, fadeOutSeconds: Double,
                     curve: DSP.FadeCurve, progress: Progress? = nil) async throws -> URL {
        let info = try await AudioInfo.load(url: input)
        let total = info.estimatedFrames
        let fadeIn = Int((fadeInSeconds * info.sampleRate).rounded())
        let fadeOut = Int((fadeOutSeconds * info.sampleRate).rounded())
        return try await process(input: input, output: tempURL("fade"),
                                 keep: { _ in true },
                                 transform: { frame, s in
                                     s * DSP.fadeGain(frame: frame, totalFrames: total,
                                                      fadeInFrames: fadeIn,
                                                      fadeOutFrames: fadeOut,
                                                      curve: curve)
                                 }, progress: progress)
    }

    /// 实时预览渲染：音量 + 淡入淡出单遍完成。
    static func applyEffects(input: URL, gainDB: Float,
                             fadeInSeconds: Double, fadeOutSeconds: Double,
                             curve: DSP.FadeCurve,
                             progress: Progress? = nil) async throws -> URL {
        let info = try await AudioInfo.load(url: input)
        let total = info.estimatedFrames
        let fadeIn = Int((fadeInSeconds * info.sampleRate).rounded())
        let fadeOut = Int((fadeOutSeconds * info.sampleRate).rounded())
        let factor = DSP.dbToLinear(gainDB)
        return try await process(input: input, output: tempURL("preview"),
                                 keep: { _ in true },
                                 transform: { frame, s in
                                     s * factor * DSP.fadeGain(
                                        frame: frame, totalFrames: total,
                                        fadeInFrames: fadeIn,
                                        fadeOutFrames: fadeOut, curve: curve)
                                 }, progress: progress)
    }
}
