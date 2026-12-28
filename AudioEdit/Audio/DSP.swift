import Foundation

/// 纯 DSP 逻辑，无 AVFoundation 依赖，便于单元测试。
/// 对应算法已用 Tools/verify_algorithms.py 在本地验证。
enum DSP {

    enum FadeCurve: String, CaseIterable, Identifiable {
        case linear = "线性"
        case equalPower = "等功率"
        var id: String { rawValue }
    }

    /// 第 frame 帧的淡入/淡出增益（0...1）。fadeInFrames/fadeOutFrames 为 0 表示不淡。
    static func fadeGain(frame: Int, totalFrames: Int,
                         fadeInFrames: Int, fadeOutFrames: Int,
                         curve: FadeCurve) -> Float {
        guard totalFrames > 0 else { return 0 }
        var gain: Float = 1
        if fadeInFrames > 0, frame < fadeInFrames {
            let t = Float(frame) / Float(fadeInFrames)
            gain *= curve == .linear ? t : sin(t * .pi / 2)
        }
        if fadeOutFrames > 0, frame >= totalFrames - fadeOutFrames {
            let t = max(Float(totalFrames - 1 - frame) / Float(fadeOutFrames), 0)
            gain *= curve == .linear ? t : sin(t * .pi / 2)
        }
        return gain
    }

    static func dbToLinear(_ db: Float) -> Float {
        pow(10, db / 20)
    }

    /// 降噪强度混合：strength 0=原声，1=全降噪。
    static func mix(original: Float, processed: Float, strength: Float) -> Float {
        let s = min(max(strength, 0), 1)
        return original * (1 - s) + processed * s
    }

    /// 背景声 = 原曲 - 人声。
    static func background(mix: Float, vocals: Float) -> Float {
        mix - vocals
    }

    static func clampSample(_ x: Float) -> Float {
        min(max(x, -1), 1)
    }

    // MARK: - 剪辑帧数（与 EditEngine 的实际处理保持一致）

    static func trimFrameCount(start: Int, end: Int) -> Int { max(end - start, 0) }
    static func deleteFrameCount(total: Int, start: Int, end: Int) -> Int {
        max(total - max(end - start, 0), 0)
    }
    static func splitFrameCounts(total: Int, at: Int) -> (Int, Int) {
        let a = min(max(at, 0), total)
        return (a, total - a)
    }
    static func mergeFrameCount(_ counts: [Int]) -> Int { counts.reduce(0, +) }

    /// 秒转帧（四舍五入），并夹到 [0, total]。
    static func frame(forSeconds seconds: Double, sampleRate: Double, total: Int) -> Int {
        let f = Int((seconds * sampleRate).rounded())
        return min(max(f, 0), total)
    }
}
