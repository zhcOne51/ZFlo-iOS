import SwiftUI
import UIKit
import Combine

/// 片源管理：订阅源 / 点播源 / 直播源列表 + 添加/编辑/刷新/偏好/详情
struct SourcesView: View {
    @EnvironmentObject var appState: AppState
    @State private var sources: [SourceItem] = []
    @State private var refreshingIds: Set<String> = []
    @State private var refreshingAll = false
    @State private var progress: (done: Int, total: Int)?
    @State private var showingAdd = false
    @State private var showingPreferences = false
    @State private var editing: SourceItem?
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            List {
                if !subscriptions.isEmpty {
                    Section("订阅") {
                        ForEach(subscriptions) { source in
                            row(source)
                        }
                    }
                }
                if !regularSources.isEmpty {
                    Section("片源") {
                        ForEach(regularSources) { source in
                            row(source)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .overlay {
                if sources.isEmpty {
                    EmptyStateView(icon: "antenna.radiowaves.left.and.right",
                                   title: "添加片源",
                                   subtitle: "支持采集接口（苹果CMS）、M3U/TXT 直播源、TVBox 订阅",
                                   actionTitle: "添加源") { showingAdd = true }
                }
            }
            .navigationTitle("片源")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        if refreshingAll {
                            ProgressView()
                        }
                        Button { showingPreferences = true } label: {
                            Image(systemName: "gearshape")
                        }
                        Button { Task { await refreshAll() } } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(refreshingAll)
                        Button { showingAdd = true } label: {
                            Image(systemName: "plus")
                        }
                    }
                }
            }
            .sheet(isPresented: $showingAdd) {
                AddSourceSheet { source in
                    Database.shared.upsertSource(source)
                    let result = await SourceService.shared.refresh(source: source)
                    await MainActor.run { reload() }
                    return result
                }
            }
            .sheet(isPresented: $showingPreferences) {
                SourcePreferencesView()
            }
            .sheet(item: $editing) { source in
                EditSourceSheet(source: source) { updated in
                    SourceService.shared.updateSource(updated)
                    let result = await SourceService.shared.refresh(source: updated, force: true)
                    await MainActor.run { reload() }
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
                DispatchQueue.main.async { reload() }
            }
        }
    }

    private var subscriptions: [SourceItem] {
        sources.filter(\.isSubscription)
    }

    private var regularSources: [SourceItem] {
        sources.filter { !$0.isSubscription }
    }

    @ViewBuilder
    private func row(_ source: SourceItem) -> some View {
        NavigationLink {
            SourceDetailView(source: source)
        } label: {
            SourceRow(source: source, refreshing: refreshingIds.contains(source.id))
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                SourceService.shared.deleteSource(id: source.id)
                reload()
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                editing = source
            } label: {
                Label("编辑", systemImage: "pencil")
            }
            Button {
                Task { await refreshOne(source, force: true) }
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .tint(.blue)
        }
        .swipeActions(edge: .leading) {
            Button {
                SourceService.shared.setEnabled(!source.enabled, sourceId: source.id)
                reload()
            } label: {
                Label(source.enabled ? "禁用" : "启用", systemImage: source.enabled ? "pause.circle" : "play.circle")
            }
            .tint(source.enabled ? .orange : .green)
        }
    }

    private func reload() {
        sources = Database.shared.allSources().sorted { lhs, rhs in
            if lhs.isSubscription != rhs.isSubscription { return lhs.isSubscription }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private func refreshOne(_ source: SourceItem, force: Bool) async {
        refreshingIds.insert(source.id)
        let result = await SourceService.shared.refresh(source: source, force: force)
        await MainActor.run {
            refreshingIds.remove(source.id)
            reload()
            if !result.success { errorText = result.error ?? "刷新失败" }
        }
    }

    private func refreshAll() async {
        refreshingAll = true
        progress = (0, max(1, sources.filter(\.enabled).count))
        await SourceService.shared.refreshAll(force: true) { done, total in
            DispatchQueue.main.async { progress = (done, total) }
        }
        await MainActor.run {
            refreshingAll = false
            progress = nil
            reload()
        }
    }
}

// MARK: - 行

struct SourceRow: View {
    let source: SourceItem
    var refreshing: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.surfaceElevated)
                    .frame(width: 38, height: 38)
                Image(systemName: statusIcon)
                    .foregroundColor(statusColor)
                    .font(.system(size: 18, weight: .semibold))
                if refreshing {
                    ProgressView()
                        .scaleEffect(0.7)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(source.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(typeLabel)
                        .font(.caption2)
                        .foregroundColor(.textSecondary)
                    Text(source.isSubscription ? "\(source.itemCount) 个子源" : "\(source.itemCount) 条")
                        .font(.caption2)
                        .foregroundColor(.textSecondary)
                    if source.lastUpdated > 0 {
                        Text(Formatters.date(source.lastUpdated))
                            .font(.caption2)
                            .foregroundColor(.textTertiary)
                    }
                }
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
            } else if source.status == "active" {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.success)
                    .font(.caption)
            }
        }
        .padding(.vertical, 2)
        .opacity(source.enabled ? 1 : 0.55)
    }

    private var statusIcon: String {
        if source.isSubscription { return "square.stack.3d.up.fill" }
        switch source.type {
        case "live": return "dot.radiowaves.left.and.right"
        default: return "film.stack"
        }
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

    private var typeLabel: String {
        if source.isSubscription { return "订阅" }
        switch source.type {
        case "live": return "直播"
        default: return "点播"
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
            error = "该地址已存在：\(existing.name)"
            return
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

// MARK: - 源详情

struct SourceDetailView: View {
    let source: SourceItem
    @State private var currentSource: SourceItem

    @State private var videos: [VideoFile] = []
    @State private var children: [SourceItem] = []
    @State private var loading = false
    @State private var loadingMore = false
    @State private var hasMore = false
    @State private var error: String?
    @State private var player: PlayerPresentation?

    init(source: SourceItem) {
        self.source = source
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
        .fullScreenCover(item: $player) { presentation in
            PlayerView(presentation: presentation, closeOnDisappear: true)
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
                            SourceDetailView(source: child)
                        } label: {
                            SourceRow(source: child)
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
        let presentation = PlayerPresentation(video: video, queue: queue.isEmpty ? [video] : queue)
        player = presentation
    }

    private func reload() async {
        await MainActor.run { loading = true; error = nil }
        if let fresh = Database.shared.source(id: source.id) {
            await MainActor.run { currentSource = fresh }
        }

        if currentSource.isSubscription {
            let list = Database.shared.sources(originSourceId: currentSource.id)
            await MainActor.run {
                children = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                loading = false
            }
            return
        }

        let list = Database.shared.sourceVideos(sourceId: currentSource.id).sorted { lhs, rhs in
            let b1 = lhs.sourceBatch ?? 0, b2 = rhs.sourceBatch ?? 0
            if b1 != b2 { return b1 < b2 }
            let o1 = lhs.sourceOrder ?? 0, o2 = rhs.sourceOrder ?? 0
            if o1 != o2 { return o1 < o2 }
            return NaturalCompare.compare(lhs.name, rhs.name) < 0
        }
        await MainActor.run {
            videos = list
            hasMore = SourceService.shared.hasMore(sourceId: currentSource.id)
            loading = false
            if list.isEmpty, let lastError = Database.shared.source(id: currentSource.id)?.lastError {
                error = lastError
            }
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
    @State private var image: UIImage?

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.surfaceElevated)
                    .frame(width: 64, height: 40)
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 64, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                } else {
                    Image(systemName: video.isHls ? "hls" : "play.rectangle")
                        .foregroundColor(.textSecondary)
                }
            }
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
        .task(id: video.id) {
            guard let raw = video.thumbnail, !raw.isEmpty else { return }
            if let cached = RemoteImageService.shared.cachedImage(for: raw) {
                image = cached
            } else {
                image = await RemoteImageService.shared.image(for: raw, referer: video.referer)
            }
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
