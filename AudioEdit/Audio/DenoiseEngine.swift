import Foundation

/// 人声降噪（RNNoise，xiph/rnnoise，BSD-3）。
/// C 源码在 Vendor/RNNoise，经 bridging header 调用；权重为二进制 blob
/// （Resources/rnnoise_weights.bin，USE_WEIGHTS_FILE 运行时加载）。
/// 48kHz、每帧 480 采样、单声道一个 DenoiseState，立体声双通道。
/// 输入输出为 int16 量级浮点（±32768）；输出延迟 1 帧，这里做对齐：
/// 丢弃首帧输出、末尾补一帧零冲洗，强度混合与干声逐采样对齐。
enum DenoiseEngineKind: String, CaseIterable, Identifiable {
    case deepFilterNet = "强力降噪"
    case rnnoise = "轻量降噪"
    var id: String { rawValue }
}

enum DenoiseEngine {
    typealias Progress = @Sendable (Double) -> Void

    /// 权重 Data 必须保活：rnnoise_model_from_buffer 不拷贝。
    private static var modelData: Data?
    private static var model: OpaquePointer?
    private static let modelLock = NSLock()

    private static func loadModel() throws -> OpaquePointer {
        modelLock.lock()
        defer { modelLock.unlock() }
        if let model { return model }
        guard let url = Bundle.main.url(forResource: "rnnoise_weights",
                                        withExtension: "bin") else {
            throw AppError.modelMissing("rnnoise_weights.bin")
        }
        let data = try Data(contentsOf: url)
        let loaded: OpaquePointer? = data.withUnsafeBytes { raw in
            rnnoise_model_from_buffer(raw.baseAddress, Int32(data.count))
        }
        guard let loaded else {
            throw AppError.exportFailed("降噪模型加载失败")
        }
        modelData = data
        model = loaded
        return loaded
    }

    static func denoiseRNNoise(input: URL, strength: Float,
                               progress: Progress? = nil) async throws -> URL {
        let sampleRate = 48000.0
        let frameSize = 480
        let model = try loadModel()
        let reader = try await AudioStreamReader(url: input,
                                                 targetSampleRate: sampleRate,
                                                 targetChannels: nil)
        let channels = reader.channels
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("audioedit-denoise-\(UUID().uuidString).wav")
        let writer = try WAVWriter(url: output, sampleRate: sampleRate, channels: channels)

        var states: [OpaquePointer?] = []
        for _ in 0..<channels {
            states.append(rnnoise_create(model))
        }
        defer { states.forEach { if let s = $0 { rnnoise_destroy(s) } } }
        guard states.allSatisfy({ $0 != nil }) else {
            throw AppError.exportFailed("降噪引擎初始化失败")
        }

        let total = max(reader.estimatedTotalFrames, 1)
        var pending: [[Float]] = Array(repeating: [], count: channels)
        var dryQueue: [[[Float]]] = []   // 已喂入、等待对齐输出的干声帧
        var isFirstFrame = true
        var emittedFrames = 0
        var inputFrames = 0

        // 处理一帧（不足补零），返回对齐后的输出帧；首帧输出丢弃返回 nil。
        func processFrame(_ frame: [[Float]], validCount: Int) throws -> [[Float]]? {
            var denoised: [[Float]] = []
            for ch in 0..<channels {
                var padded = frame[ch]
                if padded.count < frameSize {
                    padded += Array(repeating: 0, count: frameSize - padded.count)
                }
                let scaled = padded.map { $0 * 32768 }
                var out = [Float](repeating: 0, count: frameSize)
                _ = rnnoise_process_frame(states[ch], &out, scaled)
                denoised.append(out.map { $0 / 32768 })
            }
            if isFirstFrame {
                isFirstFrame = false
                dryQueue.append(frame.map { Array($0.prefix(validCount)) })
                return nil
            }
            let dry = dryQueue.removeFirst()
            dryQueue.append(frame.map { Array($0.prefix(validCount)) })
            var mixed: [[Float]] = []
            for ch in 0..<channels {
                var channel: [Float] = []
                channel.reserveCapacity(dry[ch].count)
                for i in 0..<dry[ch].count {
                    channel.append(DSP.mix(original: dry[ch][i],
                                           processed: denoised[ch][i],
                                           strength: strength))
                }
                mixed.append(channel)
            }
            return mixed
        }

        func drain(final: Bool) throws {
            while pending[0].count >= frameSize || (final && !pending[0].isEmpty) {
                if Task.isCancelled { throw AppError.cancelled }
                let take = min(frameSize, pending[0].count)
                var frame: [[Float]] = []
                for ch in 0..<channels {
                    frame.append(Array(pending[ch].prefix(take)))
                    pending[ch].removeFirst(take)
                }
                if let out = try processFrame(frame, validCount: take) {
                    try writer.write(out)
                    emittedFrames += out[0].count
                    progress?(min(Double(emittedFrames) / Double(total), 1))
                }
            }
        }

        while let chunk = reader.nextChunk(maxFrames: 16384) {
            if Task.isCancelled { throw AppError.cancelled }
            inputFrames += chunk[0].count
            for ch in 0..<channels {
                pending[ch].append(contentsOf: chunk[ch])
            }
            try drain(final: false)
        }
        try drain(final: true)
        // 补一帧零冲洗，把最后一帧干声的降噪结果冲出来。
        if inputFrames > 0 {
            let zeros = Array(repeating: [Float](repeating: 0, count: frameSize),
                              count: channels)
            if let out = try processFrame(zeros, validCount: 0) {
                try writer.write(out)
            }
        }
        progress?(1)
        return output
    }
}
