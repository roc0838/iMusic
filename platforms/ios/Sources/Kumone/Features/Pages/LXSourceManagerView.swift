#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

/// A dedicated LX User API manager. Playback settings intentionally do not
/// live here: this page only selects, imports, reloads, and removes sources.
struct LXSourceManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var lxStore = LXSourceStore.shared
    @StateObject private var lxAPI = LXUserAPIService.shared
    @State private var isImportingFile = false
    @State private var isShowingOnlineImport = false
    @State private var isExportingSource = false
    @State private var sourceExportDocument = LXSourceExportDocument(data: Data())
    @State private var sourceExportFilename = "LX 音源.json"
    @State private var onlineSourceURL = ""
    @State private var isLoadingOnline = false
    @State private var sourceToDelete: LXSourceStore.Source?
    @State private var lxError: String?
    @State private var testingSourceID: String?
    @State private var sourceCheckTask: Task<Void, Never>?
    @State private var sourceCheckResults: [String: LXUserAPIService.SourceCheckResult] = [:]
    @State private var expandedSourceIDs: Set<String> = []
    @StateObject private var healthMonitor = LXSourceHealthMonitor.shared
    /// Batch-delete selection. Entering this mode turns row taps into
    /// checkboxes so 70+ unwanted sources can be removed in one pass.
    @State private var isSelecting = false
    @State private var selectedSourceIDs: Set<String> = []
    @State private var isConfirmingBatchDelete = false

    var body: some View {
        content
        .navigationTitle(isSelecting ? "已选 \(selectedSourceIDs.count) 个" : "LX 音源")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(isSelecting ? "取消" : "完成") {
                    if isSelecting {
                        exitSelection()
                    } else {
                        dismiss()
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if isSelecting {
                    Button(allSourcesSelected ? "取消全选" : "全选") {
                        if allSourcesSelected {
                            selectedSourceIDs.removeAll()
                        } else {
                            selectedSourceIDs = Set(lxStore.sources.map(\.id))
                        }
                    }
                    .disabled(lxStore.sources.isEmpty)
                } else if !lxStore.sources.isEmpty {
                    Button("选择") { isSelecting = true }
                }
            }
            ToolbarItem(placement: .bottomBar) {
                if isSelecting {
                    Button(role: .destructive) {
                        isConfirmingBatchDelete = true
                    } label: {
                        Label("删除所选（\(selectedSourceIDs.count)）", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(selectedSourceIDs.isEmpty)
                }
            }
        }
        .onAppear { healthMonitor.isSourceManagerVisible = true }
        .onDisappear {
            healthMonitor.isSourceManagerVisible = false
            cancelSourceCheck()
        }
        .confirmationDialog(
            "删除所选的 \(selectedSourceIDs.count) 个音源？",
            isPresented: $isConfirmingBatchDelete,
            titleVisibility: .visible
        ) {
            Button("删除 \(selectedSourceIDs.count) 个音源", role: .destructive) {
                lxStore.remove(ids: selectedSourceIDs)
                exitSelection()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后如需恢复，需要重新导入音源脚本。此操作不可撤销。")
        }
        .fileExporter(
            isPresented: $isExportingSource,
            document: sourceExportDocument,
            contentType: .json,
            defaultFilename: sourceExportFilename
        ) { result in
            if case .failure(let error) = result {
                if (error as? CocoaError)?.code == .userCancelled { return }
                lxError = error.localizedDescription
            }
        }
        // UIDocumentPicker is used instead of the higher-level fileImporter
        // because some Files.app providers return a security-scoped URL that
        // cannot be read after the importer sheet dismisses. `asCopy: true`
        // gives the parser a stable local copy for every provider.
        .sheet(isPresented: $isImportingFile) {
            LXSourceDocumentPicker { urls in
                Task { @MainActor in
                    var firstError: Error?
                    for url in urls {
                        do {
                            try await importSourceFile(at: url)
                        } catch {
                            firstError = firstError ?? error
                        }
                    }
                    if let firstError {
                        lxError = firstError.localizedDescription
                    }
                }
            }
        }
        .sheet(isPresented: $isShowingOnlineImport) {
            onlineImportSheet
        }
        .alert("LX 音源", isPresented: Binding(
            get: { lxError != nil },
            set: { if !$0 { lxError = nil } }
        )) {
            Button("关闭", role: .cancel) { lxError = nil }
        } message: {
            Text(lxError ?? "导入失败")
        }
        .alert("确认删除音源？", isPresented: Binding(
            get: { sourceToDelete != nil },
            set: { if !$0 { sourceToDelete = nil } }
        )) {
            Button("删除", role: .destructive) {
                if let sourceToDelete {
                    lxStore.remove(sourceToDelete)
                }
                sourceToDelete = nil
            }
            Button("取消", role: .cancel) { sourceToDelete = nil }
        } message: {
            Text(sourceToDelete?.name ?? "")
        }
    }

    private var allSourcesSelected: Bool {
        !lxStore.sources.isEmpty && selectedSourceIDs.count == lxStore.sources.count
    }

    private func exitSelection() {
        isSelecting = false
        selectedSourceIDs.removeAll()
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                managerHeader
                healthSection
                sourceListSection
                importSection
                statusSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .scrollIndicators(.hidden)
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }

    /// Daily health-check dashboard. The monitor keeps per-source records in
    /// UserDefaults, so the last nightly result is visible without running
    /// anything here.
    private var healthSection: some View {
        glassCard {
            VStack(alignment: .leading, spacing: 12) {
                cardTitle("音源自动体检", systemImage: "stethoscope")

                if let summary = healthMonitor.lastSummary {
                    HStack(spacing: 8) {
                        Image(systemName: summary.failedCount == 0
                              ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(summary.failedCount == 0 ? .green : .orange)
                        Text(Self.summaryText(for: summary))
                            .font(.subheadline.weight(.medium))
                    }
                } else {
                    Text("尚未体检。开启后每天凌晨 3 点自动检测所有已启用音源。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                if healthMonitor.isRunning {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(healthMonitor.progressText.isEmpty ? "体检进行中…" : healthMonitor.progressText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle("每天凌晨 3 点自动检测", isOn: $healthMonitor.autoCheckEnabled)
                    .font(.caption)
                    .tint(Theme.accent)
                Toggle("失败的音源自动移到最后", isOn: $healthMonitor.autoDemoteEnabled)
                    .font(.caption)
                    .tint(Theme.accent)
                Toggle("连续 3 次失败自动禁用", isOn: $healthMonitor.autoDisableEnabled)
                    .font(.caption)
                    .tint(Theme.accent)

                Button {
                    Task { @MainActor in
                        await healthMonitor.runHealthCheck(trigger: "manual")
                    }
                } label: {
                    if healthMonitor.isRunning {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    } else {
                        Label("立即体检全部音源", systemImage: "checkmark.seal")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(healthMonitor.isRunning || lxStore.playbackSources.isEmpty)

                Text("体检会为每个音源请求一次公开歌曲的播放地址，在隔离环境中运行，不影响正在播放的音乐。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private static func summaryText(for summary: LXSourceHealthMonitor.Summary) -> String {
        var text = "上次体检 \(Self.shortDateFormatter.string(from: summary.checkedAt))：可用 \(summary.availableCount)"
        if summary.failedCount > 0 { text += " · 失败 \(summary.failedCount)" }
        if summary.skippedCount > 0 { text += " · 跳过 \(summary.skippedCount)" }
        if summary.adjustedCount > 0 { text += " · 已调整 \(summary.adjustedCount)" }
        return text
    }

    /// Shared formatter: creating one per row per render was measurable with
    /// 70+ rows, because DateFormatter construction is expensive.
    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private var managerHeader: some View {
        HStack(spacing: 14) {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 44))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Theme.accent)

            VStack(alignment: .leading, spacing: 4) {
                Text("LX User API")
                    .font(.title2.weight(.bold))
                Text(lxStore.selectedSource.map { "当前使用：\($0.name)" } ?? "导入音源后即可开始搜索和播放")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
    }

    private var sourceListSection: some View {
        glassCard {
            VStack(alignment: .leading, spacing: 14) {
                cardTitle("已添加的音源", systemImage: "checkmark.shield")
                HStack(spacing: 8) {
                    Label("已启用 \(lxStore.playbackSources.count) 个", systemImage: "bolt.fill")
                    Text("·")
                    Text("点击卡片切换首选源")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if lxStore.sources.isEmpty {
                    emptySourceView
                } else {
                    // 70+ sources are common here. A plain VStack built every
                    // row (Toggle, Menu, Link, badges) up front, which is what
                    // made scrolling stutter; LazyVStack only realises what is
                    // on screen.
                    LazyVStack(spacing: 10) {
                        ForEach(lxStore.sources) { source in
                            modernSourceRow(source)
                        }
                    }
                }

                Text("可同时启用多个音源。播放时会优先使用当前源，失败后按启用顺序自动备用。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var emptySourceView: some View {
        VStack(spacing: 8) {
            Image(systemName: "waveform.badge.plus")
                .font(.system(size: 28))
                .foregroundStyle(Theme.accent)
            Text("还没有 LX 音源")
                .font(.headline)
            Text("请导入 LX User API 文件，或添加在线脚本链接。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    private var importSection: some View {
        glassCard {
            VStack(alignment: .leading, spacing: 12) {
                cardTitle("添加音源", systemImage: "plus.circle")
                HStack(spacing: 10) {
                    importAction(
                        title: "从文件导入",
                        subtitle: ".js / .json / .txt / 无扩展名",
                        systemImage: "doc.badge.plus"
                    ) {
                        isImportingFile = true
                    }
                    importAction(
                        title: "从在线链接导入",
                        subtitle: "下载后保存到本机",
                        systemImage: "link.badge.plus"
                    ) {
                        onlineSourceURL = ""
                        isShowingOnlineImport = true
                    }
                }
                Button {
                    importClipboard()
                } label: {
                    Label("从剪贴板导入音源文本", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                Text("导入后会自动选中并加载该音源；播放时不会再次请求在线链接。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var statusSection: some View {
        glassCard {
            VStack(alignment: .leading, spacing: 12) {
                cardTitle("当前音源状态", systemImage: "waveform.path.ecg")
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle()
                        .fill(lxStore.selectedSource == nil ? Color.orange : Color.green)
                        .frame(width: 8, height: 8)
                    Text(lxAPI.statusMessage)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(2)
                }

                if !activeCapabilitiesText.isEmpty {
                    Text(activeCapabilitiesText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
                }

                if let source = lxStore.selectedSource,
                   let result = sourceCheckResults[source.id] {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: statusIcon(for: result))
                            .foregroundStyle(statusColor(for: result))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(result.message)
                                .font(.subheadline.weight(.medium))
                            if let detail = result.detail {
                                Text(detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                HStack(spacing: 10) {
                    Button("重新加载") {
                        lxAPI.loadSelectedSource()
                    }
                    .buttonStyle(.bordered)
                    .disabled(lxStore.selectedSource == nil)

                    Button {
                        if let source = lxStore.selectedSource {
                            checkSource(source)
                        }
                    } label: {
                        if testingSourceID == lxStore.selectedID {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                        } else {
                            Label("测试音源", systemImage: "checkmark.shield")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(lxStore.selectedSource == nil || testingSourceID != nil)
                }

                Text("测试会请求一首公开歌曲的 musicUrl，只检查播放地址是否有效，不会保存或下载歌曲。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func glassCard<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(16)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            }
    }

    private func cardTitle(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.headline.weight(.semibold))
            .foregroundStyle(.primary)
    }

    private func importAction(
        title: String,
        subtitle: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: systemImage)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
            .padding(12)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var activeCapabilitiesText: String {
        lxAPI.capabilities
            .filter { !$0.value.isEmpty && $0.key != "sd" }
            .map { "\(LXCatalogPlatform.displayName(for: $0.key))：\($0.value.joined(separator: ", "))" }
            .sorted()
            .joined(separator: "\n")
    }

    @ViewBuilder
    private func modernSourceRow(_ source: LXSourceStore.Source) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    if isSelecting {
                        toggleSelection(source.id)
                    } else {
                        lxStore.select(source.id)
                    }
                } label: {
                    Image(systemName: isSelecting
                          ? (selectedSourceIDs.contains(source.id)
                             ? "checkmark.circle.fill" : "circle")
                          : (lxStore.selectedID == source.id
                             ? "checkmark.circle.fill" : "circle"))
                        .font(.system(size: 28))
                        .foregroundStyle(rowLeadingTint(for: source))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isSelecting
                                    ? "选择 \(source.name)"
                                    : "选择音源 \(source.name)")
                .accessibilityValue(isSelecting
                                    ? (selectedSourceIDs.contains(source.id) ? "已选中" : "未选中")
                                    : (lxStore.selectedID == source.id ? "当前音源" : "未选择"))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(source.name)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                        if source.kind == .musicFree {
                            Text("插件")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .background(.quaternary, in: Capsule())
                        }
                        if lxStore.selectedID == source.id {
                            Text("当前")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    let detail = [source.author, source.version]
                        .filter { !$0.isEmpty }
                        .joined(separator: " · ")
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !isSelecting {
                    Button {
                        checkSource(source)
                    } label: {
                        if testingSourceID == source.id {
                            ProgressView()
                                .frame(width: 44, height: 44)
                        } else {
                            Image(systemName: "checkmark.shield")
                                .font(.body.weight(.semibold))
                                .frame(width: 44, height: 44)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(testingSourceID != nil)
                    .accessibilityLabel("测试音源 \(source.name)")

                    Menu {
                        Button {
                            exportSource(source)
                        } label: {
                            Label("导出音源脚本", systemImage: "square.and.arrow.up")
                        }
                        Button(role: .destructive) {
                            sourceToDelete = source
                        } label: {
                            Label("删除音源", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.body.weight(.semibold))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("更多 \(source.name) 操作")
                }
            }

            if !source.description.isEmpty, !isSelecting {
                VStack(alignment: .leading, spacing: 6) {
                    Text(source.description)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .lineLimit(expandedSourceIDs.contains(source.id) ? nil : 3)
                        .fixedSize(horizontal: false, vertical: true)

                    Button {
                        if expandedSourceIDs.contains(source.id) {
                            expandedSourceIDs.remove(source.id)
                        } else {
                            expandedSourceIDs.insert(source.id)
                        }
                    } label: {
                        Label(
                            expandedSourceIDs.contains(source.id) ? "收起描述" : "展开完整描述",
                            systemImage: expandedSourceIDs.contains(source.id)
                                ? "chevron.up" : "chevron.down"
                        )
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.accent)
                    .frame(minHeight: 32, alignment: .leading)
                }
                .padding(.leading, 54)
            }

            if let result = sourceCheckResults[source.id] {
                HStack(spacing: 4) {
                    Image(systemName: statusIcon(for: result))
                    Text(result.message)
                }
                .font(.caption)
                .foregroundStyle(statusColor(for: result))
                .padding(.leading, 54)
            } else if let record = healthMonitor.records[source.id] {
                // The persisted nightly result: shown until a manual check
                // replaces it for this source.
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Image(systemName: healthStatusIcon(for: record))
                        Text(healthStatusText(for: record))
                    }
                    .font(.caption)
                    .foregroundStyle(healthStatusColor(for: record))
                    if let detail = record.detail, record.status == .unavailable {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(.leading, 54)
            }

            if !isSelecting {
                HStack(spacing: 14) {
                    Toggle(
                        "启用备用播放",
                        isOn: Binding(
                            get: { lxStore.isEnabled(source.id) },
                            set: { lxStore.setEnabled(source.id, enabled: $0) }
                        )
                    )
                    .font(.caption)
                    .tint(Theme.accent)
                    .accessibilityLabel("启用 \(source.name) 作为备用音源")

                    Spacer(minLength: 0)

                    if let sourceURL = source.sourceURL, let url = URL(string: sourceURL) {
                        Link(destination: url) {
                            Label("在线链接", systemImage: "link")
                                .font(.caption)
                        }
                    } else if !source.homepage.isEmpty, let url = URL(string: source.homepage) {
                        Link(destination: url) {
                            Label("主页", systemImage: "link")
                                .font(.caption)
                        }
                    }
                }
                .padding(.leading, 54)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        // Only attached while selecting: a permanent row tap gesture would
        // compete with the row's own Toggle / Menu / Link for the touch.
        .onTapGesture(enabled: isSelecting) {
            toggleSelection(source.id)
        }
        .padding(10)
        .background(
            rowBackground(for: source),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    rowStroke(for: source),
                    lineWidth: 1
                )
        }
    }

    private func toggleSelection(_ id: String) {
        if selectedSourceIDs.contains(id) {
            selectedSourceIDs.remove(id)
        } else {
            selectedSourceIDs.insert(id)
        }
    }

    private func rowLeadingTint(for source: LXSourceStore.Source) -> Color {
        if isSelecting {
            return selectedSourceIDs.contains(source.id) ? Theme.accent : .secondary
        }
        return lxStore.selectedID == source.id ? Theme.accent : .secondary
    }

    private func rowBackground(for source: LXSourceStore.Source) -> Color {
        if isSelecting {
            return selectedSourceIDs.contains(source.id)
                ? Theme.accent.opacity(0.10)
                : Color.primary.opacity(0.045)
        }
        return lxStore.selectedID == source.id
            ? Theme.accent.opacity(0.10)
            : Color.primary.opacity(0.045)
    }

    private func rowStroke(for source: LXSourceStore.Source) -> Color {
        if isSelecting {
            return selectedSourceIDs.contains(source.id)
                ? Theme.accent.opacity(0.35)
                : Color.primary.opacity(0.06)
        }
        return lxStore.selectedID == source.id
            ? Theme.accent.opacity(0.35)
            : Color.primary.opacity(0.06)
    }

    @ViewBuilder
    private func sourceRow(_ source: LXSourceStore.Source) -> some View {
        HStack(spacing: 8) {
            Button {
                lxStore.select(source.id)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: lxStore.selectedID == source.id
                          ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(lxStore.selectedID == source.id ? Theme.accent : .secondary)
                        .frame(width: 32, height: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(source.name)
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                            if lxStore.selectedID == source.id {
                                Text("当前")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                        let detail = [source.author, source.version]
                            .filter { !$0.isEmpty }
                            .joined(separator: " · ")
                        if !detail.isEmpty {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if !source.description.isEmpty {
                            Text(source.description)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(2)
                        }
                        if let result = sourceCheckResults[source.id] {
                            HStack(spacing: 4) {
                                Image(systemName: statusIcon(for: result))
                                Text(result.message)
                            }
                            .font(.caption)
                            .foregroundStyle(statusColor(for: result))
                        }
                        if let sourceURL = source.sourceURL, let url = URL(string: sourceURL) {
                            Link(destination: url) {
                                Label("查看在线链接", systemImage: "link")
                                    .font(.caption)
                            }
                        } else if !source.homepage.isEmpty, let url = URL(string: source.homepage) {
                            Link(destination: url) {
                                Label("查看主页", systemImage: "link")
                                    .font(.caption)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(minHeight: 56)

            Toggle(
                "\u{542f}\u{7528} \(source.name)",
                isOn: Binding(
                    get: { lxStore.isEnabled(source.id) },
                    set: { lxStore.setEnabled(source.id, enabled: $0) }
                )
            )
            .labelsHidden()
            .frame(width: 52)
            .accessibilityLabel("\u{542f}\u{7528}\u{97f3}\u{6e90} \(source.name)")

            Button {
                checkSource(source)
            } label: {
                if testingSourceID == source.id {
                    ProgressView()
                        .frame(width: 44, height: 44)
                } else {
                    Image(systemName: "checkmark.shield")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.borderless)
            .disabled(testingSourceID != nil)
            .accessibilityLabel("测试音源 \(source.name)")

            Button(role: .destructive) {
                sourceToDelete = source
            } label: {
                Image(systemName: "trash")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("删除音源 \(source.name)")
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                sourceToDelete = source
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func importSourceFile(at url: URL) async throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        // Read the security-scoped URL directly first. Coordinating the URL
        // before reading it breaks some Files.app providers (especially local
        // Downloads and iCloud Drive) even though the file is available.
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch let directError {
            // A few document providers only expose a stable URL while it is
            // being coordinated. Keep this as a fallback, not the main path.
            var coordinationError: NSError?
            var coordinatedData: Data?
            NSFileCoordinator().coordinate(
                readingItemAt: url,
                options: [],
                error: &coordinationError
            ) { coordinatedURL in
                coordinatedData = try? Data(contentsOf: coordinatedURL, options: .mappedIfSafe)
            }

            if let coordinatedData {
                data = coordinatedData
            } else {
                // Some providers return a temporary URL that cannot be mapped
                // directly. Copying it into our process first gives the
                // parser a normal local file and also prevents a revoked
                // provider URL from being retained by the app.
                let temporaryURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("moumusic-lx-import-\(UUID().uuidString)")
                do {
                    try FileManager.default.copyItem(at: url, to: temporaryURL)
                    defer { try? FileManager.default.removeItem(at: temporaryURL) }
                    data = try Data(contentsOf: temporaryURL, options: .mappedIfSafe)
                } catch {
                    throw coordinationError ?? directError
                }
            }
        }

        guard !data.isEmpty else {
            throw LXSourceStore.ImportError.readFailed
        }
        guard data.count <= 16_000_000 else {
            throw LXSourceStore.ImportError.tooLarge
        }

        let withoutExtension = url.deletingPathExtension().lastPathComponent
        let suggestedName = withoutExtension.isEmpty ? url.lastPathComponent : withoutExtension

        try await lxStore.importSourceData(
            data,
            suggestedName: suggestedName.isEmpty ? "LX 音源" : suggestedName
        )
    }

    private var onlineImportSheet: some View {
        NavigationStack {
            Form {
                Section("在线脚本链接") {
                    TextField("https://example.com/source.js", text: $onlineSourceURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Text("导入时下载并保存本地副本，播放时使用本地副本，不会每次播放都重复请求该链接。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section {
                    Button {
                        importOnlineSource()
                    } label: {
                        if isLoadingOnline {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                        } else {
                            Text("下载并添加")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .disabled(isLoadingOnline || onlineSourceURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle("添加在线音源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { isShowingOnlineImport = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func importOnlineSource() {
        isLoadingOnline = true
        let url = onlineSourceURL
        Task {
            do {
                try await lxStore.importOnlineScript(url)
                isShowingOnlineImport = false
            } catch {
                lxError = error.localizedDescription
            }
            isLoadingOnline = false
        }
    }

    private func checkSource(_ source: LXSourceStore.Source) {
        guard testingSourceID == nil else { return }
        testingSourceID = source.id
        sourceCheckTask = Task { @MainActor in
            let result = await lxAPI.checkSource(source)
            guard !Task.isCancelled else { return }
            sourceCheckResults[source.id] = result
            testingSourceID = nil
            sourceCheckTask = nil
        }
    }

    private func cancelSourceCheck() {
        sourceCheckTask?.cancel()
        sourceCheckTask = nil
        testingSourceID = nil
    }

    private func statusIcon(for result: LXUserAPIService.SourceCheckResult) -> String {
        return switch result.status {
        case .available: "checkmark.circle.fill"
        case .unavailable: "xmark.circle.fill"
        case .requiresTrack: "questionmark.circle.fill"
        }
    }

    private func statusColor(for result: LXUserAPIService.SourceCheckResult) -> Color {
        return switch result.status {
        case .available: .green
        case .unavailable: .red
        case .requiresTrack: .orange
        }
    }

    private func healthStatusIcon(for record: LXSourceHealthMonitor.Record) -> String {
        return switch record.status {
        case .available: "checkmark.circle.fill"
        case .unavailable: "xmark.circle.fill"
        case .requiresTrack: "questionmark.circle.fill"
        case .skipped: "minus.circle.fill"
        }
    }

    private func healthStatusColor(for record: LXSourceHealthMonitor.Record) -> Color {
        return switch record.status {
        case .available: .green
        case .unavailable: .red
        case .requiresTrack, .skipped: .orange
        }
    }

    private func healthStatusText(for record: LXSourceHealthMonitor.Record) -> String {
        var text = "\(record.message)（\(Self.shortDateFormatter.string(from: record.checkedAt))"
        if record.consecutiveFailures > 1 {
            text += "，连续失败 \(record.consecutiveFailures) 天"
        }
        text += "）"
        if record.demoted { text += " 已移到最后" }
        if record.disabled { text += " 已自动禁用" }
        return text
    }

    private func importClipboard() {
        let pasteboard = UIPasteboard.general
        if let text = pasteboard.string,
           let data = text.data(using: .utf8) {
            importClipboardData(data, suggestedName: "剪贴板音源")
            return
        }
        if let data = pasteboard.data(forPasteboardType: UTType.data.identifier) {
            importClipboardData(data, suggestedName: "剪贴板音源")
            return
        }
        lxError = "剪贴板中没有可识别的音源文本或文件数据"
    }

    private func importClipboardData(_ data: Data, suggestedName: String) {
        Task { @MainActor in
            do {
                try await lxStore.importSourceData(data, suggestedName: suggestedName)
            } catch {
                lxError = error.localizedDescription
            }
        }
    }

    private func exportSource(_ source: LXSourceStore.Source) {
        do {
            sourceExportDocument = LXSourceExportDocument(data: try lxStore.exportData(source))
            let allowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
            let safeName = source.name.unicodeScalars
                .map { allowedCharacters.contains($0) ? String($0) : "_" }
                .joined()
                .trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
            sourceExportFilename = "\(safeName.isEmpty ? "lx-source" : safeName).json"
            isExportingSource = true
        } catch {
            lxError = error.localizedDescription
        }
    }
}

private struct LXSourceExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct LXSourceDocumentPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        var contentTypes: [UTType] = [.item, .data, .json, .plainText]
        if let javascript = UTType(filenameExtension: "js") {
            contentTypes.append(javascript)
        }
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes,
            asCopy: true
        )
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void

        init(onPick: @escaping ([URL]) -> Void) {
            self.onPick = onPick
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !urls.isEmpty else { return }
            onPick(urls)
        }
    }

}

extension View {
    /// Attaches `action` as a tap gesture only while `condition` is true.
    /// Used by the source manager so the row-level tap that drives batch
    /// selection exists solely in selection mode, leaving the row's own
    /// Toggle / Menu / Link untouched the rest of the time.
    @ViewBuilder
    func onTapGesture(enabled condition: Bool, perform action: @escaping () -> Void) -> some View {
        if condition {
            self.onTapGesture(perform: action)
        } else {
            self
        }
    }
}
#endif
