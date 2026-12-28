import SwiftUI

/// 波形峰值加载：流式解码，每桶取 min/max，不整曲载入。
/// 结果按文件路径+大小缓存，同一文件重复预览不再整首解码（发热优化）。
enum WaveformLoader {
    private static let cacheLock = NSLock()
    private static var cache: [String: [(Float, Float)]] = [:]

    static func peaks(url: URL, buckets: Int = 720) async throws -> [(Float, Float)] {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]
            as? NSNumber)?.int64Value ?? 0
        let key = "\(url.path)|\(size)|\(buckets)"
        cacheLock.lock()
        let hit = cache[key]
        cacheLock.unlock()
        if let hit { return hit }

        let reader = try await AudioStreamReader(url: url)
        let total = max(reader.estimatedTotalFrames, 1)
        let bucketSize = max(total / buckets, 1)
        var result: [(Float, Float)] = Array(repeating: (0, 0), count: buckets)
        var frameIndex = 0
        while let chunk = reader.nextChunk(maxFrames: 16384) {
            if Task.isCancelled { throw AppError.cancelled }
            for i in 0..<chunk[0].count {
                let bucket = min((frameIndex + i) / bucketSize, buckets - 1)
                var sample: Float = 0
                for ch in 0..<reader.channels {
                    sample = max(sample, abs(chunk[ch][i]))
                }
                if sample > result[bucket].1 {
                    result[bucket] = (-sample, sample)
                }
            }
            frameIndex += chunk[0].count
        }
        cacheLock.lock()
        if cache.count > 24 { cache.removeAll() }
        cache[key] = result
        cacheLock.unlock()
        return result
    }
}

/// 静态波形柱层：Equatable，播放头移动时不重绘（发热优化关键）。
/// played=true 画渐变亮色（已播放部分，由外层按播放头裁剪露出），
/// false 画淡色。选区外压暗，淡入淡出包络画成曲线叠加。
private struct WaveformBars: View, Equatable {
    let peaks: [(Float, Float)]
    let duration: Double
    let selectionStart: Double
    let selectionEnd: Double
    let fadeIn: Double
    let fadeOut: Double
    let played: Bool

    static func == (lhs: WaveformBars, rhs: WaveformBars) -> Bool {
        lhs.peaks.count == rhs.peaks.count
            && lhs.duration == rhs.duration
            && lhs.selectionStart == rhs.selectionStart
            && lhs.selectionEnd == rhs.selectionEnd
            && lhs.fadeIn == rhs.fadeIn
            && lhs.fadeOut == rhs.fadeOut
            && lhs.played == rhs.played
            && lhs.peaks.first?.1 == rhs.peaks.first?.1
            && lhs.peaks.last?.1 == rhs.peaks.last?.1
            && (lhs.peaks.isEmpty || lhs.peaks[lhs.peaks.count / 2].1 == rhs.peaks[rhs.peaks.count / 2].1)
    }

    var body: some View {
        Canvas { context, size in
            guard !peaks.isEmpty, duration > 0 else { return }
            let barWidth = size.width / CGFloat(peaks.count)
            let midY = size.height / 2
            let gradient = Gradient(colors: [
                Color(red: 0.35, green: 0.85, blue: 1.0),
                Color(red: 0.45, green: 0.55, blue: 1.0),
                Color(red: 0.75, green: 0.45, blue: 1.0),
            ])
            for (index, peak) in peaks.enumerated() {
                let x = CGFloat(index) * barWidth
                let time = Double(index) / Double(peaks.count) * duration
                let inSelection = time >= selectionStart && time <= selectionEnd
                let amplitude = max(CGFloat(peak.1), 0.015) * (size.height / 2 - 6)
                let w = max(barWidth - 1, 1)
                let rect = CGRect(x: x, y: midY - amplitude,
                                  width: w, height: amplitude * 2)
                let path = Path(roundedRect: rect, cornerRadius: w / 2)
                if played {
                    context.fill(path, with: .linearGradient(
                        gradient,
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: size.width, y: 0)))
                } else {
                    context.fill(path, with: .color(
                        inSelection ? Color.white.opacity(0.38)
                                    : Color.white.opacity(0.14)))
                }
            }
            // 中线
            context.fill(Path(CGRect(x: 0, y: midY - 0.5,
                                     width: size.width, height: 1)),
                         with: .color(Color.white.opacity(0.10)))
            // 淡入淡出包络曲线（上半）
            if fadeIn > 0 || fadeOut > 0 {
                var env = Path()
                let steps = 80
                for i in 0...steps {
                    let t = Double(i) / Double(steps) * duration
                    var g = 1.0
                    if fadeIn > 0, t < fadeIn { g = min(g, t / fadeIn) }
                    if fadeOut > 0, t > duration - fadeOut {
                        g = min(g, (duration - t) / fadeOut)
                    }
                    let x = CGFloat(i) / CGFloat(steps) * size.width
                    let y = midY - CGFloat(g) * (size.height / 2 - 6)
                    if i == 0 { env.move(to: CGPoint(x: x, y: y)) }
                    else { env.addLine(to: CGPoint(x: x, y: y)) }
                }
                context.stroke(env, with: .color(Color.orange.opacity(0.85)),
                               lineWidth: 1.5)
            }
        }
    }
}

/// 波形 + 选区双把手 + 播放头。
/// 左右各留 30pt 内边距：全选时把手也在安全区内，不贴屏幕边缘误触；
/// 把手视觉小巧内收，触摸热区 48pt。
struct WaveformView: View {
    let peaks: [(Float, Float)]
    let duration: Double
    @Binding var selectionStart: Double
    @Binding var selectionEnd: Double
    let currentTime: Double
    var fadeIn: Double = 0
    var fadeOut: Double = 0
    var onSeek: (Double) -> Void
    @State private var dragStartValue: Double?
    @State private var dragEndValue: Double?

    private let inset: CGFloat = 30

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let height = geo.size.height
            let usable = max(width - inset * 2, 1)
            ZStack(alignment: .leading) {
                // 选区高亮底
                if duration > 0 {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.accentColor.opacity(0.10))
                        .frame(width: max(usable * CGFloat(
                            (selectionEnd - selectionStart) / duration), 0),
                               height: height - 8)
                        .offset(x: inset + usable * CGFloat(selectionStart / duration),
                                y: 4)
                }
                // 未播放层（静态，不随播放头重绘）
                WaveformBars(peaks: peaks, duration: duration,
                             selectionStart: selectionStart,
                             selectionEnd: selectionEnd,
                             fadeIn: fadeIn, fadeOut: fadeOut,
                             played: false)
                    .equatable()
                    .frame(width: usable, height: height)
                    .offset(x: inset)
                // 已播放层：同一静态画布，靠裁剪宽度露出，移动播放头零重绘
                if duration > 0 {
                    WaveformBars(peaks: peaks, duration: duration,
                                 selectionStart: selectionStart,
                                 selectionEnd: selectionEnd,
                                 fadeIn: fadeIn, fadeOut: fadeOut,
                                 played: true)
                        .equatable()
                        .frame(width: usable, height: height)
                        .offset(x: inset)
                        .mask(alignment: .leading) {
                            Rectangle()
                                .frame(width: inset + usable * CGFloat(
                                    min(max(currentTime / duration, 0), 1)))
                        }
                    // 播放头：线 + 顶部圆点
                    VStack(spacing: 0) {
                        Circle().fill(Color.white).frame(width: 7, height: 7)
                        Rectangle().fill(Color.white.opacity(0.9))
                            .frame(width: 2)
                    }
                    .frame(height: height)
                    .shadow(color: .black.opacity(0.35), radius: 2)
                    .offset(x: inset + usable * CGFloat(
                        min(max(currentTime / duration, 0), 1)) - 3.5)
                }
                handle(at: selectionStart, usable: usable, height: height,
                       dragStart: $dragStartValue) { time in
                    selectionStart = min(max(time, 0), selectionEnd - 0.05)
                }
                handle(at: selectionEnd, usable: usable, height: height,
                       dragStart: $dragEndValue) { time in
                    selectionEnd = max(min(time, duration), selectionStart + 0.05)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                guard duration > 0 else { return }
                let frac = Double((location.x - inset) / usable)
                onSeek(min(max(frac * duration, 0), duration))
            }
        }
        .frame(height: 150)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(LinearGradient(
                    colors: [Color.white.opacity(0.07),
                             Color.white.opacity(0.02)],
                    startPoint: .top, endPoint: .bottom))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(GlassTheme.edgeHighlight(peak: 0.30),
                              lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func handle(at time: Double, usable: CGFloat, height: CGFloat,
                        dragStart: Binding<Double?>,
                        update: @escaping (Double) -> Void) -> some View {
        let x = duration > 0 ? inset + usable * CGFloat(time / duration) : inset
        return ZStack {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color.orange)
                .frame(width: 3.5, height: height - 16)
            Circle()
                .fill(LinearGradient(colors: [Color.orange,
                                              Color(red: 1, green: 0.45, blue: 0.1)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: 26, height: 26)
                .overlay(Image(systemName: "chevron.left.chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.55),
                                               lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
        }
        .frame(width: 48, height: height)
        .contentShape(Rectangle())
        .offset(x: x - 24)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard duration > 0 else { return }
                    if dragStart.wrappedValue == nil {
                        dragStart.wrappedValue = time
                    }
                    let start = dragStart.wrappedValue ?? time
                    update(start + Double(value.translation.width / usable) * duration)
                }
                .onEnded { _ in dragStart.wrappedValue = nil }
        )
        .accessibilityLabel("选区把手")
    }
}
