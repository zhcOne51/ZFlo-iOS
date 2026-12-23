import SwiftUI
import UIKit

extension Notification.Name {
    static let zfloFocusSearchInput = Notification.Name("zfloFocusSearchInput")
}

/// 搜索页：常驻挂载在 RootView 主内容区（底栏上方），不是 sheet，也不套内层 NavigationStack。
/// 顶栏为单层自绘：左侧白色玻璃 < 退出圆钮 + 紧邻右侧「搜索」标题；下方紧贴搜索输入框。
/// 从搜索结果点视频播放时本页保持挂载；退出播放器后回到原来的搜索词、结果与滚动位置。
struct SearchView: View {
    @EnvironmentObject var appState: AppState
    /// 返回动作：由 RootView 注入切回上一个 Tab；未注入时切回 appState.previousTab
    var onBack: (() -> Void)? = nil

    @State private var query = ""
    @State private var submitted = false
    @State private var localResults: [VideoFile] = []
    @State private var onlineResults: [VideoFile] = []
    @State private var results: [VideoFile] = []
    @State private var onlineLoading = false
    @State private var history: [String] = []
    @State private var suggestions: [SuggestItem] = []
    @State private var viewMode: SearchMode = .all
    @State private var dedupeSeq = 0
    @State private var suggestTask: Task<Void, Never>?
    @State private var searchTask: Task<Void, Never>?
    /// 搜索批次号：新搜索发起后，旧批次迟到的结果直接丢弃
    @State private var searchSeq = 0
    /// 程序设置 query（点历史/建议/清除）时跳过一次 onChange，避免把刚发起的搜索取消
    @State private var suppressQueryChange = false
    @State private var pickerVideo: VideoFile?
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var currentScrollY: CGFloat = 0
    @State private var savedScrollY: CGFloat?
    @FocusState private var searchFocused: Bool

    enum SearchMode: String, CaseIterable {
        case all = "全部"
        case local = "仅本地"
        case source = "仅片源"
    }

    struct SuggestItem: Identifiable, Sendable {
        let text: String
        let type: SuggestType
        var id: String { "\(type.rawValue):\(text)" }
    }

    enum SuggestType: String, Sendable {
        case filename = "视频"
        case folder = "文件夹"
        case tag = "标签"
        case recent = "最近"
    }

    var body: some View {
        VStack(spacing: 0) {
            searchTopBar
            searchContent
        }
        .background(Color.background)
        .contentShape(Rectangle())
        .onTapGesture {
            searchFocused = false
        }
        .onAppear {
            history = Database.shared.searchHistory()
        }
        .onDisappear {
            handleDisappear()
        }
        .onChange(of: appState.currentTab) { _, tab in
            handleTabChange(tab)
        }
        .onChange(of: appState.isPlayerPresented) { _, presented in
            handlePlayerPresented(presented)
        }
        .onChange(of: viewMode) { _, _ in
            recomputeResults()
            scrollPosition.scrollTo(edge: .top)
            currentScrollY = 0
        }
        .onChange(of: query) { _, _ in
            onQueryChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .zfloFocusSearchInput)) { _ in
            searchFocused = true
        }
        .sheet(item: $pickerVideo) { video in
            SourcePickerSheet(video: video) { picked in
                pickerVideo = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    play(picked)
                }
            }
        }
    }

    private var searchTopBar: some View {
        HStack(spacing: 10) {
            Button {
                closeSearch()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("退出搜索")

            searchInputField

            Button {
                runSearch()
            } label: {
                Text("搜索")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(searchButtonColor)
                    .frame(minWidth: 48)
                    .frame(height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .frame(height: 44)
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 12)
    }

    private var searchButtonColor: Color {
        query.trimmingCharacters(in: .whitespaces).isEmpty ? .textTertiary : .accent
    }

    @ViewBuilder
    private var searchContent: some View {
        Group {
            if submitted {
                resultsPane
            } else {
                panelPane
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handleDisappear() {
        if appState.currentTab != .search {
            suggestTask?.cancel()
            searchTask?.cancel()
            searchSeq += 1
        }
    }

    private func handleTabChange(_ tab: AppTab) {
        if tab != .search {
            savedScrollY = currentScrollY
            suggestTask?.cancel()
            searchTask?.cancel()
            searchSeq += 1
            onlineLoading = false
            dismissKeyboard()
        } else {
            history = Database.shared.searchHistory()
            if let y = savedScrollY {
                savedScrollY = nil
                DispatchQueue.main.async {
                    scrollPosition.scrollTo(y: y)
                }
            }
        }
    }

    private func handlePlayerPresented(_ presented: Bool) {
        if presented {
            if savedScrollY == nil { savedScrollY = currentScrollY }
            dismissKeyboard()
        } else if let y = savedScrollY {
            savedScrollY = nil
            DispatchQueue.main.async {
                scrollPosition.scrollTo(y: y)
            }
        }
    }

    // MARK: - 搜索输入框（与返回按钮同一行上下对齐）

    private var searchInputField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.textSecondary)
            TextField("搜索本地视频与所有片源…", text: $query)
                .font(.system(size: 15))
                .foregroundColor(.textPrimary)
                .focused($searchFocused)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .onSubmit { runSearch() }

            if !query.isEmpty {
                Button {
                    clearQuery()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundColor(.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索词")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: .capsule)
    }

    // MARK: - 面板层（历史 / 建议）

    @ViewBuilder
    private var panelPane: some View {
        if query.trimmingCharacters(in: .whitespaces).isEmpty {
            if history.isEmpty {
                EmptyStateView(icon: "magnifyingglass",
                               title: "输入关键词搜索视频",
                               subtitle: "本地库 + 所有片源一起搜；支持拼音首字母")
            } else {
                historyList
            }
        } else {
            suggestionList
        }
    }

    private var historyList: some View {
        List {
            Section {
                ForEach(history, id: \.self) { item in
                    Button {
                        submitQuery(item)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "clock")
                                .font(.system(size: 14))
                                .foregroundColor(.textTertiary)
                            Text(item)
                                .font(.system(size: 15))
                                .foregroundColor(.textPrimary)
                                .lineLimit(1)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            Database.shared.deleteSearchHistory(item)
                            history = Database.shared.searchHistory()
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            } header: {
                HStack {
                    Text("搜索历史")
                    Spacer()
                    Button("清除") {
                        Database.shared.clearSearchHistory()
                        history = []
                    }
                    .font(.caption)
                    .foregroundColor(.textTertiary)
                    .buttonStyle(.plain)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color.background)
    }

    @ViewBuilder
    private var suggestionList: some View {
        if suggestions.isEmpty {
            EmptyStateView(icon: "text.magnifyingglass",
                           title: "无匹配提示",
                           subtitle: "点「搜索」直接查找")
        } else {
            List {
                ForEach(suggestions) { s in
                    Button {
                        submitQuery(s.text)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: iconName(for: s.type))
                                .font(.system(size: 14))
                                .foregroundColor(iconColor(for: s.type))
                            highlightedText(s.text, query: query)
                                .font(.system(size: 15))
                                .foregroundColor(.textPrimary)
                                .lineLimit(1)
                            Spacer()
                            Text(s.type.rawValue)
                                .font(.system(size: 12))
                                .foregroundColor(.textTertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color.background)
        }
    }

    // MARK: - 结果层（分段 + 计数 + 混排网格 + 片源搜索中）

    private var resultsPane: some View {
        VStack(spacing: 0) {
            Picker("", selection: $viewMode) {
                ForEach(SearchMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            HStack(spacing: 8) {
                Text("共 \(results.count) 条")
                    .font(.system(size: 12))
                    .foregroundColor(.textTertiary)
                if onlineLoading && viewMode != .local {
                    HStack(spacing: 6) {
                        ProgressView().scaleEffect(0.6)
                        Text("片源搜索中…")
                            .font(.system(size: 12))
                            .foregroundColor(.accent)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 6)

            if results.isEmpty {
                if onlineLoading && viewMode != .local {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("搜索中…")
                            .font(.system(size: 13))
                            .foregroundColor(.textTertiary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    EmptyStateView(icon: "doc.text.magnifyingglass",
                                   title: "未找到匹配视频",
                                   subtitle: "换个关键词试试")
                }
            } else {
                GeometryReader { geo in
                    ScrollView {
                        VideoGridContent(
                            videos: results,
                            width: geo.size.width,
                            onPlay: handlePlay,
                            highlight: query
                        )
                    }
                    .scrollDismissesKeyboard(.immediately)
                    .scrollPosition($scrollPosition)
                    .onScrollGeometryChange(for: CGFloat.self) { geometry in
                        geometry.contentOffset.y + geometry.contentInsets.top
                    } action: { _, newValue in
                        currentScrollY = max(0, newValue)
                    }
                }
            }
        }
    }

    private func recomputeResults() {
        let mode = viewMode
        let local = localResults
        let online = onlineResults
        // 本地模式无跨源正则：直接算；其余把 SourceDedupe.dedupe 放后台线程，避免每个源返回都在主线程跑全量正则去重卡 UI
        if mode == .local {
            results = local.filter { !$0.isSource }
            return
        }
        dedupeSeq += 1
        let mySeq = dedupeSeq
        DispatchQueue.global(qos: .userInitiated).async {
            let out: [VideoFile]
            switch mode {
            case .all:
                let localSources = local.filter(\.isSource)
                out = local.filter { !$0.isSource } + SourceDedupe.dedupe(localSources + online)
            case .source:
                out = SourceDedupe.dedupe(local.filter(\.isSource) + online)
            default:
                out = local.filter { !$0.isSource }
            }
            DispatchQueue.main.async {
                if mySeq == dedupeSeq { results = out }
            }
        }
    }

    // MARK: - 行为

    private func onQueryChange() {
        if suppressQueryChange {
            suppressQueryChange = false
            return
        }
        if submitted {
            submitted = false
            searchTask?.cancel()
            searchSeq += 1
            onlineLoading = false
            localResults = []
            onlineResults = []
            results = []
        }
        suggestTask?.cancel()
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else {
            suggestions = []
            return
        }
        suggestTask = Task {
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled else { return }
            let items = await Task.detached(priority: .userInitiated) {
                SearchView.makeSuggestions(q)
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run { suggestions = items }
        }
    }

    private nonisolated static func makeSuggestions(_ q: String) -> [SuggestItem] {
        var items: [SuggestItem] = []
        var seen = Set<String>()
        let videos = Database.shared.allVideos()
        let tags = Database.shared.allTags()
        let local = VideoLibraryService.shared.search(query: q, videos: videos, tags: tags)
        for v in local.prefix(8) where seen.insert(v.name).inserted {
            items.append(SuggestItem(text: v.name, type: .filename))
        }
        var folders = Set<String>()
        for v in videos where !v.isSource {
            let folder = (v.folderPath as NSString).lastPathComponent
            guard !folder.isEmpty, !folders.contains(folder) else { continue }
            if Pinyin.fuzzyMatch(text: folder, query: q) {
                folders.insert(folder)
                items.append(SuggestItem(text: folder, type: .folder))
            }
        }
        for tag in tags where Pinyin.fuzzyMatch(text: tag.name, query: q) {
            items.append(SuggestItem(text: tag.name, type: .tag))
        }
        return Array(items.prefix(12))
    }

    private func submitQuery(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if query != text {
            suppressQueryChange = true
            query = text
        }
        runSearch()
    }

    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        suggestTask?.cancel()
        searchTask?.cancel()
        suggestions = []
        submitted = true
        localResults = []
        onlineResults = []
        results = []
        Database.shared.addSearchHistory(q)
        history = Database.shared.searchHistory()
        dismissKeyboard()
        scrollPosition.scrollTo(edge: .top)
        currentScrollY = 0

        searchSeq += 1
        let seq = searchSeq
        let sources = Database.shared.allSources().filter { $0.enabled && !$0.isSubscription }
        onlineLoading = !sources.isEmpty

        searchTask = Task {
            // 1) 本地库在后台线程查询与拼音匹配，避免主线程被全表拼音扫描卡住
            let found = await Task.detached(priority: .userInitiated) {
                let videos = Database.shared.allVideos()
                let tags = Database.shared.allTags()
                return VideoLibraryService.shared.search(query: q, videos: videos, tags: tags)
            }.value
            await MainActor.run {
                guard seq == searchSeq else { return }
                localResults = found
                recomputeResults()
            }

            // 2) 所有启用源在线搜索：并发发起，每个源回来就追加（流式）
            if sources.isEmpty {
                await MainActor.run {
                    guard seq == searchSeq else { return }
                    onlineLoading = false
                }
                return
            }
            // 有界并发（最多 4 个源同时在线搜索），防止几百个源同时发 HTTP + 解析把网络与线程打满导致卡死
            let maxConcurrentSources = 4
            await withTaskGroup(of: [VideoFile].self) { group in
                var iterator = sources.makeIterator()
                for _ in 0..<min(maxConcurrentSources, sources.count) {
                    if let s = iterator.next() {
                        group.addTask { await SourceService.shared.search(source: s, query: q) }
                    }
                }
                while let entries = await group.next() {
                    if Task.isCancelled {
                        group.cancelAll()
                        break
                    }
                    if let next = iterator.next() {
                        group.addTask { await SourceService.shared.search(source: next, query: q) }
                    }
                    await MainActor.run {
                        guard seq == searchSeq else { return }
                        var seen = Set(localResults.map(\.id))
                        for item in onlineResults { seen.insert(item.id) }
                        let fresh = entries.filter { seen.insert($0.id).inserted }
                        if !fresh.isEmpty {
                            onlineResults.append(contentsOf: fresh)
                            recomputeResults()
                        }
                    }
                }
            }
            await MainActor.run {
                guard seq == searchSeq else { return }
                onlineLoading = false
            }
        }
    }

    private func clearQuery() {
        suggestTask?.cancel()
        searchTask?.cancel()
        searchSeq += 1
        if query != "" {
            suppressQueryChange = true
            query = ""
        }
        submitted = false
        localResults = []
        onlineResults = []
        results = []
        onlineLoading = false
        suggestions = []
        scrollPosition.scrollTo(edge: .top)
        currentScrollY = 0
    }

    private func handlePlay(_ video: VideoFile) {
        if let variants = video.variants, variants.count > 1 {
            pickerVideo = video
            return
        }
        play(video)
    }

    private func play(_ video: VideoFile) {
        savedScrollY = currentScrollY
        dismissKeyboard()
        let local = localResults
        let online = onlineResults
        Task.detached(priority: .userInitiated) {
            var candidates = Database.shared.allVideos()
            var seen = Set(candidates.map(\.id))
            for item in local + online where seen.insert(item.id).inserted {
                candidates.append(item)
            }
            let queue = VideoLibraryService.shared.queueFor(video: video, in: candidates)
            await MainActor.run {
                appState.play(video: video, queue: queue.isEmpty ? [video] : queue)
            }
        }
    }

    private func closeSearch() {
        dismissKeyboard()
        suggestTask?.cancel()
        searchTask?.cancel()
        searchSeq += 1
        if let onBack {
            onBack()
        } else {
            appState.closeSearch()
        }
    }

    private func dismissKeyboard() {
        searchFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func iconName(for type: SuggestType) -> String {
        switch type {
        case .filename: return "film"
        case .folder: return "folder"
        case .tag: return "tag"
        case .recent: return "clock"
        }
    }

    private func iconColor(for type: SuggestType) -> Color {
        switch type {
        case .filename: return .accent
        case .folder: return .warning
        case .tag: return .success
        case .recent: return .textTertiary
        }
    }
}
