import AVFoundation
import Foundation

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
    /// WAV → M4A(AAC)。iOS 原生不能编码 MP3，这里不假装支持。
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
}
