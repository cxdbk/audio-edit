import CoreML
import Foundation

/// 人声/背景分离：HTDemucs 人声单轨 CoreML 模型（tlfares/htdemucs-vocals-coreml，
/// MIT），背景 = 原曲 − 人声。
///
/// 重要：该模型 metadata 标注最低 iOS 18（6-bit palettization + iOS18 opset），
/// iOS 16/17 上无法加载，这里做可用性门控并给出明确提示；其余功能不受影响。
/// STFT/iSTFT 用 Vendor/StemDSP（MIT）；归一化按上游 HTDemucs 每段公式在模型外做；
/// 分段 25% 重叠 + 三角权重重叠相加，流式累加，长音频不整曲载入内存。
enum SeparationEngine {
    typealias Progress = @Sendable (Double) -> Void

    static var isSupportedOnThisOS: Bool {
        if #available(iOS 18, *) { return true }
        return false
    }

    private static var cachedModel: MLModel?
    private static let modelLock = NSLock()

    private static func loadModel() throws -> MLModel {
        modelLock.lock()
        defer { modelLock.unlock() }
        if let cachedModel { return cachedModel }
        guard let url = Bundle.main.url(forResource: "Vocals",
                                        withExtension: "mlmodelc") else {
            throw AppError.modelMissing("Vocals.mlmodelc")
        }
        let config = MLModelConfiguration()
        #if targetEnvironment(simulator)
        config.computeUnits = .cpuOnly
        #else
        // Neural Engine 上 fp16 溢出会出 NaN，必须禁用。
        config.computeUnits = .cpuAndGPU
        #endif
        do {
            let model = try MLModel(contentsOf: url, configuration: config)
            cachedModel = model
            return model
        } catch {
            throw AppError.exportFailed("分离模型加载失败：\(error.localizedDescription)")
        }
    }

    static func separate(input: URL, progress: Progress? = nil) async throws -> (URL, URL) {
        guard isSupportedOnThisOS else {
            throw AppError.unsupportedOS(
                "人声/背景分离模型需要 iOS 18 或更高系统，当前系统无法运行；剪辑与人声降噪可正常使用。")
        }
        let model = try loadModel()
        let sampleRate = 44100.0
        let segment = StemDSP.segmentSamples
        let stride = OverlapAdd.stride()
        let weights = OverlapAdd.triangleWeights(segment)

        let reader = try await AudioStreamReader(url: input,
                                                 targetSampleRate: sampleRate,
                                                 targetChannels: 2)
        let estimatedTotal = max(reader.estimatedTotalFrames, 1)
        let estimatedSegments = max((estimatedTotal + stride - 1) / stride, 1)

        let dir = FileManager.default.temporaryDirectory
        let vocalsURL = dir.appendingPathComponent(
            "audioedit-vocals-\(UUID().uuidString).wav")
        let backgroundURL = dir.appendingPathComponent(
            "audioedit-background-\(UUID().uuidString).wav")
        let vocalsWriter = try WAVWriter(url: vocalsURL, sampleRate: sampleRate, channels: 2)
        let backgroundWriter = try WAVWriter(url: backgroundURL,
                                             sampleRate: sampleRate, channels: 2)

        // 输入缓冲：buffer[声道] 从 bufferBase 帧开始。
        var buffer: [[Float]] = [[], []]
        var bufferBase = 0
        var totalRead = 0
        var reachedEOF = false
        // 重叠相加累加器（长度 = segment），flush 后左移 stride。
        var accVocals: [[Float]] = [Array(repeating: 0, count: segment),
                                    Array(repeating: 0, count: segment)]
        var accOriginal: [[Float]] = [Array(repeating: 0, count: segment),
                                      Array(repeating: 0, count: segment)]
        var accWeight: [Float] = Array(repeating: 0, count: segment)
        var flushed = 0
        var segmentsDone = 0
        var nextOffset = 0

        func fillBuffer(until frame: Int) {
            while !reachedEOF, bufferBase + buffer[0].count < frame {
                if let chunk = reader.nextChunk(maxFrames: 32768) {
                    totalRead += chunk[0].count
                    for ch in 0..<2 { buffer[ch].append(contentsOf: chunk[ch]) }
                } else {
                    reachedEOF = true
                }
            }
        }

        func segmentSamples(at offset: Int) -> [[Float]] {
            var result: [[Float]] = []
            for ch in 0..<2 {
                var samples = [Float](repeating: 0, count: segment)
                let start = offset - bufferBase
                let available = buffer[ch].count - start
                let take = min(segment, max(available, 0))
                if take > 0 {
                    samples.replaceSubrange(0..<take,
                                            with: buffer[ch][start..<(start + take)])
                }
                result.append(samples)
            }
            return result
        }

        func flush(frames: Int) throws {
            guard frames > 0 else { return }
            var vocals: [[Float]] = [[], []]
            var background: [[Float]] = [[], []]
            for i in 0..<frames {
                let w = max(accWeight[i], 1e-8)
                for ch in 0..<2 {
                    let v = accVocals[ch][i] / w
                    let o = accOriginal[ch][i] / w
                    vocals[ch].append(v)
                    background[ch].append(DSP.background(mix: o, vocals: v))
                }
            }
            try vocalsWriter.write(vocals)
            try backgroundWriter.write(background)
            flushed += frames
            // 累加器左移 frames，尾部清零。
            for ch in 0..<2 {
                accVocals[ch].removeFirst(frames)
                accVocals[ch] += Array(repeating: 0, count: frames)
                accOriginal[ch].removeFirst(frames)
                accOriginal[ch] += Array(repeating: 0, count: frames)
            }
            accWeight.removeFirst(frames)
            accWeight += Array(repeating: 0, count: frames)
        }

        while true {
            if Task.isCancelled { throw AppError.cancelled }
            fillBuffer(until: nextOffset + segment)
            if reachedEOF, nextOffset >= totalRead { break }
            let samples = segmentSamples(at: nextOffset)
            let vocals = try runSegment(model: model, samples: samples)
            for i in 0..<segment {
                let w = weights[i]
                accWeight[i] += w
                for ch in 0..<2 {
                    accVocals[ch][i] += vocals[ch][i] * w
                    accOriginal[ch][i] += samples[ch][i] * w
                }
            }
            segmentsDone += 1
            progress?(min(Double(segmentsDone) / Double(estimatedSegments), 1))
            nextOffset += stride
            // 丢弃已不需要的输入缓冲（保留下一段起点之后的部分）。
            let drop = nextOffset - bufferBase
            if drop > 0 {
                for ch in 0..<2 {
                    buffer[ch].removeFirst(min(drop, buffer[ch].count))
                }
                bufferBase = nextOffset
            }
            if reachedEOF, nextOffset >= totalRead {
                // 最后一段已处理，flush 剩余全部帧。
                try flush(frames: min(totalRead - flushed, segment))
                break
            } else {
                try flush(frames: stride)
            }
        }
        progress?(1)
        return (vocalsURL, backgroundURL)
    }

    /// 跑一段（343980 采样立体声）→ 人声立体声。
    private static func runSegment(model: MLModel,
                                   samples: [[Float]]) throws -> [[Float]] {
        let segment = StemDSP.segmentSamples
        let bins = StemDSP.bins
        let frames = StemDSP.frames

        // STFT（左右声道），spec 通道序 [Lre, Lim, Rre, Rim]，布局 [bin][frame]。
        let left = StemDSP.stft(samples[0])
        let right = StemDSP.stft(samples[1])
        let specChannels = [left.re, left.im, right.re, right.im]

        // 每段归一化（上游 HTDemucs 公式）：频域与时域各一组 mean/std。
        let (specMean, specStd) = meanStd(specChannels.flatMap { $0 })
        let (mixMean, mixStd) = meanStd(samples.flatMap { $0 })
        let specDenom = Float(1e-5 + specStd)
        let mixDenom = Float(1e-5 + mixStd)

        let mixArray = try makeMultiArray(shape: [1, 2, segment]) { index in
            let ch = index[1], i = index[2]
            return (samples[ch][i] - Float(mixMean)) / mixDenom
        }
        let specArray = try makeMultiArray(shape: [1, 4, bins, frames]) { index in
            let ch = index[1], bin = index[2], frame = index[3]
            return (specChannels[ch][bin * frames + frame] - Float(specMean)) / specDenom
        }

        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "mix": MLFeatureValue(multiArray: mixArray),
            "spec": MLFeatureValue(multiArray: specArray),
        ])
        let output: MLFeatureProvider
        do {
            output = try model.prediction(from: provider)
        } catch {
            throw AppError.exportFailed("分离推理失败：\(error.localizedDescription)")
        }
        guard let freq = output.featureValue(for: "freq")?.multiArrayValue,
              let time = output.featureValue(for: "time")?.multiArrayValue else {
            throw AppError.exportFailed("分离模型输出缺失（freq/time）")
        }

        // 反归一化 + iSTFT + 时域分支。
        var vocals: [[Float]] = []
        for ch in 0..<2 {
            var re = [Float](repeating: 0, count: bins * frames)
            var im = [Float](repeating: 0, count: bins * frames)
            for bin in 0..<bins {
                for frame in 0..<frames {
                    let idx = bin * frames + frame
                    re[idx] = readMultiArray(freq, [0, ch * 2, bin, frame])
                        * Float(specStd) + Float(specMean)
                    im[idx] = readMultiArray(freq, [0, ch * 2 + 1, bin, frame])
                        * Float(specStd) + Float(specMean)
                }
            }
            var wave = StemDSP.istft(re: re, im: im)
            for i in 0..<segment {
                wave[i] += readMultiArray(time, [0, ch, i]) * Float(mixStd)
                    + Float(mixMean)
            }
            vocals.append(wave)
        }
        return vocals
    }

    private static func meanStd(_ values: [Float]) -> (Double, Double) {
        guard !values.isEmpty else { return (0, 1) }
        var sum = 0.0
        for v in values { sum += Double(v) }
        let mean = sum / Double(values.count)
        var sq = 0.0
        for v in values {
            let d = Double(v) - mean
            sq += d * d
        }
        return (mean, (sq / Double(values.count)).squareRoot())
    }

    /// 建 Float16 MLMultiArray 并按 strides 填充（模型入/出均为 Float16）。
    private static func makeMultiArray(shape: [Int],
                                       value: ([Int]) -> Float) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape.map { NSNumber(value: $0) },
                                     dataType: .float16)
        let strides = array.strides.map { $0.intValue }
        let pointer = array.dataPointer.bindMemory(to: UInt16.self,
                                                   capacity: array.count)
        var index = [Int](repeating: 0, count: shape.count)
        func fill(dimension: Int, offset: Int) {
            if dimension == shape.count {
                pointer[offset] = Float16(value(index)).bitPattern
                return
            }
            for i in 0..<shape[dimension] {
                index[dimension] = i
                fill(dimension: dimension + 1,
                     offset: offset + i * strides[dimension])
            }
        }
        fill(dimension: 0, offset: 0)
        return array
    }

    /// 按 strides 读 Float16 MLMultiArray（输出可能有行填充，不能假设稠密）。
    private static func readMultiArray(_ array: MLMultiArray, _ index: [Int]) -> Float {
        let strides = array.strides.map { $0.intValue }
        var offset = 0
        for (i, dim) in index.enumerated() {
            offset += dim * strides[i]
        }
        if array.dataType == .float16 {
            let pointer = array.dataPointer.bindMemory(to: UInt16.self,
                                                       capacity: array.count)
            return Float(Float16(bitPattern: pointer[offset]))
        }
        let pointer = array.dataPointer.bindMemory(to: Float.self,
                                                   capacity: array.count)
        return pointer[offset]
    }
}
