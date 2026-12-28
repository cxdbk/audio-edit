import XCTest
@testable import AudioEdit

final class RealtimeTests: XCTestCase {

    private func makeSineWAV(seconds: Double = 1) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("realtime-test-\(UUID().uuidString).wav")
        let writer = try WAVWriter(url: url, sampleRate: 44100, channels: 1)
        let frames = Int(seconds * 44100)
        let samples = (0..<frames).map {
            Float(sin(2 * Double.pi * 440 * Double($0) / 44100) * 0.5)
        }
        try writer.write([samples])
        return url
    }

    func testEffectParamsNeutralAndCacheKey() {
        var params = EffectParams()
        XCTAssertTrue(params.isNeutral)
        XCTAssertFalse(params.hasGainOrFade)
        let key = params.cacheKey
        params.gainDB = -6
        XCTAssertFalse(params.isNeutral)
        XCTAssertTrue(params.hasGainOrFade)
        XCTAssertNotEqual(params.cacheKey, key)
        params.gainDB = 0
        params.denoiseEnabled = true
        XCTAssertFalse(params.isNeutral)
        XCTAssertFalse(params.hasGainOrFade)
    }

    @MainActor
    func testPlayerToggleUpdatesIsPlaying() throws {
        let url = try makeSineWAV()
        let player = PlayerController()
        player.load(url: url)
        XCTAssertFalse(player.isPlaying)
        player.toggle()
        XCTAssertTrue(player.isPlaying)
        player.toggle()
        XCTAssertFalse(player.isPlaying)
        player.play()
        XCTAssertTrue(player.isPlaying)
        player.pause()
        XCTAssertFalse(player.isPlaying)
        player.stop()
    }

    func testApplyEffectsGainReducesAmplitude() async throws {
        let url = try makeSineWAV()
        let out = try await EditEngine.applyEffects(
            input: url, gainDB: -12, fadeInSeconds: 0, fadeOutSeconds: 0,
            curve: .linear)
        let reader = try await AudioStreamReader(url: out)
        var peak: Float = 0
        while let chunk = reader.nextChunk(maxFrames: 16384) {
            peak = max(peak, chunk[0].map { abs($0) }.max() ?? 0)
        }
        // -12dB ≈ 0.25 倍，峰值应从 0.5 降到约 0.125
        XCTAssertEqual(peak, 0.125, accuracy: 0.02)
    }

    func testExportMP3ProducesValidFile() async throws {
        let url = try makeSineWAV(seconds: 2)
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("realtime-test-\(UUID().uuidString).mp3")
        try await Exporter.exportMP3(from: url, to: out, bitrateKbps: 192)
        let data = try Data(contentsOf: out)
        XCTAssertGreaterThan(data.count, 1000)
        // MP3 帧同步头 0xFF 0xFB/0xF3/0xF2，或 ID3 标签
        let isID3 = data.starts(with: [0x49, 0x44, 0x33])
        let isFrameSync = data.count > 1 && data[0] == 0xFF
            && (data[1] & 0xE0) == 0xE0
        XCTAssertTrue(isID3 || isFrameSync)
    }
}
