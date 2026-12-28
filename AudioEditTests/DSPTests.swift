import XCTest
@testable import AudioEdit

final class DSPTests: XCTestCase {

    func testFadeEnvelopeLinear() {
        let total = 1000
        XCTAssertEqual(DSP.fadeGain(frame: 0, totalFrames: total,
                                    fadeInFrames: 200, fadeOutFrames: 200,
                                    curve: .linear), 0, accuracy: 0.0001)
        XCTAssertEqual(DSP.fadeGain(frame: 100, totalFrames: total,
                                    fadeInFrames: 200, fadeOutFrames: 200,
                                    curve: .linear), 0.5, accuracy: 0.0001)
        XCTAssertEqual(DSP.fadeGain(frame: 500, totalFrames: total,
                                    fadeInFrames: 200, fadeOutFrames: 200,
                                    curve: .linear), 1, accuracy: 0.0001)
        XCTAssertEqual(DSP.fadeGain(frame: 999, totalFrames: total,
                                    fadeInFrames: 200, fadeOutFrames: 200,
                                    curve: .linear), 0, accuracy: 0.0001)
    }

    func testFadeEnvelopeEqualPower() {
        // 等功率曲线中点增益 = sin(pi/4) ≈ 0.7071
        XCTAssertEqual(DSP.fadeGain(frame: 100, totalFrames: 1000,
                                    fadeInFrames: 200, fadeOutFrames: 0,
                                    curve: .equalPower), 0.7071, accuracy: 0.001)
        XCTAssertEqual(DSP.fadeGain(frame: 0, totalFrames: 1000,
                                    fadeInFrames: 0, fadeOutFrames: 0,
                                    curve: .equalPower), 1, accuracy: 0.0001)
    }

    func testGainDB() {
        XCTAssertEqual(DSP.dbToLinear(0), 1, accuracy: 0.0001)
        XCTAssertEqual(DSP.dbToLinear(6), 1.995, accuracy: 0.01)
        XCTAssertEqual(DSP.dbToLinear(-6), 0.501, accuracy: 0.01)
    }

    func testTrimDeleteSplitMergeFrameCounts() {
        XCTAssertEqual(DSP.trimFrameCount(start: 44100, end: 88200), 44100)
        XCTAssertEqual(DSP.deleteFrameCount(total: 441000, start: 44100, end: 88200),
                       396900)
        let (a, b) = DSP.splitFrameCounts(total: 441000, at: 44100)
        XCTAssertEqual(a, 44100)
        XCTAssertEqual(b, 396900)
        XCTAssertEqual(DSP.mergeFrameCount([100, 200, 300]), 600)
    }

    func testBackgroundIsMixMinusVocals() {
        let mix: Float = 0.8, vocals: Float = 0.5
        let background = DSP.background(mix: mix, vocals: vocals)
        XCTAssertEqual(background, 0.3, accuracy: 0.0001)
        XCTAssertEqual(vocals + background, mix, accuracy: 0.0001)
    }

    func testDenoiseMixStrength() {
        XCTAssertEqual(DSP.mix(original: 1, processed: 0, strength: 0), 1)
        XCTAssertEqual(DSP.mix(original: 1, processed: 0, strength: 1), 0)
        XCTAssertEqual(DSP.mix(original: 1, processed: 0, strength: 0.5), 0.5,
                       accuracy: 0.0001)
        // 强度超出范围自动夹紧
        XCTAssertEqual(DSP.mix(original: 1, processed: 0, strength: 2), 0)
    }

    func testFrameForSecondsClamps() {
        XCTAssertEqual(DSP.frame(forSeconds: 1, sampleRate: 44100, total: 100000), 44100)
        XCTAssertEqual(DSP.frame(forSeconds: -1, sampleRate: 44100, total: 100000), 0)
        XCTAssertEqual(DSP.frame(forSeconds: 99, sampleRate: 44100, total: 100000), 100000)
    }

    func testOverlapAddTriangleWeights() {
        let weights = OverlapAdd.triangleWeights(343980)
        XCTAssertEqual(weights.count, 343980)
        XCTAssertEqual(weights.max() ?? 0, 1, accuracy: 0.0001)
        XCTAssertEqual(OverlapAdd.stride(), 257985)
        XCTAssertEqual(OverlapAdd.offsets(totalSamples: 441000).first, 0)
    }
}
