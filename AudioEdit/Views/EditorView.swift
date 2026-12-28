import Combine
import SwiftUI

/// 实时效果参数（音量/淡入淡出/降噪）。滑杆变化即调度预览渲染，
/// 不再需要点「应用」；保存/导出时按当前参数渲染落盘。
struct EffectParams: Equatable {
    var gainDB: Double = 0
    var fadeIn: Double = 0
    var fadeOut: Double = 0
    var fadeCurve: DSP.FadeCurve = .equalPower
    var denoiseEnabled = false
    var denoiseStrength: Double = 0.85
    var denoiseEngine: DenoiseEngineKind = .deepFilterNet

    var isNeutral: Bool {
        gainDB == 0 && fadeIn == 0 && fadeOut == 0 && !denoiseEnabled
    }
    var hasGainOrFade: Bool { gainDB != 0 || fadeIn != 0 || fadeOut != 0 }
    var cacheKey: String {
        "\(gainDB)|\(fadeIn)|\(fadeOut)|\(fadeCurve.rawValue)|"
            + "\(denoiseEnabled)|\(denoiseStrength)|\(denoiseEngine.rawValue)"
    }
    var denoiseCacheKey: String {
        "\(denoiseStrength)|\(denoiseEngine.rawValue)"
    }
}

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
    @Published var vocalsURL: URL?
    @Published var backgroundURL: URL?
    @Published var shareItems: [URL] = []
    @Published var showShare = false

    // 实时参数与预览状态
    @Published var params = EffectParams() {
        didSet { if !suppressParamSchedule { schedulePreview() } }
    }
    @Published private(set) var previewURL: URL?
    @Published private(set) var isPreviewProcessing = false
    @Published private(set) var previewProgress: Double = 0
    @Published var separationEnabled = false {
        didSet { if separationEnabled { scheduleSeparation() } }
    }
    @Published private(set) var isSeparating = false
    @Published private(set) var separationProgress: Double = 0
    /// 参数/文件变了之后旧分离结果已过期，等用户手动重新分离（不再自动重跑发热）。
    @Published private(set) var separationStale = false
    /// 设备过热降档提示（thermalState serious/critical 时自动暂停自动预览）。
    @Published private(set) var thermalNotice: String?

    let player = PlayerController()
    private var cancellables: Set<AnyCancellable> = []
    private var undoURL: URL?
    private var task: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var separationTask: Task<Void, Never>?
    private var suppressParamSchedule = false
    /// 滑杆拖动中：只更新标签，停稳（松手）后才调度渲染，避免拖动全程满载。
    private var isAdjusting = false
    private var renderedPreviewKey: String?
    private var lastProgressShown = -1.0
    private var denoiseCache: [String: URL] = [:]
    private var separationCache: [String: (URL, URL)] = [:]
    /// 降噪后（未加音量/淡化）的文件，供对比试听。
    private(set) var denoisedURL: URL?

    var canUndo: Bool { undoURL != nil || !params.isNeutral }
    var isEdited: Bool { workingURL != item.url || !params.isNeutral }
    /// 当前实际试听/保存/导出的文件（实时预览优先）。
    var effectiveURL: URL { previewURL ?? workingURL }

    init(item: AudioFileItem) {
        self.item = item
        self.workingURL = item.url
        // 注意：不要把 player 的变化转发到本模型——播放进度每 0.1 秒
        // 变一次，转发会让整个编辑页（含所有玻璃卡片）跟着重绘发热。
        // 播放按钮/波形子视图直接 @ObservedObject 观察 player。
        NotificationCenter.default.publisher(
            for: ProcessInfo.thermalStateDidChangeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.handleThermalState() }
            }
            .store(in: &cancellables)
        handleThermalState()
    }

    func load() {
        if player.loadedURL == nil { player.load(url: effectiveURL) }
        Task {
            do {
                let info = try await AudioInfo.load(url: workingURL)
                duration = info.duration
                if selectionEnd == 0 || selectionEnd > duration {
                    selectionStart = 0
                    selectionEnd = duration
                }
                peaks = try await WaveformLoader.peaks(url: effectiveURL)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func applyResult(_ url: URL, notice: String) {
        undoURL = isEdited && workingURL != item.url ? workingURL : item.url
        workingURL = url
        suppressParamSchedule = true
        params = EffectParams()
        suppressParamSchedule = false
        previewURL = nil
        denoisedURL = nil
        vocalsURL = nil
        backgroundURL = nil
        denoiseCache = [:]
        noticeMessage = notice
        selectionStart = 0
        selectionEnd = 0
        player.load(url: url)
        load()
        if separationEnabled { separationStale = true }
    }

    func undo() {
        if !params.isNeutral {
            suppressParamSchedule = true
            params = EffectParams()
            suppressParamSchedule = false
            previewURL = nil
            denoisedURL = nil
            player.replace(url: workingURL)
            noticeMessage = "已撤销效果参数"
            refreshPeaks()
            if separationEnabled { separationStale = true }
            return
        }
        guard let undoURL else { return }
        workingURL = undoURL
        self.undoURL = nil
        previewURL = nil
        denoisedURL = nil
        vocalsURL = nil
        backgroundURL = nil
        noticeMessage = "已撤销一步"
        selectionStart = 0
        selectionEnd = 0
        player.load(url: undoURL)
        load()
    }

    private func refreshPeaks() {
        let url = effectiveURL
        Task {
            if let loaded = try? await WaveformLoader.peaks(url: url) {
                peaks = loaded
            }
        }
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

    /// 进度回调节流：变化不足 2% 不发布，避免处理中高频刷 UI。
    private func throttledProgress(_ value: Double) -> Bool {
        if value >= 1 || abs(value - lastProgressShown) >= 0.02 {
            lastProgressShown = value
            return true
        }
        return false
    }

    private var progressHandler: @Sendable (Double) -> Void {
        { [weak self] value in
            Task { @MainActor in
                guard let self, self.throttledProgress(value) else { return }
                self.progress = value
            }
        }
    }

    // MARK: - 发热与后台管理

    private var isThermallyThrottled: Bool {
        let state = ProcessInfo.processInfo.thermalState
        return state == .serious || state == .critical
    }

    func handleThermalState() {
        if isThermallyThrottled {
            previewTask?.cancel()
            separationTask?.cancel()
            isPreviewProcessing = false
            isSeparating = false
            thermalNotice = "手机温度较高，已暂停自动预览与分离，凉下来后调参数或点重新分离即可继续。"
        } else {
            thermalNotice = nil
        }
    }

    /// App 进后台：暂停处理与播放，不在后台持续满载。
    func suspendForBackground() {
        previewTask?.cancel()
        separationTask?.cancel()
        isPreviewProcessing = false
        isSeparating = false
        player.pause()
    }

    /// 滑杆拖动状态：拖动中不渲染，松手后调度一次。
    func setAdjusting(_ adjusting: Bool) {
        isAdjusting = adjusting
        if !adjusting { schedulePreview() }
    }

    // MARK: - 实时预览

    /// 参数变化后渲染预览：滑杆拖动中不渲染（松手才调度），
    /// 防抖 800ms 合并连续变化，同一参数已渲染过直接复用，
    /// 设备过热时暂停自动预览（保存/导出仍会按需渲染）。
    func schedulePreview() {
        if isAdjusting { return }
        previewTask?.cancel()
        let snapshot = params
        let base = workingURL
        if snapshot.isNeutral {
            previewURL = nil
            denoisedURL = nil
            renderedPreviewKey = nil
            isPreviewProcessing = false
            player.replace(url: base)
            refreshPeaks()
            if separationEnabled { separationStale = true }
            return
        }
        let key = "\(base.path)|\(snapshot.cacheKey)"
        if key == renderedPreviewKey, previewURL != nil {
            isPreviewProcessing = false
            return
        }
        if isThermallyThrottled {
            isPreviewProcessing = false
            thermalNotice = "手机温度较高，已暂停自动预览，凉下来后调参数即可继续；保存/导出不受影响。"
            return
        }
        isPreviewProcessing = true
        previewProgress = 0
        lastProgressShown = -1
        previewTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, let self else { return }
            do {
                let out = try await self.renderPreview(base: base, params: snapshot)
                guard !Task.isCancelled else { return }
                previewURL = out
                renderedPreviewKey = key
                isPreviewProcessing = false
                player.replace(url: out)
                refreshPeaks()
                if separationEnabled { separationStale = true }
            } catch AppError.cancelled {
                // 被新参数取代，静默
            } catch {
                isPreviewProcessing = false
                errorMessage = "实时预览失败：\(error.localizedDescription)"
            }
        }
    }

    private func renderPreview(base: URL, params: EffectParams) async throws -> URL {
        var input = base
        if params.denoiseEnabled {
            let key = "\(base.path)|\(params.denoiseCacheKey)"
            if let cached = denoiseCache[key] {
                input = cached
            } else {
                let handler: @Sendable (Double) -> Void = { [weak self] value in
                    Task { @MainActor in
                        guard let self, self.throttledProgress(value) else { return }
                        self.previewProgress = value
                    }
                }
                let out: URL
                switch params.denoiseEngine {
                case .deepFilterNet:
                    out = try await DeepFilterNetEngine.denoise(
                        input: base, strength: Float(params.denoiseStrength),
                        progress: handler)
                case .rnnoise:
                    out = try await DenoiseEngine.denoiseRNNoise(
                        input: base, strength: Float(params.denoiseStrength),
                        progress: handler)
                }
                denoiseCache[key] = out
                input = out
            }
            denoisedURL = input
        } else {
            denoisedURL = nil
        }
        if params.hasGainOrFade {
            let handler: @Sendable (Double) -> Void = { [weak self] value in
                Task { @MainActor in
                    guard let self, self.throttledProgress(value) else { return }
                    self.previewProgress = value
                }
            }
            return try await EditEngine.applyEffects(
                input: input, gainDB: Float(params.gainDB),
                fadeInSeconds: params.fadeIn, fadeOutSeconds: params.fadeOut,
                curve: params.fadeCurve, progress: handler)
        }
        return input
    }

    /// 保存/导出前确保预览已按当前参数渲染完。
    private func ensurePreviewRendered() async throws -> URL {
        if params.isNeutral { return workingURL }
        if let previewURL, !isPreviewProcessing { return previewURL }
        previewTask?.cancel()
        let out = try await renderPreview(base: workingURL, params: params)
        previewURL = out
        renderedPreviewKey = "\(workingURL.path)|\(params.cacheKey)"
        isPreviewProcessing = false
        return out
    }

    // MARK: - 剪辑操作（作用于当前预览结果）

    func trim() {
        let (a, b) = (selectionStart, selectionEnd)
        let handler = progressHandler
        run(title: "裁剪") { [weak self] in
            guard let self else { return }
            let input = try await self.ensurePreviewRendered()
            let out = try await EditEngine.trim(input: input, start: a, end: b,
                                                progress: handler)
            await MainActor.run { self.applyResult(out, notice: "已裁剪保留选区") }
        }
    }

    func deleteSelection() {
        let (a, b) = (selectionStart, selectionEnd)
        let handler = progressHandler
        run(title: "删除选区") { [weak self] in
            guard let self else { return }
            let input = try await self.ensurePreviewRendered()
            let out = try await EditEngine.deleteRange(input: input, start: a, end: b,
                                                       progress: handler)
            await MainActor.run { self.applyResult(out, notice: "已删除选区") }
        }
    }

    func split(store: LibraryStore) {
        let at = player.currentTime
        let handler = progressHandler
        let base = item.baseName
        run(title: "分割") { [weak self] in
            guard let self else { return }
            let input = try await self.ensurePreviewRendered()
            let (first, second) = try await EditEngine.split(input: input, at: at,
                                                             progress: handler)
            await MainActor.run {
                store.saveResult(from: first, suggestedName: "\(base)-前段.wav")
                store.saveResult(from: second, suggestedName: "\(base)-后段.wav")
                self.noticeMessage = "已分割为两个文件并存入文件库"
            }
        }
    }

    /// 拼接：选另一个音频拼接到当前音频末尾，可选交叉淡化。
    /// 作用于当前实时预览结果，拼接后可撤销一步、导出含拼接结果。
    func splice(appending url: URL, crossfadeSeconds: Double) {
        let handler = progressHandler
        let name = url.deletingPathExtension().lastPathComponent
        run(title: "拼接") { [weak self] in
            guard let self else { return }
            let input = try await self.ensurePreviewRendered()
            let out = try await EditEngine.append(
                first: input, second: url,
                crossfadeSeconds: crossfadeSeconds, progress: handler)
            await MainActor.run {
                self.applyResult(out, notice: "已拼接「\(name)」到末尾")
            }
        }
    }

    // MARK: - 分离（开关打开即自动处理，结果缓存）

    func scheduleSeparation() {
        if isThermallyThrottled {
            thermalNotice = "手机温度较高，已暂停分离，凉下来后点重新分离即可。"
            return
        }
        separationTask?.cancel()
        let input = effectiveURL
        let key = input.path
        if let cached = separationCache[key] {
            vocalsURL = cached.0
            backgroundURL = cached.1
            isSeparating = false
            return
        }
        isSeparating = true
        separationProgress = 0
        separationTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self else { return }
            let handler: @Sendable (Double) -> Void = { [weak self] value in
                Task { @MainActor in
                    guard let self, self.throttledProgress(value) else { return }
                    self.separationProgress = value
                }
            }
            do {
                let (vocals, background) = try await SeparationEngine.separate(
                    input: input, progress: handler)
                guard !Task.isCancelled else { return }
                separationCache[key] = (vocals, background)
                vocalsURL = vocals
                backgroundURL = background
                isSeparating = false
                separationStale = false
                noticeMessage = "分离完成，人声与背景可分别试听、保存、导出"
            } catch AppError.cancelled {
                isSeparating = false
            } catch {
                isSeparating = false
                errorMessage = "分离失败：\(error.localizedDescription)"
            }
        }
    }

    func cancelSeparation() {
        separationTask?.cancel()
        isSeparating = false
    }

    // MARK: - 保存与导出（按当前实时参数渲染）

    func saveToLibrary(store: LibraryStore, url: URL? = nil, suffix: String = "已编辑") {
        if let url {
            save(store: store, source: url, suffix: suffix)
            return
        }
        run(title: "保存") { [weak self] in
            guard let self else { return }
            let source = try await self.ensurePreviewRendered()
            await MainActor.run { self.save(store: store, source: source, suffix: suffix) }
        }
    }

    private func save(store: LibraryStore, source: URL, suffix: String) {
        let ext = source.pathExtension.isEmpty ? "wav" : source.pathExtension
        if store.saveResult(from: source,
                            suggestedName: "\(item.baseName)-\(suffix).\(ext)") != nil {
            noticeMessage = "已保存到文件库"
        } else {
            errorMessage = store.errorMessage
        }
    }

    /// 导出分享：WAV / M4A / MP3。url 为 nil 时导出当前实时预览。
    func exportShare(format: String, mp3Bitrate: Int = 192, url: URL? = nil) {
        let handler = progressHandler
        let base = item.baseName
        run(title: "导出 \(format)") { [weak self] in
            guard let self else { return }
            let source: URL
            if let url {
                source = url
            } else {
                source = try await self.ensurePreviewRendered()
            }
            let wav: URL
            if source.pathExtension.lowercased() == "wav" {
                wav = source
            } else {
                wav = try await EditEngine.convertToWAV(input: source, progress: handler)
            }
            let named = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(base).\(format.lowercased())")
            try? FileManager.default.removeItem(at: named)
            switch format {
            case "M4A":
                try await Exporter.exportM4A(from: wav, to: named)
            case "MP3":
                try await Exporter.exportMP3(from: wav, to: named,
                                             bitrateKbps: mp3Bitrate)
            default:
                try FileManager.default.copyItem(at: wav, to: named)
            }
            await MainActor.run {
                self.shareItems = [named]
                self.showShare = true
            }
        }
    }

    func shareFiles(_ urls: [URL]) {
        shareItems = urls
        showShare = true
    }

    /// 对比试听：原声 / 当前效果之间切换，保留位置。
    func playOriginal() {
        player.replace(url: workingURL)
        player.play()
    }

    func playPreview() {
        player.replace(url: effectiveURL)
        player.play()
    }
}

struct EditorView: View {
    @EnvironmentObject var store: LibraryStore
    @StateObject var model: EditorViewModel
    @State private var mp3Bitrate = 192
    @State private var spliceCrossfade = 0.0
    @Environment(\.scenePhase) private var scenePhase

    init(item: AudioFileItem) {
        _model = StateObject(wrappedValue: EditorViewModel(item: item))
    }

    var body: some View {
        ZStack {
            GlassBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header.glassCard()
                    waveformSection.glassCard()
                    transport.glassCard()
                    tools
                    if model.vocalsURL != nil || model.isSeparating {
                        separationResult.glassCard()
                    }
                    exportSection.glassCard()
                }
                .padding()
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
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
        .onDisappear {
            model.suspendForBackground()
            model.player.stop()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { model.suspendForBackground() }
        }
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
            if let thermal = model.thermalNotice {
                Text(thermal).font(.caption).foregroundColor(.orange)
            }
            if model.isPreviewProcessing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("实时预览处理中… \(Int(model.previewProgress * 100))%")
                        .font(.caption).foregroundColor(.secondary)
                }
            } else if let notice = model.noticeMessage {
                Text(notice).font(.caption).foregroundColor(.green)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var waveformSection: some View {
        WaveformSectionView(model: model, player: model.player)
    }

    private var transport: some View {
        TransportView(model: model, player: model.player)
    }

    private var tools: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                Text("剪辑").font(.headline)
                HStack(spacing: 10) {
                    toolButton("裁剪保留选区", "scissors") { model.trim() }
                    toolButton("删除选区", "delete.left") { model.deleteSelection() }
                    toolButton("在播放头分割", "rectangle.split.2x1") {
                        model.split(store: store)
                    }
                }
            }
            .glassCard()

            VStack(alignment: .leading, spacing: 10) {
                Text("拼接").font(.headline)
                Text("选另一个音频拼接到当前音频末尾，采样率/声道不一致会自动统一；拼接后可撤销一步。")
                    .font(.caption).foregroundColor(.secondary)
                HStack(spacing: 10) {
                    Text("交叉淡化").font(.subheadline)
                    Picker("交叉淡化", selection: $spliceCrossfade) {
                        Text("无").tag(0.0)
                        Text("0.5秒").tag(0.5)
                        Text("1秒").tag(1.0)
                        Text("2秒").tag(2.0)
                    }
                    .pickerStyle(.segmented)
                }
                Button {
                    DocumentPickerPresenter.present(allowsMultiple: false) { urls in
                        if let url = urls.first {
                            model.splice(appending: url,
                                         crossfadeSeconds: spliceCrossfade)
                        }
                    } onCancel: {
                    } onError: { message in
                        model.errorMessage = message
                    }
                } label: {
                    Label("选择音频拼接到末尾", systemImage: "link")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(GlassProminentButtonStyle())
            }
            .glassCard()

            VStack(alignment: .leading, spacing: 10) {
                Text("音量与淡入淡出（实时生效）").font(.headline)
                Text("音量增益 \(String(format: "%+.1f", model.params.gainDB)) dB")
                    .font(.subheadline)
                Slider(value: $model.params.gainDB, in: -24...24, step: 0.5) { editing in model.setAdjusting(editing) }
                Text("淡入 \(String(format: "%.1f", model.params.fadeIn)) 秒 · 淡出 \(String(format: "%.1f", model.params.fadeOut)) 秒")
                    .font(.subheadline)
                HStack {
                    Text("淡入").font(.caption)
                    Slider(value: $model.params.fadeIn, in: 0...10, step: 0.1) { editing in model.setAdjusting(editing) }
                    Text("淡出").font(.caption)
                    Slider(value: $model.params.fadeOut, in: 0...10, step: 0.1) { editing in model.setAdjusting(editing) }
                }
                Picker("曲线", selection: $model.params.fadeCurve) {
                    ForEach(DSP.FadeCurve.allCases) { curve in
                        Text(curve.rawValue).tag(curve)
                    }
                }
                .pickerStyle(.segmented)
                Text("拖动滑杆松手即实时预览（拖动中不渲染，防发热）；保存/导出时按当前参数渲染。")
                    .font(.caption).foregroundColor(.secondary)
            }
            .glassCard()

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("人声降噪（实时生效）").font(.headline)
                    Spacer()
                    Toggle("", isOn: $model.params.denoiseEnabled)
                        .labelsHidden()
                }
                Picker("引擎", selection: $model.params.denoiseEngine) {
                    ForEach(DenoiseEngineKind.allCases) { engine in
                        Text(engine.rawValue).tag(engine)
                    }
                }
                .pickerStyle(.segmented)
                Text("强度 \(Int(model.params.denoiseStrength * 100))%（针对录音人声；强力引擎质量更好，轻量引擎更快）")
                    .font(.subheadline)
                Slider(value: $model.params.denoiseStrength, in: 0...1, step: 0.05) { editing in model.setAdjusting(editing) }
                if model.params.denoiseEnabled {
                    HStack(spacing: 10) {
                        Button("播放原声") { model.playOriginal() }
                            .buttonStyle(GlassButtonStyle())
                        Button("播放降噪后") { model.playPreview() }
                            .buttonStyle(GlassButtonStyle())
                        if let thermal = model.thermalNotice {
                Text(thermal).font(.caption).foregroundColor(.orange)
            }
            if model.isPreviewProcessing {
                            ProgressView().controlSize(.small)
                            Text("降噪处理中…").font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                } else {
                    Text("打开开关即自动降噪预览，调强度/换引擎会自动重新处理。")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            .glassCard()

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("人声 / 背景分离").font(.headline)
                    Spacer()
                    Toggle("", isOn: $model.separationEnabled)
                        .labelsHidden()
                        .disabled(!SeparationEngine.isSupportedOnThisOS)
                }
                Text(SeparationEngine.isSupportedOnThisOS
                        ? "打开开关即自动分离（本地 Demucs 模型，3 分钟左右的歌约需 1 分钟），结果会缓存，重复试听不重跑。"
                        : "分离模型需要 iOS 18 或更高系统，当前系统无法运行；剪辑与人声降噪可正常使用。")
                    .font(.caption).foregroundColor(.secondary)
                if model.separationStale && !model.isSeparating {
                    HStack(spacing: 10) {
                        Text("参数已变化，分离结果是旧的。")
                            .font(.caption).foregroundColor(.orange)
                        Button("重新分离") { model.scheduleSeparation() }
                            .buttonStyle(GlassButtonStyle())
                    }
                }
                if model.isSeparating {
                    HStack(spacing: 10) {
                        ProgressView(value: model.separationProgress)
                            .frame(maxWidth: 180)
                        Text("分离中… \(Int(model.separationProgress * 100))%")
                            .font(.caption).foregroundColor(.secondary)
                        Button("取消", role: .destructive) {
                            model.cancelSeparation()
                        }
                        .buttonStyle(GlassButtonStyle())
                    }
                }
            }
            .glassCard()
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
        .buttonStyle(GlassButtonStyle())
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
                        }.buttonStyle(GlassButtonStyle())
                        Button("保存") {
                            model.saveToLibrary(store: store, url: url, suffix: suffix)
                        }.buttonStyle(GlassButtonStyle())
                        Menu("导出") {
                            Button("WAV") { model.exportShare(format: "WAV", url: url) }
                            Button("M4A") { model.exportShare(format: "M4A", url: url) }
                            Button("MP3 \(mp3Bitrate)k") {
                                model.exportShare(format: "MP3",
                                                  mp3Bitrate: mp3Bitrate, url: url)
                            }
                        }
                        .buttonStyle(GlassButtonStyle())
                    }
                }
            }
            Button("人声+背景一起分享") {
                let urls = [model.vocalsURL, model.backgroundURL].compactMap { $0 }
                model.shareFiles(urls)
            }
            .buttonStyle(GlassButtonStyle())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var exportSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("保存与导出（按当前实时参数）").font(.headline)
            HStack(spacing: 10) {
                Button("保存到文件库") { model.saveToLibrary(store: store) }
                    .buttonStyle(GlassProminentButtonStyle())
                Button("导出 WAV") { model.exportShare(format: "WAV") }
                    .buttonStyle(GlassButtonStyle())
                Button("导出 M4A") { model.exportShare(format: "M4A") }
                    .buttonStyle(GlassButtonStyle())
            }
            HStack(spacing: 10) {
                Text("MP3 码率").font(.subheadline)
                Picker("MP3 码率", selection: $mp3Bitrate) {
                    Text("128k").tag(128)
                    Text("192k").tag(192)
                    Text("320k").tag(320)
                }
                .pickerStyle(.segmented)
                Button("导出 MP3") {
                    model.exportShare(format: "MP3", mp3Bitrate: mp3Bitrate)
                }
                .buttonStyle(GlassButtonStyle())
            }
            Text("WAV 无损体积大；M4A/MP3 体积小，MP3 兼容性最好。")
                .font(.caption).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(model.isProcessing)
    }

    private var processingOverlay: some View {
        ZStack {
            Color.black.opacity(0.35).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView(value: model.progress)
                    .frame(width: 220)
                Text("\(model.processingTitle)中… \(Int(model.progress * 100))%")
                    .foregroundColor(.white)
                Button("取消", role: .destructive) { model.cancelProcessing() }
                    .buttonStyle(GlassButtonStyle())
            }
            .padding(24)
            .glassCard(cornerRadius: 24)
        }
    }
}


/// 波形区子视图：单独观察 player，播放进度刷新只重绘这一小块，
/// 不拖着整个编辑页重绘（发热优化）。
private struct WaveformSectionView: View {
    @ObservedObject var model: EditorViewModel
    @ObservedObject var player: PlayerController

    var body: some View {
        VStack(spacing: 6) {
            WaveformView(peaks: model.peaks, duration: model.duration,
                         selectionStart: $model.selectionStart,
                         selectionEnd: $model.selectionEnd,
                         currentTime: player.currentTime,
                         fadeIn: model.params.fadeIn,
                         fadeOut: model.params.fadeOut) { time in
                player.seek(to: time)
            }
            HStack {
                Text("选区 \(Format.durationPrecise(model.selectionStart)) – \(Format.durationPrecise(model.selectionEnd))")
                Spacer()
                Text("\(Format.durationPrecise(player.currentTime)) / \(Format.duration(model.duration))")
            }
            .font(.caption).foregroundColor(.secondary)
        }
    }
}

/// 播放控制子视图：单独观察 player，图标随 isPlaying 即时切换。
private struct TransportView: View {
    @ObservedObject var model: EditorViewModel
    @ObservedObject var player: PlayerController

    var body: some View {
        HStack(spacing: 20) {
            Spacer()
            Button {
                player.play(from: model.selectionStart, to: model.selectionEnd)
            } label: {
                Label("试听选区", systemImage: "play.circle")
            }
            .buttonStyle(GlassButtonStyle())
            Button {
                player.toggle()
            } label: {
                Image(systemName: player.isPlaying
                      ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 52))
            }
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
            Button {
                player.pause()
                player.seek(to: 0)
            } label: {
                Label("停止", systemImage: "stop.circle")
            }
            .buttonStyle(GlassButtonStyle())
            Spacer()
        }
    }
}
