import AVFoundation
import Foundation

struct AudioInfo {
    let duration: Double          // 秒
    let sampleRate: Double
    let channels: Int
    var estimatedFrames: Int { Int((duration * sampleRate).rounded()) }

    /// 读取音频元信息（时长/采样率/声道）。无音频轨道时抛错。
    static func load(url: URL) async throws -> AudioInfo {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw AppError.noAudioTrack(url.lastPathComponent)
        }
        let duration = try await asset.load(.duration)
        let formats = try await track.load(.formatDescriptions)
        var sampleRate = 44100.0
        var channels = 2
        if let desc = formats.first,
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
            if asbd.mSampleRate > 0 { sampleRate = asbd.mSampleRate }
            if asbd.mChannelsPerFrame > 0 { channels = Int(asbd.mChannelsPerFrame) }
        }
        return AudioInfo(duration: CMTimeGetSeconds(duration),
                         sampleRate: sampleRate, channels: channels)
    }
}

/// 流式解码：用 AVAssetReader 把任意支持格式（mp3/m4a/aac/wav/aiff/flac/alac
/// 及 mp4/mov 的音轨）解成 Float PCM 分块吐出，不整曲载入内存。
/// targetSampleRate/targetChannels 为 nil 时保持源规格；否则由系统转换器重采样/混音。
final class AudioStreamReader {
    let sampleRate: Double
    let channels: Int
    let estimatedTotalFrames: Int

    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private var leftover: [[Float]] = []
    private var finished = false
    private(set) var framesRead = 0

    init(url: URL, targetSampleRate: Double? = nil, targetChannels: Int? = nil) async throws {
        let info = try await AudioInfo.load(url: url)
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw AppError.noAudioTrack(url.lastPathComponent)
        }
        sampleRate = targetSampleRate ?? info.sampleRate
        channels = targetChannels ?? min(info.channels, 2)
        estimatedTotalFrames = Int((info.duration * sampleRate).rounded())

        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
        ]
        if targetSampleRate == nil { settings.removeValue(forKey: AVSampleRateKey) }
        if targetChannels == nil { settings.removeValue(forKey: AVNumberOfChannelsKey) }

        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw AppError.cannotRead(url.lastPathComponent)
        }
        output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AppError.cannotRead(url.lastPathComponent)
        }
        reader.add(output)
        guard reader.startReading() else {
            throw AppError.cannotRead(url.lastPathComponent)
        }
    }

    /// 取下一块（每声道一个 [Float]），最多 maxFrames 帧；结束返回 nil。
    func nextChunk(maxFrames: Int) -> [[Float]]? {
        while leftover.isEmpty || leftover[0].count < maxFrames {
            if finished { break }
            guard let sampleBuffer = output.copyNextSampleBuffer() else {
                finished = true
                break
            }
            append(sampleBuffer)
        }
        guard !leftover.isEmpty, !leftover[0].isEmpty else { return nil }
        let take = min(maxFrames, leftover[0].count)
        var chunk: [[Float]] = []
        chunk.reserveCapacity(channels)
        for ch in 0..<channels {
            chunk.append(Array(leftover[ch].prefix(take)))
            leftover[ch].removeFirst(take)
        }
        framesRead += take
        return chunk
    }

    private func append(_ sampleBuffer: CMSampleBuffer) {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        guard length > 0 else { return }
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { raw -> OSStatus in
            CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length,
                                       destination: raw.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else { return }

        // 实际声道数以样本格式为准（转换器可能改变声道数）。
        var actualChannels = channels
        if let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
           asbd.mChannelsPerFrame > 0 {
            actualChannels = Int(asbd.mChannelsPerFrame)
        }
        let frameCount = length / (MemoryLayout<Float>.size * max(actualChannels, 1))
        guard frameCount > 0 else { return }
        if leftover.isEmpty {
            leftover = Array(repeating: [], count: channels)
        }
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Float.self)
            for frame in 0..<frameCount {
                for ch in 0..<channels {
                    let srcCh = min(ch, actualChannels - 1)
                    leftover[ch].append(samples[frame * actualChannels + srcCh])
                }
            }
        }
    }
}
