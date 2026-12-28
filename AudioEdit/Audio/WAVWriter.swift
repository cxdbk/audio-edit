import AVFoundation
import Foundation
import LAME

/// 流式写 16-bit PCM WAV。输入为每声道 [Float]（-1...1，超限自动截断）。
final class WAVWriter {
    let url: URL
    let sampleRate: Double
    let channels: Int
    private let file: AVAudioFile
    private(set) var framesWritten = 0

    init(url: URL, sampleRate: Double, channels: Int) throws {
        self.url = url
        self.sampleRate = sampleRate
        self.channels = channels
        try? FileManager.default.removeItem(at: url)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        do {
            file = try AVAudioFile(forWriting: url, settings: settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw AppError.cannotWrite(url.lastPathComponent)
        }
    }

    func write(_ chunk: [[Float]]) throws {
        guard let first = chunk.first, !first.isEmpty else { return }
        let frames = first.count
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: sampleRate,
                                         channels: AVAudioChannelCount(channels),
                                         interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(frames)),
              let channelData = buffer.floatChannelData else {
            throw AppError.cannotWrite(url.lastPathComponent)
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        for ch in 0..<channels {
            let src = chunk[min(ch, chunk.count - 1)]
            for i in 0..<frames {
                channelData[ch][i] = DSP.clampSample(src[i])
            }
        }
        do {
            try file.write(from: buffer)
        } catch {
            throw AppError.cannotWrite(url.lastPathComponent)
        }
        framesWritten += frames
    }
}

enum Exporter {
    /// WAV → M4A(AAC)。
    static func exportM4A(from wavURL: URL, to outputURL: URL) async throws {
        try? FileManager.default.removeItem(at: outputURL)
        let asset = AVURLAsset(url: wavURL)
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetAppleM4A) else {
            throw AppError.exportFailed("无法创建 M4A 导出会话")
        }
        session.outputURL = outputURL
        session.outputFileType = .m4a
        await session.export()
        if session.status != .completed {
            throw AppError.exportFailed(session.error?.localizedDescription ?? "未知错误")
        }
    }

    /// WAV → MP3（LAME 3.100，LGPL，见开源许可页）。
    /// 流式分块编码，不整曲载入内存；码率 128/192/320 kbps。
    static func exportMP3(from wavURL: URL, to outputURL: URL,
                          bitrateKbps: Int) async throws {
        let reader = try await AudioStreamReader(url: wavURL)
        guard let gfp = lame_init() else {
            throw AppError.exportFailed("MP3 编码器初始化失败")
        }
        defer { lame_close(gfp) }
        lame_set_in_samplerate(gfp, Int32(reader.sampleRate))
        lame_set_num_channels(gfp, Int32(reader.channels))
        lame_set_brate(gfp, Int32(bitrateKbps))
        lame_set_quality(gfp, 2)
        guard lame_init_params(gfp) >= 0 else {
            throw AppError.exportFailed("MP3 编码参数无效")
        }
        try? FileManager.default.removeItem(at: outputURL)
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: outputURL) else {
            throw AppError.exportFailed("无法创建 MP3 文件")
        }
        defer { try? handle.close() }
        let chunkFrames = 16384
        var mp3Buffer = [UInt8](repeating: 0, count: chunkFrames * 2 + 7200)
        while let chunk = reader.nextChunk(maxFrames: chunkFrames) {
            if Task.isCancelled { throw AppError.cancelled }
            let frames = chunk[0].count
            let left = chunk[0]
            let right = reader.channels > 1 ? chunk[1] : chunk[0]
            let written = left.withUnsafeBufferPointer { l in
                right.withUnsafeBufferPointer { r in
                    mp3Buffer.withUnsafeMutableBufferPointer { out in
                        lame_encode_buffer_ieee_float(
                            gfp, l.baseAddress, r.baseAddress, Int32(frames),
                            out.baseAddress, Int32(out.count))
                    }
                }
            }
            if written < 0 { throw AppError.exportFailed("MP3 编码失败") }
            if written > 0 {
                handle.write(Data(mp3Buffer.prefix(Int(written))))
            }
        }
        let flushed = mp3Buffer.withUnsafeMutableBufferPointer { out in
            lame_encode_flush(gfp, out.baseAddress, Int32(out.count))
        }
        if flushed > 0 {
            handle.write(Data(mp3Buffer.prefix(Int(flushed))))
        }
    }
}
