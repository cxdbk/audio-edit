import Accelerate
import CoreML
import Foundation

/// 强力人声降噪：DeepFilterNet3 CoreML（ronyfadel/deepfilternet3-coreml，
/// MIT/Apache-2.0，模型最低 iOS 16）。ERB/归一化/mask/deep filtering 全在
/// 图内，Swift 侧只做 960 点 Vorbis 窗 STFT/iSTFT、状态回传与延迟补偿。
/// 约定（据模型 MIL 与参考运行时推导，待真机验证）：
/// - 输入 spec 为未缩放原始 DFT（不乘 wnorm），spec_e 同尺度；
/// - spec_e 对应 2 帧前的输入帧，总延迟 1440 采样，离线处理中完全补偿；
/// - 初始状态：全零 + mean-norm linspace(-60,-90,32) + unit-norm
///   linspace(0.001,0.0001,96)。
/// 立体声双状态串行推理（共享一个 MLModel），流式处理不整曲载入。
enum DeepFilterNetEngine {
    typealias Progress = @Sendable (Double) -> Void

    private static let fftSize = 960
    private static let hop = 480
    private static let bins = 481
    private static let stateSize = 29124

    private static var cachedModel: MLModel?
    private static let modelLock = NSLock()

    private static func loadModel() throws -> MLModel {
        modelLock.lock()
        defer { modelLock.unlock() }
        if let cachedModel { return cachedModel }
        guard let url = Bundle.main.url(forResource: "DeepFilterNet3",
                                        withExtension: "mlmodelc") else {
            throw AppError.modelMissing("DeepFilterNet3.mlmodelc")
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        do {
            let model = try MLModel(contentsOf: url, configuration: config)
            cachedModel = model
            return model
        } catch {
            throw AppError.exportFailed("降噪模型加载失败：\(error.localizedDescription)")
        }
    }

    private static func vorbisWindow() -> [Float] {
        (0..<fftSize).map { i in
            let s = sin(Double.pi * (Double(i) + 0.5) / Double(fftSize))
            return Float(sin(Double.pi / 2 * s * s))
        }
    }

    private static func initialState() throws -> MLMultiArray {
        let state = try MLMultiArray(shape: [NSNumber(value: stateSize)],
                                     dataType: .float32)
        let pointer = state.dataPointer.bindMemory(to: Float.self,
                                                   capacity: stateSize)
        for i in 0..<stateSize { pointer[i] = 0 }
        for i in 0..<32 {
            pointer[i] = Float(-60.0 + (-90.0 + 60.0) * Double(i) / 31.0)
        }
        for i in 0..<96 {
            pointer[32 + i] = Float(0.001 + (0.0001 - 0.001) * Double(i) / 95.0)
        }
        return state
    }

    private final class ChannelState {
        var analysisMem = [Float](repeating: 0, count: hop)
        var synthesisMem = [Float](repeating: 0, count: hop)
        var state: MLMultiArray?
        var frameIndex = 0
    }

    static func denoise(input: URL, strength: Float,
                        progress: Progress? = nil) async throws -> URL {
        let model = try loadModel()
        let sampleRate = 48000.0
        let reader = try await AudioStreamReader(url: input,
                                                 targetSampleRate: sampleRate,
                                                 targetChannels: nil)
        let channels = reader.channels
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("audioedit-dfn-\(UUID().uuidString).wav")
        let writer = try WAVWriter(url: output, sampleRate: sampleRate,
                                   channels: channels)
        let window = vorbisWindow()
        guard let fwd = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(fftSize), .FORWARD),
              let inv = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(fftSize), .INVERSE)
        else {
            throw AppError.exportFailed("降噪 FFT 初始化失败")
        }
        defer {
            vDSP_DFT_DestroySetup(fwd)
            vDSP_DFT_DestroySetup(inv)
        }

        let channelStates = (0..<channels).map { _ in ChannelState() }
        for state in channelStates {
            state.state = try initialState()
        }

        let total = max(reader.estimatedTotalFrames, 1)
        var pending: [[Float]] = Array(repeating: [], count: channels)
        var dryQueue: [[Float]] = Array(repeating: [], count: channels)
        var wetQueue: [[Float]] = Array(repeating: [], count: channels)
        var wetToDrop = hop          // OLA 输出最前面 480 采样丢弃（预滚区）
        var inputFrames = 0
        var emittedFrames = 0

        func emitReady() throws {
            while wetQueue[0].count >= hop, dryQueue[0].count >= hop {
                var out: [[Float]] = []
                for ch in 0..<channels {
                    var channel: [Float] = []
                    channel.reserveCapacity(hop)
                    for i in 0..<hop {
                        channel.append(DSP.mix(original: dryQueue[ch][i],
                                               processed: wetQueue[ch][i],
                                               strength: strength))
                    }
                    out.append(channel)
                    dryQueue[ch].removeFirst(hop)
                    wetQueue[ch].removeFirst(hop)
                }
                try writer.write(out)
                emittedFrames += hop
                progress?(min(Double(emittedFrames) / Double(total), 1))
            }
        }

        // 处理一个 hop（480 采样/声道）；validCount 为真实采样数（尾部补零时小于 hop）。
        func processHop(_ hopSamples: [[Float]], validCount: Int) throws {
            for ch in 0..<channels {
                dryQueue[ch].append(contentsOf: hopSamples[ch].prefix(validCount))
            }
            for ch in 0..<channels {
                let state = channelStates[ch]
                var frame = state.analysisMem + hopSamples[ch]
                state.analysisMem = hopSamples[ch]
                for i in 0..<fftSize { frame[i] *= window[i] }
                var realIn = frame
                var imagIn = [Float](repeating: 0, count: fftSize)
                var realOut = [Float](repeating: 0, count: fftSize)
                var imagOut = [Float](repeating: 0, count: fftSize)
                vDSP_DFT_Execute(fwd, realIn, imagIn, &realOut, &imagOut)

                let spec = try MLMultiArray(shape: [1, 1, bins, 2].map {
                    NSNumber(value: $0)
                }, dataType: .float32)
                let specPointer = spec.dataPointer.bindMemory(
                    to: Float.self, capacity: bins * 2)
                for bin in 0..<bins {
                    specPointer[bin * 2] = realOut[bin]
                    specPointer[bin * 2 + 1] = imagOut[bin]
                }

                let provider = try MLDictionaryFeatureProvider(dictionary: [
                    "spec": MLFeatureValue(multiArray: spec),
                    "state_in": MLFeatureValue(multiArray: state.state!),
                ])
                let result: MLFeatureProvider
                do {
                    result = try model.prediction(from: provider)
                } catch {
                    throw AppError.exportFailed(
                        "降噪推理失败：\(error.localizedDescription)")
                }
                guard let specE = result.featureValue(for: "spec_e")?.multiArrayValue,
                      let stateOut = result.featureValue(for: "state_out")?.multiArrayValue
                else {
                    throw AppError.exportFailed("降噪模型输出缺失（spec_e/state_out）")
                }
                state.state = stateOut
                state.frameIndex += 1
                guard state.frameIndex > 2 else { continue }

                // iSTFT：共轭补全到 960 点，逆 DFT，×1/960，合成窗，OLA。
                let specEPointer = specE.dataPointer.bindMemory(
                    to: Float.self, capacity: bins * 2)
                var freqReal = [Float](repeating: 0, count: fftSize)
                var freqImag = [Float](repeating: 0, count: fftSize)
                for bin in 0..<bins {
                    freqReal[bin] = specEPointer[bin * 2]
                    freqImag[bin] = specEPointer[bin * 2 + 1]
                }
                for bin in 1..<(fftSize - bins + 1) {
                    freqReal[fftSize - bin] = freqReal[bin]
                    freqImag[fftSize - bin] = -freqImag[bin]
                }
                var timeReal = [Float](repeating: 0, count: fftSize)
                var timeImag = [Float](repeating: 0, count: fftSize)
                vDSP_DFT_Execute(inv, freqReal, freqImag, &timeReal, &timeImag)
                var block = [Float](repeating: 0, count: hop)
                for i in 0..<hop {
                    block[i] = state.synthesisMem[i]
                        + timeReal[i] / Float(fftSize) * window[i]
                    state.synthesisMem[i] = timeReal[hop + i]
                        / Float(fftSize) * window[hop + i]
                }
                wetQueue[ch].append(contentsOf: block)
            }
            // 丢弃 OLA 最前面 hop 个采样（与输入开始前的预滚区对应）。
            if wetToDrop > 0, wetQueue[0].count >= wetToDrop {
                for ch in 0..<channels {
                    wetQueue[ch].removeFirst(wetToDrop)
                }
                wetToDrop = 0
            }
            try emitReady()
        }

        func drain(final: Bool) throws {
            while pending[0].count >= hop || (final && !pending[0].isEmpty) {
                if Task.isCancelled { throw AppError.cancelled }
                let take = min(hop, pending[0].count)
                var hopSamples: [[Float]] = []
                for ch in 0..<channels {
                    var samples = Array(pending[ch].prefix(take))
                    pending[ch].removeFirst(take)
                    if samples.count < hop {
                        samples += Array(repeating: 0, count: hop - samples.count)
                    }
                    hopSamples.append(samples)
                }
                try processHop(hopSamples, validCount: take)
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
        // flush：再喂 3 个零 hop，把尾部冲出来。
        let zeros = Array(repeating: [Float](repeating: 0, count: hop),
                          count: channels)
        for _ in 0..<3 {
            try processHop(zeros, validCount: 0)
        }
        // 尾部不足一个 hop 的剩余对齐输出。
        let remaining = min(dryQueue[0].count, wetQueue[0].count,
                            inputFrames - emittedFrames)
        if remaining > 0 {
            var out: [[Float]] = []
            for ch in 0..<channels {
                var channel: [Float] = []
                for i in 0..<remaining {
                    channel.append(DSP.mix(original: dryQueue[ch][i],
                                           processed: wetQueue[ch][i],
                                           strength: strength))
                }
                out.append(channel)
            }
            try writer.write(out)
            emittedFrames += remaining
        }
        progress?(1)
        return output
    }
}
