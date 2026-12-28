import AVFoundation
import Foundation

/// 播放控制：AVPlayer（可播 mp4/mov 音轨），支持选区试听（到点自动停）。
final class PlayerController: NSObject, ObservableObject {
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endTime: Double?
    @Published private(set) var loadedURL: URL?

    override init() {
        super.init()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    func load(url: URL) {
        NotificationCenter.default.removeObserver(
            self, name: .AVPlayerItemDidPlayToEndTime, object: nil)
        stop()
        loadedURL = url
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        self.player = player
        duration = 0
        currentTime = 0
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
            queue: .main) { [weak self] time in
            guard let self else { return }
            // 量化到 0.05 秒再发布，避免高频 objectWillChange 拖着整页重绘发热
            let t = (CMTimeGetSeconds(time) * 20).rounded() / 20
            if abs(t - self.currentTime) >= 0.049 { self.currentTime = t }
            if let item = self.player?.currentItem {
                let d = CMTimeGetSeconds(item.duration)
                if d.isFinite, d > 0, abs(d - self.duration) > 0.01 {
                    self.duration = d
                }
            }
            if let end = self.endTime, self.currentTime >= end {
                self.pause()
                self.endTime = nil
            }
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(playbackEnded),
            name: .AVPlayerItemDidPlayToEndTime, object: item)
    }

    @objc private func playbackEnded() {
        isPlaying = false
        endTime = nil
        currentTime = duration
    }

    /// 从 from 秒播放；to 不为 nil 时播到该点自动停（选区试听）。
    func play(from: Double? = nil, to: Double? = nil) {
        guard let player else { return }
        endTime = to
        if let from {
            player.seek(to: CMTime(seconds: from, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero)
            currentTime = from
        } else if duration > 0, currentTime >= duration - 0.05 {
            player.seek(to: .zero)
            currentTime = 0
        }
        player.play()
        isPlaying = true
    }

    /// 换文件但保留播放位置与播放状态（实时预览渲染完无缝切换）。
    func replace(url: URL) {
        let wasPlaying = isPlaying
        let time = currentTime
        load(url: url)
        currentTime = time
        player?.seek(to: CMTime(seconds: time, preferredTimescale: 600),
                     toleranceBefore: .zero, toleranceAfter: .zero)
        if wasPlaying {
            player?.play()
            isPlaying = true
        }
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func toggle() {
        if isPlaying { pause() } else { play() }
    }

    func seek(to seconds: Double) {
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                     toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = seconds
    }

    func stop() {
        pause()
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        player = nil
        endTime = nil
        loadedURL = nil
    }

    deinit { stop() }
}
