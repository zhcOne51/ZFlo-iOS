import SwiftUI
import UIKit
import Combine

/// 片源：照抄手机网页版 SourcesView.jsx
/// 顶部源 chips 横滑筛选 + 卡片网格 + 触底自动加载更多（无感下滑刷新）
/// 源管理（添加/编辑/删除/刷新）收进右上角菜单。
struct SourcesView: View {
    @EnvironmentObject var appState: AppState
    @State private var sources: [SourceItem] = []
    @State private var videos: [VideoFile] = []
    @State private var scope: String = "all"           // all / sourceId
    @State private var loading = false
    @State private var loadingMore = false
    @State private var hasMore = false
    @State private var total = 0
    @State private var refreshingAll = false
    @State private var showingAdd = false
    @State private var showingPreferences = false
    @State private var showingManage = false
    @State private var errorText: String?
    @State private var pickerVideo: VideoFile?
    @State private var loadSeq = 0
    @State private var reloadWork: DispatchWorkItem?
    @State private var lastAutoLoadAt: Date = .distantPast

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !sources.isEmpty {
                    chipsBar
                }
                content
            }
            .background(Color.background.ignoresSafeArea())
            .navigationTitle("片源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        if refreshingAll {
                            ProgressView()
                        }
                        Button { showingAdd = true } label: {
                            Image(systemName: "plus")
                        }
                        Menu {
                            Button { Task { await refreshAll() } } label: {
                                Label("刷新全部源", systemImage: "arrow.clockwise")
                            }
                            Button { showingManage = true } label: {
                                Label("管理源", systemImage: "list.bullet")
                            }
                            Button { showingPreferences = true } label: {
                                Label("源管理偏好", systemImage: "gearshape")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
            .sheet(isPresented: $showingAdd) {
                AddSourceSheet { source in
                    // 上次添加后刷新失败的源再次重试：复用旧 id，避免 url 唯一约束冲突
                    var candidate = source
                    if let existing = Database.shared.source(url: source.url) {
                        candidate.id = existing.id
                        candidate.createdAt = existing.createdAt
                        candidate.origin = existing.origin
                        candidate.originSourceId = existing.originSourceId
                        candidate.subscriptionKey = existing.subscriptionKey
                    }
                    Database.shared.upsertSource(candidate)
                    let result = await SourceService.shared.refresh(source: candidate)
                    await MainActor.run { reloadSources() }
                    return result
                }
            }
            .sheet(isPresented: $showingPreferences) {
                SourcePreferencesView()
            }
            .sheet(isPresented: $showingManage) {
                SourceManageView(onChanged: { reloadSources() }, onPlay: { video, queue in
                    // 管理源 sheet 还开着时不能直接弹 RootView 的 fullScreenCover；
                    // 先收起 sheet，稍后再播放。
                    showingManage = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        appState.play(video: video, queue: queue)
                    }
                })
            }
            .sheet(item: $pickerVideo) { video in
                SourcePickerSheet(video: video) { picked in
                    pickerVideo = nil
                    // 等选源 sheet 收起后再弹全屏播放器，避免两个 presentation 撞车
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        play(picked)
                    }
                }
            }
            .alert("操作失败", isPresented: Binding(
                get: { errorText != nil },
                set: { if !$0 { errorText = nil } }
            )) {
                Button("好", role: .cancel) { errorText = nil }
            } message: {
                Text(errorText ?? "")
            }
            .onAppear {
                reloadSources()
                loadVideos()
            }
            .onChange(of: appState.currentTab) { _, tab in
                if tab == .sources {
                    reloadSources()
                    loadVideos()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .zfloSourceDidUpdate)) { _ in
                // 不可见的片源 Tab 不触发全表重算；批量刷新通知用尾随防抖（静默 0.8s 后只刷一次）
                guard appState.currentTab == .sources else { return }
                reloadWork?.cancel()
                let work = DispatchWorkItem {
                    Task { @MainActor in
                        reloadSources()
                        loadVideos()
                    }
                }
                reloadWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
            }
        }
    }

    // MARK: - 源 chips（对齐 .vh-sources-chips）

    private var chipsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(id: "all", name: "全部源", count: nil)
                ForEach(sources) { source in
                    chip(id: source.id, name: source.name, count: source.itemCount > 0 ? source.itemCount : nil)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private func chip(id: String, name: String, count: Int?) -> some View {
        Button {
            guard scope != id else { return }
            scope = id
            loadVideos()
        } label: {
            HStack(spacing: 5) {
                Text(name)
                    .lineLimit(1)
                if let count {
                    Text("\(count)")
                        .font(.system(size: 11))
                        .foregroundColor(scope == id ? .accent : .textTertiary)
                }
            }
            .font(.system(size: 13))
            .foregroundColor(scope == id ? .accent : .textSecondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(scope == id ? Color.accent.opacity(0.12) : Color.clear)
            )
            .overlay(
                Capsule()
                    .stroke(scope == id ? Color.accent : Color.separator, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 内容区（网格 + 触底加载）

    @ViewBuilder
    private var content: some View {
        if videos.isEmpty && loading {
            ScrollView { SkeletonGrid() }
        } else if videos.isEmpty {
            EmptyStateView(icon: "antenna.radiowaves.left.and.right",
                           title: "添加片源",
                           subtitle: "支持采集接口（苹果CMS）、M3U/TXT 直播源、TVBox 订阅",
                           actionTitle: "添加源") { showingAdd = true }
        } else {
            // 计数行（对齐 .vh-sources-meta）
            let countRow = HStack {
                Text("已加载 \(videos.count)\(total > 0 ? " / \(total)" : "") 条")
                    .font(.system(size: 12))
                    .foregroundColor(.textTertiary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)

            VideoGrid(
                videos: videos,
                onPlay: handleTap,
                onRefresh: { await refreshCurrent() },
                onItemAppear: { index in
                    // 无感下滑：接近底部时自动补下一页；隐藏 tab 不触发，且限制最小间隔防止短列表连环翻页刷爆数据库
                    guard appState.currentTab == .sources, !loadingMore, hasMore else { return }
                    guard index >= videos.count - 12 else { return }
                    guard Date().timeIntervalSince(lastAutoLoadAt) > 1.5 else { return }
                    lastAutoLoadAt = Date()
                    loadMore()
                },
                header: AnyView(countRow),
                footer: AnyView(GridFooter(loading: loadingMore,
                                           hasMore: hasMore,
                                           loadingText: "加载更多…"))
            )
        }
    }

    // MARK: - 数据

    private var scopedSources: [SourceItem] {
        if scope == "all" { return sources.filter { !$0.isSubscription } }
        return sources.filter { $0.id == scope }
    }

    private func reloadSources() {
        // 订阅源本身没有视频条目（视频挂在派生子源上），不能出现在 chips 里
        let all = Database.shared.allSources()
        let filtered = all
            .filter { $0.enabled && !$0.isSubscription }
            .sorted { lhs, rhs in
                lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        sources = filtered
        // 当前选中的源被删除/禁用后回到「全部源」，避免一直显示空列表
        if scope != "all", !filtered.contains(where: { $0.id == scope }) {
            scope = "all"
        }
        let targets = scope == "all" ? filtered : filtered.filter { $0.id == scope }
        total = targets.reduce(0) { $0 + $1.itemCount }
        hasMore = targets.contains { SourceService.shared.hasMore(sourceId: $0.id, knownSource: $0) }
    }

    private func loadVideos() {
        loading = true
        loadSeq += 1
        let seq = loadSeq
        let currentScope = scope
        let scopeSources = scopedSources
        // 数据库全表读取、排序、跨源正则去重全部放后台线程，绝不在主线程跑
        Task.detached(priority: .userInitiated) {
            let list: [VideoFile]
            if currentScope == "all" {
                list = Database.shared.allVideos().filter(\.isSource)
            } else {
                list = Database.shared.sourceVideos(sourceId: currentScope)
            }
            let sorted = list.sorted { lhs, rhs in
                let b1 = lhs.sourceBatch ?? 0, b2 = rhs.sourceBatch ?? 0
                if b1 != b2 { return b1 < b2 }
                return (lhs.sourceOrder ?? 0) < (rhs.sourceOrder ?? 0)
            }
            let deduped = SourceDedupe.dedupe(sorted)
            let targetHasMore = scopeSources.contains { SourceService.shared.hasMore(sourceId: $0.id, knownSource: $0) }
            let targetTotal = scopeSources.reduce(0) { $0 + $1.itemCount }
            await MainActor.run {
                // 快速切换 chips 时，只接受最新一次请求的结果
                guard seq == loadSeq else { return }
                videos = deduped
                total = targetTotal
                hasMore = targetHasMore
                loading = false
            }
        }
    }

    /// 触底自动补页：当前范围内的源逐个 loadMore，抓回新条目后追加
    private func loadMore() {
        guard hasMore, !loadingMore else { return }
        loadingMore = true
        let targets = scopedSources
        Task {
            var fetched = 0
            for source in targets {
                let count = await SourceService.shared.loadMore(sourceId: source.id)
                fetched += count
                // 一次翻一页：有结果就停下，等下一次触底再继续
                if count > 0 { break }
            }
            await MainActor.run {
                loadingMore = false
                hasMore = targets.contains { SourceService.shared.hasMore(sourceId: $0.id) }
                if fetched > 0 { loadVideos() }
            }
        }
    }

    private func refreshCurrent() async {
        let targets = scopedSources
        guard !targets.isEmpty else { return }
        for source in targets {
            _ = await SourceService.shared.refresh(source: source, force: true)
        }
        await MainActor.run {
            reloadSources()
            loadVideos()
        }
    }

    private func refreshAll() async {
        refreshingAll = true
        await SourceService.shared.refreshAll(force: true) { _, _ in }
        await MainActor.run {
            refreshingAll = false
            reloadSources()
            loadVideos()
        }
    }

    // MARK: - 播放

    private func handleTap(_ video: VideoFile) {
        // 跨源合并卡：点击弹选源窗，与网页版 SourcePickerSheet 一致
        if let variants = video.variants, variants.count > 1 {
            pickerVideo = video
            return
        }
        play(video)
    }

    private func play(_ video: VideoFile) {
        let queue = videos
        appState.play(video: video, queue: queue.isEmpty ? [video] : queue)
    }
}

// MARK: - 选源弹窗（对齐 SourcePickerSheet）

struct SourcePickerSheet: View {
    let video: VideoFile
    let onSelect: (VideoFile) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(video.variants ?? [], id: \.id) { variant in
                        Button {
                            onSelect(SourceDedupe.playable(from: video, variant: variant))
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(variant.sourceName)
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundColor(.textPrimary)
                                    if let remarks = variant.remarks, !remarks.isEmpty {
                                        Text(remarks)
                                            .font(.system(size: 11))
                                            .foregroundColor(.textTertiary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                if let label = variant.resolutionLabel, !label.isEmpty {
                                    Text(label)
                                        .font(.system(size: 10))
                                        .foregroundColor(.textSecondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.surfaceElevated, in: RoundedRectangle(cornerRadius: 6))
                                }
                                Image(systemName: "play.fill")
                                    .font(.system(size: 11))
                                    .foregroundColor(.accent)
                            }
                        }
                    }
                } header: {
                    Text(video.name)
                        .font(.caption)
                } footer: {
                    Text("同一部片有多个源可用，选择一条线路播放")
                        .font(.caption2)
                }
            }
            .navigationTitle("选择线路")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - 源管理（添加/编辑/删除/刷新入口）

struct SourceManageView: View {
    let onChanged: () -> Void
    var onPlay: ((VideoFile, [VideoFile]) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var list: [SourceItem] = []
    @State private var editing: SourceItem?
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            List {
                ForEach(list) { source in
                    NavigationLink {
                        SourceDetailView(source: source, onPlay: onPlay)
                    } label: {
                        SourceManageRow(source: source)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            SourceService.shared.deleteSource(id: source.id)
                            reload()
                            onChanged()
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        Button {
                            editing = source
                        } label: {
                            Label("编辑", systemImage: "pencil")
                        }
                        Button {
                            Task {
                                let result = await SourceService.shared.refresh(source: source, force: true)
                                if !result.success {
                                    errorText = result.error
                                }
                                await MainActor.run {
                                    reload()
                                    onChanged()
                                }
                            }
                        } label: {
                            Label("刷新", systemImage: "arrow.clockwise")
                        }
                        .tint(.blue)
                    }
                    .swipeActions(edge: .leading) {
                        Button {
                            SourceService.shared.setEnabled(!source.enabled, sourceId: source.id)
                            reload()
                            onChanged()
                        } label: {
                            Label(source.enabled ? "禁用" : "启用",
                                  systemImage: source.enabled ? "pause.circle" : "play.circle")
                        }
                        .tint(source.enabled ? .orange : .green)
                    }
                }
            }
            .navigationTitle("管理源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(item: $editing) { source in
                EditSourceSheet(source: source) { updated in
                    SourceService.shared.updateSource(updated)
                    let result = await SourceService.shared.refresh(source: updated, force: true)
                    await MainActor.run {
                        reload()
                        onChanged()
                    }
                    return result
                }
            }
            .alert("操作失败", isPresented: Binding(
                get: { errorText != nil },
                set: { if !$0 { errorText = nil } }
            )) {
                Button("好", role: .cancel) { errorText = nil }
            } message: {
                Text(errorText ?? "")
            }
            .onAppear(perform: reload)
            .onReceive(NotificationCenter.default.publisher(for: .zfloSourceDidUpdate)) { _ in
                // 通知可能来自后台刷新线程：@State 必须在主线程更新
                DispatchQueue.main.async { reload() }
            }
        }
    }

    private func reload() {
        list = Database.shared.allSources()
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct SourceManageRow: View {
    let source: SourceItem

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: source.isSubscription ? "square.stack.3d.up.fill"
                  : (source.type == "live" ? "dot.radiowaves.left.and.right" : "film.stack"))
                .foregroundColor(statusColor)
                .font(.title3)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(source.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(source.isSubscription ? "订阅" : (source.type == "live" ? "直播" : "点播"))
                    Text(source.isSubscription ? "\(source.itemCount) 个子源" : "\(source.itemCount) 条")
                    if source.lastUpdated > 0 {
                        Text(Formatters.date(source.lastUpdated))
                    }
                }
                .font(.caption2)
                .foregroundColor(.textSecondary)
                if let err = source.lastError, source.status == "error" {
                    Text(err)
                        .font(.caption2)
                        .foregroundColor(.danger)
                        .lineLimit(2)
                }
            }
            Spacer()
            if !source.enabled {
                Text("已禁用")
                    .font(.caption2)
                    .foregroundColor(.textTertiary)
            }
        }
        .opacity(source.enabled ? 1 : 0.55)
    }

    private var statusColor: Color {
        switch source.status {
        case "active": return .success
        case "error": return .danger
        case "refreshing": return .warning
        case "disabled": return .textTertiary
        default: return .accent
        }
    }
}

// MARK: - 添加源

struct AddSourceSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onSave: (SourceItem) async -> SourceRefreshResult

    @State private var name = ""
    @State private var url = ""
    @State private var type = "vod"
    @State private var protocolChoice = "auto"
    @State private var group = ""
    @State private var referer = ""
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("源名称（可留空）", text: $name)
                    TextField("订阅地址 URL", text: $url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("类型", selection: $type) {
                        Text("点播").tag("vod")
                        Text("直播").tag("live")
                        Text("数据订阅").tag("subscription")
                    }
                    Picker("解析协议", selection: $protocolChoice) {
                        Text("自动识别").tag("auto")
                        Text("JSON 采集").tag("json")
                        Text("M3U 列表").tag("m3u")
                        Text("TXT 列表").tag("txt")
                    }
                    .disabled(type == "subscription")
                }

                Section("可选") {
                    TextField("分组（可留空）", text: $group)
                    TextField("Referer（防盗链，可留空）", text: $referer)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    Text("""
                    支持：
                    • 采集接口 https://host/api.php/provide/vod
                    • M3U 直播源 https://host/list.m3u
                    • TXT 频道列表
                    • TVBox 订阅（sites / lives）
                    """)
                        .font(.caption)
                        .foregroundColor(.textSecondary)
                }

                if let error {
                    Section {
                        Text(error).font(.caption).foregroundColor(.danger)
                    }
                }
            }
            .navigationTitle("添加片源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        save()
                    } label: {
                        if saving { ProgressView() } else { Text("添加") }
                    }
                    .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty || saving)
                }
            }
        }
    }

    private func save() {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return }
        if let existing = Database.shared.source(url: trimmedURL) {
            // 已有正常源才阻止重复；上次刷新失败/空条目的源允许重试（回调里会复用旧 id）
            if existing.status != "error" && existing.itemCount > 0 {
                error = "该地址已存在：\(existing.name)"
                return
            }
        }
        let protocolType = protocolChoice == "auto"
            ? SourceParser.detectProtocol(url: trimmedURL, explicit: nil)
            : protocolChoice
        let now = Date().timeIntervalSince1970
        let source = SourceItem(
            id: UUID().uuidString,
            name: name.trimmingCharacters(in: .whitespaces).isEmpty ? trimmedURL : name,
            type: type,
            url: trimmedURL,
            group: group,
            protocolType: type == "subscription" ? "json" : protocolType,
            enabled: true,
            headers: referer.isEmpty ? [:] : ["Referer": referer],
            origin: "manual",
            createdAt: now,
            updatedAt: now
        )
        saving = true
        error = nil
        Task {
            let result = await onSave(source)
            await MainActor.run {
                saving = false
                if result.success {
                    dismiss()
                } else {
                    error = result.error ?? "刷新失败，请检查地址或网络"
                }
            }
        }
    }
}

// MARK: - 编辑源

struct EditSourceSheet: View {
    @Environment(\.dismiss) private var dismiss
    let source: SourceItem
    let onSave: (SourceItem) async -> SourceRefreshResult

    @State private var name: String
    @State private var url: String
    @State private var type: String
    @State private var protocolChoice: String
    @State private var group: String
    @State private var referer: String
    @State private var saving = false
    @State private var error: String?

    init(source: SourceItem, onSave: @escaping (SourceItem) async -> SourceRefreshResult) {
        self.source = source
        self.onSave = onSave
        _name = State(initialValue: source.name)
        _url = State(initialValue: source.url)
        _type = State(initialValue: source.type)
        _protocolChoice = State(initialValue: source.protocolType ?? "auto")
        _group = State(initialValue: source.group)
        _referer = State(initialValue: source.headers["Referer"] ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("源名称", text: $name)
                    TextField("订阅地址 URL", text: $url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("类型", selection: $type) {
                        Text("点播").tag("vod")
                        Text("直播").tag("live")
                        Text("数据订阅").tag("subscription")
                    }
                    Picker("解析协议", selection: $protocolChoice) {
                        Text("自动识别").tag("auto")
                        Text("JSON 采集").tag("json")
                        Text("M3U 列表").tag("m3u")
                        Text("TXT 列表").tag("txt")
                    }
                    .disabled(type == "subscription")
                }
                Section("可选") {
                    TextField("分组", text: $group)
                    TextField("Referer", text: $referer)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if let error {
                    Section { Text(error).font(.caption).foregroundColor(.danger) }
                }
            }
            .navigationTitle("编辑片源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        save()
                    } label: {
                        if saving { ProgressView() } else { Text("保存") }
                    }
                    .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty || saving)
                }
            }
        }
    }

    private func save() {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = Database.shared.source(url: trimmedURL), existing.id != source.id {
            error = "该地址已被其他源使用：\(existing.name)"
            return
        }
        var updated = source
        updated.name = name.trimmingCharacters(in: .whitespaces).isEmpty ? url : name
        updated.url = trimmedURL
        updated.type = type
        updated.protocolType = type == "subscription" ? "json"
            : (protocolChoice == "auto" ? SourceParser.detectProtocol(url: updated.url, explicit: nil) : protocolChoice)
        updated.group = group
        var headers = source.headers
        if referer.trimmingCharacters(in: .whitespaces).isEmpty {
            headers.removeValue(forKey: "Referer")
        } else {
            headers["Referer"] = referer
        }
        updated.headers = headers
        saving = true
        error = nil
        Task {
            let result = await onSave(updated)
            await MainActor.run {
                saving = false
                if result.success { dismiss() } else { error = result.error ?? "刷新失败" }
            }
        }
    }
}

// MARK: - 源详情（保留：单源条目列表 + 手动加载更多）

struct SourceDetailView: View {
    let source: SourceItem
    var onPlay: ((VideoFile, [VideoFile]) -> Void)? = nil
    @State private var currentSource: SourceItem
    @EnvironmentObject var appState: AppState

    @State private var videos: [VideoFile] = []
    @State private var children: [SourceItem] = []
    @State private var loading = false
    @State private var loadingMore = false
    @State private var hasMore = false
    @State private var error: String?

    init(source: SourceItem, onPlay: ((VideoFile, [VideoFile]) -> Void)? = nil) {
        self.source = source
        self.onPlay = onPlay
        _currentSource = State(initialValue: source)
    }

    var body: some View {
        Group {
            if currentSource.isSubscription {
                subscriptionBody
            } else {
                videoBody
            }
        }
        .navigationTitle(currentSource.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await refresh() }
                } label: {
                    if loading { ProgressView() } else { Image(systemName: "arrow.clockwise") }
                }
                .disabled(loading)
            }
        }
        .task { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .zfloSourceDidUpdate)) { _ in
            Task { await reload() }
        }
    }

    @ViewBuilder
    private var subscriptionBody: some View {
        if children.isEmpty {
            EmptyStateView(icon: "square.stack.3d.up",
                           title: "订阅里还没有源",
                           subtitle: "点右上角刷新，从订阅地址导入源清单")
        } else {
            List {
                Section("派生源（\(children.count)）") {
                    ForEach(children) { child in
                        NavigationLink {
                            SourceDetailView(source: child, onPlay: onPlay)
                        } label: {
                            SourceManageRow(source: child)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
    }

    @ViewBuilder
    private var videoBody: some View {
        if loading && videos.isEmpty {
            ProgressView("正在加载…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error, videos.isEmpty {
            EmptyStateView(icon: "exclamationmark.triangle",
                           title: "加载失败",
                           subtitle: error,
                           actionTitle: "重试") {
                Task { await refresh() }
            }
        } else if videos.isEmpty {
            EmptyStateView(icon: "film",
                           title: "还没有条目",
                           subtitle: "点右上角刷新，或检查源地址/网络")
        } else {
            List {
                Section {
                    ForEach(videos, id: \.id) { video in
                        Button {
                            play(video)
                        } label: {
                            SourceEntryRow(video: video)
                        }
                        .swipeActions(edge: .trailing) {
                            if !video.isDash {
                            Button {
                                let url = video.networkUrl ?? video.path
                                if video.isHls {
                                    DownloadService.shared.addHLS(url: url,
                                                                  name: video.name + ".ts",
                                                                  referer: video.referer,
                                                                  headers: video.userAgent.map { ["User-Agent": $0] })
                                } else {
                                    DownloadService.shared.addDirect(
                                        url: url,
                                        name: video.name + video.extension,
                                        referer: video.referer,
                                        headers: video.userAgent.map { ["User-Agent": $0] }
                                    )
                                }
                            } label: {
                                Label("下载", systemImage: "arrow.down.circle")
                            }
                            }
                        }
                    }
                } header: {
                    Text("\(videos.count) 条")
                }

                if hasMore {
                    Section {
                        Button {
                            Task { await loadMore() }
                        } label: {
                            HStack {
                                Spacer()
                                if loadingMore { ProgressView() }
                                Text(loadingMore ? "加载中…" : "加载更多")
                                Spacer()
                            }
                        }
                        .disabled(loadingMore)
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
    }

    private func play(_ video: VideoFile) {
        let queue = videos
        let items = queue.isEmpty ? [video] : queue
        if let onPlay {
            onPlay(video, items)
        } else {
            appState.play(video: video, queue: items)
        }
    }

    private func reload() async {
        await MainActor.run { loading = true; error = nil }
        let sourceId = source.id
        // 所有数据库读取与排序在后台线程完成，避免 .task / onReceive 频繁触发主线程全表查询
        let result = await Task.detached(priority: .userInitiated) {
            () -> (SourceItem?, [SourceItem], [VideoFile], Bool, String?) in
            let fresh = Database.shared.source(id: sourceId)
            guard let current = fresh else { return (nil, [], [], false, nil) }
            if current.isSubscription {
                let list = Database.shared.sources(originSourceId: current.id)
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return (current, list, [], false, nil)
            }
            let list = Database.shared.sourceVideos(sourceId: current.id).sorted { lhs, rhs in
                let b1 = lhs.sourceBatch ?? 0, b2 = rhs.sourceBatch ?? 0
                if b1 != b2 { return b1 < b2 }
                return (lhs.sourceOrder ?? 0) < (rhs.sourceOrder ?? 0)
            }
            let more = SourceService.shared.hasMore(sourceId: current.id, knownSource: current)
            return (current, [], list, more, current.lastError)
        }.value
        await MainActor.run {
            if let fresh = result.0 { currentSource = fresh }
            children = result.1
            videos = result.2
            hasMore = result.3
            loading = false
            if result.2.isEmpty, let lastError = result.4 { error = lastError }
        }
    }

    private func refresh() async {
        await MainActor.run { loading = true }
        let result = await SourceService.shared.refresh(source: currentSource, force: true)
        await MainActor.run {
            loading = false
            if !result.success { error = result.error }
        }
        await reload()
    }

    private func loadMore() async {
        await MainActor.run { loadingMore = true }
        _ = await SourceService.shared.loadMore(sourceId: currentSource.id)
        await reload()
        await MainActor.run { loadingMore = false }
    }
}

struct SourceEntryRow: View {
    let video: VideoFile

    var body: some View {
        HStack(spacing: 10) {
            VideoThumbnail(video: video, iconSize: 16, placeholderIcon: "play.rectangle")
                .frame(width: 64, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(video.name)
                    .font(.subheadline)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    if let remark = video.remarks, !remark.isEmpty {
                        Text(remark).font(.caption2).foregroundColor(.textSecondary)
                    }
                    if let label = video.resolutionLabel {
                        Text(label)
                            .font(.caption2)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.surfaceElevated, in: Capsule())
                            .foregroundColor(.textSecondary)
                    }
                }
            }
            Spacer()
        }
    }
}

// MARK: - 源管理偏好

struct SourcePreferencesView: View {
    @Environment(\.dismiss) private var dismiss

    @AppStorage("zflo.sourceConcurrency") private var concurrency = 4
    @AppStorage("zflo.sourceCacheEnabled") private var cacheEnabled = true
    @AppStorage("zflo.sourceCacheTtl") private var cacheTtl = 30

    @AppStorage("zflo.sourceProxyEnabled") private var proxyEnabled = false
    @AppStorage("zflo.sourceProxyType") private var proxyType = "http"
    @AppStorage("zflo.sourceProxyHost") private var proxyHost = ""
    @AppStorage("zflo.sourceProxyPort") private var proxyPort = 7890
    @AppStorage("zflo.sourceProxyUser") private var proxyUser = ""
    @AppStorage("zflo.sourceProxyPass") private var proxyPass = ""

    @State private var testing = false
    @State private var testResult: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("并发请求数", selection: $concurrency) {
                        ForEach([2, 3, 4, 5, 6, 8], id: \.self) { Text("\($0)").tag($0) }
                    }
                    Text("批量刷新 / 订阅派生源同时拉取的数量。过高可能触发源站限流。")
                        .font(.caption)
                        .foregroundColor(.textSecondary)
                } header: {
                    Text("解析与请求")
                }

                Section {
                    Toggle("启用源缓存", isOn: $cacheEnabled)
                    Picker("缓存有效期", selection: $cacheTtl) {
                        Text("5 分钟").tag(5)
                        Text("15 分钟").tag(15)
                        Text("30 分钟").tag(30)
                        Text("1 小时").tag(60)
                        Text("6 小时").tag(360)
                        Text("24 小时").tag(1440)
                    }
                    .disabled(!cacheEnabled)
                    Button("清空源缓存", role: .destructive) {
                        SourceService.shared.clearCache()
                    }
                } header: {
                    Text("缓存")
                }

                Section {
                    Toggle("启用源专用代理", isOn: $proxyEnabled)
                    if proxyEnabled {
                        Picker("代理类型", selection: $proxyType) {
                            Text("HTTP / HTTPS").tag("http")
                            Text("SOCKS5").tag("socks5")
                        }
                        TextField("代理地址（如 192.168.1.2）", text: $proxyHost)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("端口", value: $proxyPort, format: .number)
                            .keyboardType(.numberPad)
                        TextField("用户名（可选）", text: $proxyUser)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("密码（可选）", text: $proxyPass)
                        Button {
                            testProxy()
                        } label: {
                            HStack {
                                if testing { ProgressView() }
                                Text(testing ? "测试中…" : "测试连接")
                            }
                        }
                        .disabled(testing || proxyHost.trimmingCharacters(in: .whitespaces).isEmpty)
                        if let testResult {
                            Text(testResult)
                                .font(.caption)
                                .foregroundColor(testResult.hasPrefix("连接成功") ? .success : .danger)
                        }
                    }
                    Text("源抓取、封面和网页解析会走该代理；播放仍使用系统网络。iOS 独立运行时，采集站/GitHub raw 常需要代理才能访问。")
                        .font(.caption)
                        .foregroundColor(.textSecondary)
                } header: {
                    Text("网络代理")
                }

                Section {
                    Text("并发数与缓存立即生效；代理设置在下一次请求时重建连接。")
                        .font(.caption)
                        .foregroundColor(.textSecondary)
                }
            }
            .navigationTitle("源管理偏好")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func testProxy() {
        testing = true
        testResult = nil
        Task {
            let result = await HTTPClient.shared.testProxy()
            await MainActor.run {
                testing = false
                if result.ok {
                    testResult = "连接成功 · \(result.latencyMs)ms" + (result.ip.map { " · 出口 IP \($0)" } ?? "")
                } else {
                    testResult = "连接失败：\(result.error ?? "未知错误")"
                }
            }
        }
    }
}
