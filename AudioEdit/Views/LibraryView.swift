import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject var store: LibraryStore
    @State private var selectionMode = false
    @State private var selectedIDs: Set<String> = []
    @State private var renameTarget: AudioFileItem?
    @State private var renameText = ""
    @State private var merging = false
    @State private var mergeProgress: Double = 0
    @State private var notice: String?
    @State private var path: [AudioFileItem] = []

    var body: some View {
        NavigationStack(path: $path) {
            rootContent
        }
    }

    private var rootContent: some View {
        ZStack {
            GlassBackground()
            Group {
            if store.items.isEmpty {
                emptyState
            } else {
                list
            }
            }
        }
        .navigationTitle("Audio Edit")
        .navigationDestination(for: AudioFileItem.self) { item in
            EditorView(item: item)
        }
        .toolbar { toolbarContent }
        // 提示/重命名 alert 直接挂主视图；文件选取走 UIKit
        // UIDocumentPickerViewController，不再用 SwiftUI fileImporter
        // （呈现/回调被吞，选了文件没反应）。
        .alert("提示", isPresented: Binding(
            get: { notice != nil || store.errorMessage != nil },
            set: { if !$0 { notice = nil; store.errorMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(notice ?? store.errorMessage ?? "")
        }
        .alert("重命名", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } })) {
            TextField("新名称", text: $renameText)
            Button("取消", role: .cancel) { renameTarget = nil }
            Button("保存") {
                if let target = renameTarget {
                    store.rename(target, to: renameText)
                }
                renameTarget = nil
            }
        }
        .overlay { progressOverlay }
        .onChange(of: store.externalOpenItem) { item in
            if let item {
                path = [item]
                store.externalOpenItem = nil
            }
        }
        .onAppear {
            store.refresh()
            store.importInboxIfNeeded()
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .navigationBarLeading) {
            NavigationLink {
                LicensesView()
            } label: {
                Image(systemName: "info.circle")
            }
            .accessibilityLabel("关于与开源许可")
            NavigationLink {
                ImportLogView()
            } label: {
                Image(systemName: "list.bullet.rectangle")
            }
            .accessibilityLabel("导入日志")
        }
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            if selectionMode {
                Button("合并所选") { mergeSelected() }
                    .disabled(selectedIDs.count < 2 || merging)
                Button("完成") {
                    selectionMode = false
                    selectedIDs = []
                }
            } else {
                Button {
                    selectionMode = true
                } label: {
                    Image(systemName: "checkmark.circle")
                }
                .accessibilityLabel("多选合并")
                Button {
                    presentImporter()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("导入音频")
            }
        }
    }

    @ViewBuilder
    private var progressOverlay: some View {
        if store.isImporting {
            VStack(spacing: 12) {
                ProgressView()
                Text("导入中…")
            }
            .padding(24)
            .glassCard(cornerRadius: 24)
        } else if merging {
            VStack(spacing: 12) {
                ProgressView(value: mergeProgress).frame(width: 200)
                Text("合并中… \(Int(mergeProgress * 100))%")
            }
            .padding(24)
            .glassCard(cornerRadius: 24)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform")
                .font(.system(size: 56))
                .foregroundColor(.secondary)
            Text("还没有音频文件").font(.headline)
            Text("点右上角 + 导入，或在其他 App 里对音频文件选「用 Audio Edit 打开」。\n支持 MP3、M4A、WAV、FLAC、AAC、AIFF，以及 MP4/MOV 的声音。")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Button("导入音频") { presentImporter() }
                .buttonStyle(GlassProminentButtonStyle())
            Button("生成测试音频") { store.makeTestAudio() }
                .buttonStyle(GlassButtonStyle())
            Text("导入没反应时，点左上角日志图标截图。")
                .font(.caption).foregroundColor(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var list: some View {
        List {
            ForEach(store.items) { item in
                HStack(spacing: 12) {
                    if selectionMode {
                        Image(systemName: selectedIDs.contains(item.id)
                              ? "checkmark.circle.fill" : "circle")
                            .foregroundColor(selectedIDs.contains(item.id)
                                             ? .accentColor : .secondary)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.name).lineLimit(1)
                        Text("\(item.format) · \(Format.duration(item.duration)) · \(Format.fileSize(item.size))")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    if !selectionMode {
                        Image(systemName: "chevron.right")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 10)
                .glassCard(cornerRadius: 16)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .contentShape(Rectangle())
                .onTapGesture {
                    if selectionMode {
                        if selectedIDs.contains(item.id) {
                            selectedIDs.remove(item.id)
                        } else {
                            selectedIDs.insert(item.id)
                        }
                    } else {
                        path = [item]
                    }
                }
                .contextMenu {
                    Button {
                        renameTarget = item
                        renameText = item.baseName
                    } label: {
                        Label("重命名", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        store.delete(item)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        store.delete(item)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                    Button {
                        renameTarget = item
                        renameText = item.baseName
                    } label: {
                        Label("重命名", systemImage: "pencil")
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func presentImporter() {
        DocumentPickerPresenter.present(
            onPick: { urls in
                store.importFiles(urls, source: "文件选择器") { imported, failures in
                    if failures.isEmpty, imported.count == 1,
                       let item = imported.first {
                        path = [item]
                    } else if failures.isEmpty {
                        notice = "已导入 \(imported.count) 个文件"
                    }
                }
            },
            onCancel: {},
            onError: { message in
                notice = "导入失败：\(message)"
            })
    }

    private func mergeSelected() {
        let urls = store.items.filter { selectedIDs.contains($0.id) }.map(\.url)
        guard urls.count >= 2 else { return }
        merging = true
        mergeProgress = 0
        Task {
            do {
                let out = try await EditEngine.merge(inputs: urls) { value in
                    Task { @MainActor in mergeProgress = value }
                }
                await MainActor.run {
                    store.saveResult(from: out, suggestedName: "合并音频.wav")
                    notice = "已合并 \(urls.count) 个文件并存入文件库"
                    selectionMode = false
                    selectedIDs = []
                }
            } catch {
                await MainActor.run {
                    notice = "合并失败：\(error.localizedDescription)"
                }
            }
            await MainActor.run { merging = false }
        }
    }
}
