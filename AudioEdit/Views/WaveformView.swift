import SwiftUI

/// 波形峰值加载：流式解码，每桶取 min/max，不整曲载入。
enum WaveformLoader {
    static func peaks(url: URL, buckets: Int = 1200) async throws -> [(Float, Float)] {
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
        return result
    }
}

/// 波形 + 选区双把手 + 播放头。拖把手改选区，点波形跳转播放位置。
struct WaveformView: View {
    let peaks: [(Float, Float)]
    let duration: Double
    @Binding var selectionStart: Double
    @Binding var selectionEnd: Double
    let currentTime: Double
    var onSeek: (Double) -> Void
    @State private var dragStartValue: Double?
    @State private var dragEndValue: Double?

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let height = geo.size.height
            ZStack(alignment: .leading) {
                Canvas { context, size in
                    guard !peaks.isEmpty, duration > 0 else { return }
                    let barWidth = size.width / CGFloat(peaks.count)
                    let midY = size.height / 2
                    for (index, peak) in peaks.enumerated() {
                        let x = CGFloat(index) * barWidth
                        let time = Double(index) / Double(peaks.count) * duration
                        let inSelection = time >= selectionStart && time <= selectionEnd
                        let amplitude = max(CGFloat(peak.1), 0.02) * (size.height / 2 - 4)
                        let rect = CGRect(x: x, y: midY - amplitude,
                                          width: max(barWidth - 0.5, 0.5),
                                          height: amplitude * 2)
                        context.fill(Path(rect),
                                     with: .color(inSelection
                                                  ? Color.accentColor
                                                  : Color.gray.opacity(0.45)))
                    }
                }
                // 播放头
                if duration > 0 {
                    Rectangle()
                        .fill(Color.white)
                        .frame(width: 2, height: height)
                        .offset(x: width * CGFloat(currentTime / duration))
                }
                handle(at: selectionStart, width: width, height: height,
                       dragStart: $dragStartValue) { time in
                    selectionStart = min(max(time, 0), selectionEnd - 0.05)
                }
                handle(at: selectionEnd, width: width, height: height,
                       dragStart: $dragEndValue) { time in
                    selectionEnd = max(min(time, duration), selectionStart + 0.05)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                guard duration > 0 else { return }
                onSeek(min(max(Double(location.x / width) * duration, 0), duration))
            }
        }
        .frame(height: 140)
        .background(Color.white.opacity(0.04))
        .cornerRadius(12)
    }

    private func handle(at time: Double, width: CGFloat, height: CGFloat,
                        dragStart: Binding<Double?>,
                        update: @escaping (Double) -> Void) -> some View {
        let x = duration > 0 ? width * CGFloat(time / duration) : 0
        return ZStack {
            Rectangle().fill(Color.orange).frame(width: 3, height: height)
            Circle().fill(Color.orange).frame(width: 22, height: 22)
                .overlay(Image(systemName: "chevron.left.chevron.right")
                    .font(.system(size: 9, weight: .bold)).foregroundColor(.black))
        }
        .frame(width: 44, height: height)
        .contentShape(Rectangle())
        .offset(x: x - 22)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard duration > 0 else { return }
                    if dragStart.wrappedValue == nil {
                        dragStart.wrappedValue = time
                    }
                    let start = dragStart.wrappedValue ?? time
                    update(start + Double(value.translation.width / width) * duration)
                }
                .onEnded { _ in dragStart.wrappedValue = nil }
        )
    }
}
