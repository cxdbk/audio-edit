import SwiftUI

@MainActor
final class EditorViewModel: ObservableObject {
    let item: AudioFileItem
    @Published var workingURL: URL
    @Published var duration: Double = 0
    @Published var peaks: [(Float, Float)] = []
    @Published var selectionStart: Double = 0
    @Published var selectionEnd: Double = 0
    @Published var isProcessing = false
    @Published var processingTitle = ""
    @Published var progress: Double = 0
    @Published var errorMessage: String?
    @Published var noticeMessage: String?
    @Published var denoisedURL: URL?
    @Published var vocalsURL: URL?
    @Published var backgroundURL: URL?
    @Published var shareItems: [URL] = []
    @Published var showShare = false

    let player = PlayerController()
    private var undoURL: URL?
    private var task: Task<Void, Never>?
    var canUndo: Bool { undoURL != nil }
    var isEdited: Bool { workingURL != item.url }

    init(item: AudioFileItem) {
        self.item = item
        self.workingURL = item.url
    }

    func load() {
        player.load(url: workingURL)
        Task {
            do {
                let info = try await AudioInfo.load(url: workingURL)
                duration = info.duration
                if selectionEnd == 0 || selectionEnd > duration {
                    selectionStart = 0
                    selectionEnd = duration
                }
                peaks = try await WaveformLoader.peaks(url: workingURL)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func applyResult(_ url: URL, notice: String) {
        if isEdited { undoURL = workingURL }
        else {
            // 首次编辑：撤销回到原文件
            undoURL = item.url
        }
        workingURL = url
        denoisedURL = nil
        vocalsURL = nil
        backgroundURL = nil
        noticeMessage = notice
        selectionStart = 0
        selectionEnd = 0
        load()
    }

    func undo() {
        guard let undoURL else { return }
        workingURL = undoURL
        self.undoURL = nil
        noticeMessage = "已撤销一步"
        selectionStart = 0
        selectionEnd = 0
        load()
    }

    func run(title: String, operation: @escaping @Sendable () async throws -> Void) {
        task?.cancel()
        isProcessing = true
        processingTitle = title
        progress = 0
        task = Task { [weak self] in
            do {
                try await operation()
            } catch AppError.cancelled {
                self?.noticeMessage = "已取消\(title)"
            } catch {
                self?.errorMessage = error.localizedDescription
            }
            self?.isProcessing = false
        }
    }

    func cancelProcessing() { task?.cancel() }

    private var progressHandler: @Sendable (Double) -> Void {
        { [weak self] value in
            Task { @MainActor in self?.progress = value }
        }
    }

    // MARK: - 剪辑操作

    func trim() {
        let (input, a, b) = (workingURL, selectionStart, selectionEnd)
        let handler = progressHandler
        run(title: "裁剪") { [weak self] in
            let out = try await EditEngine.trim(input: input, start: a, end: b,
                                                progress: handler)
            await MainActor.run { self?.applyResult(out, notice: "已裁剪保留选区") }
        }
    }

    func deleteSelection() {
        let (input, a, b) = (workingURL, selectionStart, selectionEnd)
        let handler = progressHandler
        run(title: "删除选区") { [weak self] in
            let out = try await EditEngine.deleteRange(input: input, start: a, end: b,
                                                       progress: handler)
            await MainActor.run { self?.applyResult(out, notice: "已删除选区") }
        }
    }

    func split(store: LibraryStore) {
        let (input, at) = (workingURL, player.currentTime)
        let handler = progressHandler
        let base = item.baseName
        run(title: "分割") { [weak self] in
            let (first, second) = try await EditEngine.split(input: input, at: at,
                                                             progress: handler)
            await MainActor.run {
                store.saveResult(from: first, suggestedName: "\(base)-前段.wav")
                store.saveResult(from: second, suggestedName: "\(base)-后段.wav")
                self?.noticeMessage = "已分割为两个文件并存入文件库"
            }
        }
    }

    func gain(db: Float) {
        let input = workingURL
        let handler = progressHandler
        run(title: "音量调整") { [weak self] in
            let out = try await EditEngine.gain(input: input, db: db, progress: handler)
            await MainActor.run {
                self?.applyResult(out, notice: "音量已调整 \(String(format: "%+.1f", db)) dB")
            }
        }
    }

    func fade(fadeIn: Double, fadeOut: Double, curve: DSP.FadeCurve) {
        let input = workingURL
        let handler = progressHandler
        run(title: "淡入淡出") { [weak self] in
            let out = try await EditEngine.fade(input: input, fadeInSeconds: fadeIn,
                                                fadeOutSeconds: fadeOut, curve: curve,
                                                progress: handler)
            await MainActor.run { self?.applyResult(out, notice: "已应用淡入淡出") }
        }
    }

    func denoise(strength: Float, engine: DenoiseEngineKind) {
        let input = workingURL
        let handler = progressHandler
        run(title: "人声降噪") { [weak self] in
            let out: URL
            switch engine {
            case .deepFilterNet:
                out = try await DeepFilterNetEngine.denoise(
                    input: input, strength: strength, progress: handler)
            case .rnnoise:
                out = try await DenoiseEngine.denoiseRNNoise(
                    input: input, strength: strength, progress: handler)
            }
            await MainActor.run {
                self?.denoisedURL = out
                self?.noticeMessage = "降噪完成，可对比试听后应用或保存"
            }
        }
    }

    func separate() {
        let input = workingURL
        let handler = progressHandler
        run(title: "人声/背景分离") { [weak self] in
            let (vocals, background) = try await SeparationEngine.separate(
                input: input, progress: handler)
            await MainActor.run {
                self?.vocalsURL = vocals
                self?.backgroundURL = background
                self?.noticeMessage = "分离完成，人声与背景可分别试听、保存、导出"
            }
        }
    }

    func applyDenoised() {
        guard let denoisedURL else { return }
        applyResult(denoisedURL, notice: "已把降噪结果设为当前文件")
    }

    func saveToLibrary(store: LibraryStore, url: URL? = nil, suffix: String = "已编辑") {
        let source = url ?? workingURL
        let ext = source.pathExtension.isEmpty ? "wav" : source.pathExtension
        if store.saveResult(from: source,
                            suggestedName: "\(item.baseName)-\(suffix).\(ext)") != nil {
            noticeMessage = "已保存到文件库"
        } else {
            errorMessage = store.errorMessage
        }
    }

    /// 导出分享：WAV 直接分享（非 WAV 先转），M4A 转 AAC 后分享。
    func exportShare(format: String, url: URL? = nil) {
        let source = url ?? workingURL
        let handler = progressHandler
        let base = item.baseName
        run(title: "导出 \(format)") { [weak self] in
            let wav: URL
            if source.pathExtension.lowercased() == "wav" {
                wav = source
            } else {
                wav = try await EditEngine.convertToWAV(input: source, progress: handler)
            }
            let named = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(base).\(format.lowercased())")
            try? FileManager.default.removeItem(at: named)
            if format == "M4A" {
                try await Exporter.exportM4A(from: wav, to: named)
            } else {
                try FileManager.default.copyItem(at: wav, to: named)
            }
            await MainActor.run {
                self?.shareItems = [named]
                self?.showShare = true
            }
        }
    }

    func shareFiles(_ urls: [URL]) {
        shareItems = urls
        showShare = true
    }
}

struct EditorView: View {
    @EnvironmentObject var store: LibraryStore
    @StateObject var model: EditorViewModel
    @State private var gainDB: Double = 0
    @State private var fadeIn: Double = 1
    @State private var fadeOut: Double = 1
    @State private var fadeCurve: DSP.FadeCurve = .equalPower
    @State private var denoiseStrength: Double = 0.85
    @State private var denoiseEngine: DenoiseEngineKind = .deepFilterNet

    init(item: AudioFileItem) {
        _model = StateObject(wrappedValue: EditorViewModel(item: item))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                waveformSection
                transport
                tools
                if model.denoisedURL != nil { denoiseResult }
                if model.vocalsURL != nil { separationResult }
                exportSection
            }
            .padding()
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(model.item.baseName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    model.undo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .disabled(!model.canUndo || model.isProcessing)
                .accessibilityLabel("撤销一步")
            }
        }
        .onAppear { model.load() }
        .onDisappear { model.player.stop() }
        .alert("出错了", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .sheet(isPresented: $model.showShare) {
            ShareSheet(items: model.shareItems)
        }
        .overlay {
            if model.isProcessing { processingOverlay }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.item.name).font(.headline).lineLimit(2)
            Text("\(model.item.format) · \(Format.duration(model.duration)) · \(Format.fileSize(model.item.size))\(model.isEdited ? " · 已编辑（未保存）" : "")")
                .font(.caption).foregroundColor(.secondary)
            if let notice = model.noticeMessage {
                Text(notice).font(.caption).foregroundColor(.green)
            }
        }
    }

    private var waveformSection: some View {
        VStack(spacing: 6) {
            WaveformView(peaks: model.peaks, duration: model.duration,
                         selectionStart: $model.selectionStart,
                         selectionEnd: $model.selectionEnd,
                         currentTime: model.player.currentTime) { time in
                model.player.seek(to: time)
            }
            HStack {
                Text("选区 \(Format.durationPrecise(model.selectionStart)) – \(Format.durationPrecise(model.selectionEnd))")
                Spacer()
                Text("\(Format.durationPrecise(model.player.currentTime)) / \(Format.duration(model.duration))")
            }
            .font(.caption).foregroundColor(.secondary)
        }
    }

    private var transport: some View {
        HStack(spacing: 20) {
            Spacer()
            Button {
                model.player.play(from: model.selectionStart, to: model.selectionEnd)
            } label: {
                Label("试听选区", systemImage: "play.circle")
            }
            Button {
                model.player.toggle()
            } label: {
                Image(systemName: model.player.isPlaying
                      ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 52))
            }
            .accessibilityLabel(model.player.isPlaying ? "暂停" : "播放")
            Button {
                model.player.pause()
                model.player.seek(to: 0)
            } label: {
                Label("停止", systemImage: "stop.circle")
            }
            Spacer()
        }
    }

    private var tools: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("剪辑").font(.headline)
            HStack(spacing: 10) {
                toolButton("裁剪保留选区", "scissors") { model.trim() }
                toolButton("删除选区", "delete.left") { model.deleteSelection() }
                toolButton("在播放头分割", "rectangle.split.2x1") { model.split(store: store) }
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("音量增益 \(String(format: "%+.1f", gainDB)) dB").font(.subheadline)
                HStack {
                    Slider(value: $gainDB, in: -24...24, step: 0.5)
                    Button("应用") { model.gain(db: Float(gainDB)) }
                        .buttonStyle(.bordered)
                        .disabled(gainDB == 0)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("淡入 \(String(format: "%.1f", fadeIn)) 秒 · 淡出 \(String(format: "%.1f", fadeOut)) 秒")
                    .font(.subheadline)
                HStack {
                    Text("淡入").font(.caption)
                    Slider(value: $fadeIn, in: 0...10, step: 0.1)
                    Text("淡出").font(.caption)
                    Slider(value: $fadeOut, in: 0...10, step: 0.1)
                }
                HStack {
                    Picker("曲线", selection: $fadeCurve) {
                        ForEach(DSP.FadeCurve.allCases) { curve in
                            Text(curve.rawValue).tag(curve)
                        }
                    }
                    .pickerStyle(.segmented)
                    Button("应用淡入淡出") {
                        model.fade(fadeIn: fadeIn, fadeOut: fadeOut, curve: fadeCurve)
                    }
                    .buttonStyle(.bordered)
                    .disabled(fadeIn == 0 && fadeOut == 0)
                }
            }
            Divider()
            Text("人声降噪").font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                Picker("引擎", selection: $denoiseEngine) {
                    ForEach(DenoiseEngineKind.allCases) { engine in
                        Text(engine.rawValue).tag(engine)
                    }
                }
                .pickerStyle(.segmented)
                Text("强度 \(Int(denoiseStrength * 100))%（针对录音人声；强力引擎质量更好，轻量引擎更快）")
                    .font(.subheadline)
                HStack {
                    Slider(value: $denoiseStrength, in: 0...1, step: 0.05)
                    Button("开始降噪") {
                        model.denoise(strength: Float(denoiseStrength),
                                      engine: denoiseEngine)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            Divider()
            Text("人声 / 背景分离").font(.headline)
            Text(SeparationEngine.isSupportedOnThisOS
                    ? "本地运行 Demucs 模型，3 分钟左右的歌约需 1 分钟，处理中请勿切走太久。"
                    : "分离模型需要 iOS 18 或更高系统，当前系统无法运行；剪辑与人声降噪可正常使用。")
                .font(.caption).foregroundColor(.secondary)
            Button {
                model.separate()
            } label: {
                Label("分离人声与背景声", systemImage: "person.wave.2")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
        .disabled(model.isProcessing)
    }

    private func toolButton(_ title: String, _ icon: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.title3)
                Text(title).font(.caption)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
        .buttonStyle(.bordered)
    }

    private var denoiseResult: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("降噪结果").font(.headline)
            HStack(spacing: 10) {
                Button("播放原声") {
                    model.player.load(url: model.workingURL)
                    model.player.play()
                }.buttonStyle(.bordered)
                Button("播放降噪后") {
                    if let url = model.denoisedURL {
                        model.player.load(url: url)
                        model.player.play()
                    }
                }.buttonStyle(.bordered)
            }
            HStack(spacing: 10) {
                Button("应用为当前文件") { model.applyDenoised() }
                    .buttonStyle(.borderedProminent)
                Button("保存到文件库") {
                    model.saveToLibrary(store: store, url: model.denoisedURL,
                                        suffix: "降噪")
                }.buttonStyle(.bordered)
                Button("导出分享") { model.exportShare(format: "WAV", url: model.denoisedURL) }
                    .buttonStyle(.bordered)
            }
        }
    }

    private var separationResult: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("分离结果").font(.headline)
            ForEach([("人声", model.vocalsURL, "人声"),
                     ("背景声", model.backgroundURL, "背景")], id: \.0) { label, url, suffix in
                if let url {
                    HStack(spacing: 10) {
                        Text(label).frame(width: 52, alignment: .leading)
                        Button("试听") {
                            model.player.load(url: url)
                            model.player.play()
                        }.buttonStyle(.bordered)
                        Button("保存") {
                            model.saveToLibrary(store: store, url: url, suffix: suffix)
                        }.buttonStyle(.bordered)
                        Button("导出") { model.exportShare(format: "WAV", url: url) }
                            .buttonStyle(.bordered)
                    }
                }
            }
            Button("人声+背景一起分享") {
                let urls = [model.vocalsURL, model.backgroundURL].compactMap { $0 }
                model.shareFiles(urls)
            }
            .buttonStyle(.bordered)
        }
    }

    private var exportSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("保存与导出").font(.headline)
            HStack(spacing: 10) {
                Button("保存到文件库") { model.saveToLibrary(store: store) }
                    .buttonStyle(.borderedProminent)
                Button("导出 WAV 分享") { model.exportShare(format: "WAV") }
                    .buttonStyle(.bordered)
                Button("导出 M4A 分享") { model.exportShare(format: "M4A") }
                    .buttonStyle(.bordered)
            }
            Text("WAV 无损、体积大；M4A 体积小。iOS 原生不能编码 MP3，所以没有 MP3 导出。")
                .font(.caption).foregroundColor(.secondary)
        }
        .disabled(model.isProcessing)
    }

    private var processingOverlay: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView(value: model.progress)
                    .frame(width: 220)
                Text("\(model.processingTitle)中… \(Int(model.progress * 100))%")
                    .foregroundColor(.white)
                Button("取消", role: .destructive) { model.cancelProcessing() }
                    .buttonStyle(.bordered)
            }
            .padding(24)
            .background(Color(white: 0.12))
            .cornerRadius(16)
        }
    }
}
