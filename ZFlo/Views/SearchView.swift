import SwiftUI
import UIKit

/// 搜索页：独立全屏界面（不是 sheet）。
/// 搜索 = 本地库 + 所有启用源的在线搜索（wd 参数），边到边追加。
/// 从搜索结果点视频播放时本页保持挂载；退出播放器后回到原来的搜索词、结果与滚动位置。
struct SearchView: View {
    @EnvironmentObject var appState: AppState

    @State private var query = ""
    @State private var submitted = false
    @State private var localResults: [VideoFile] = []
    @State private var onlineResults: [VideoFile] = []
    @State private var results: [VideoFile] = []
    @State private var onlineLoading = false
    @State private var history: [String] = []
    @State private var suggestions: [SuggestItem] = []
    @State private var viewMode: SearchMode = .all
    @State private var suggestTask: Task<Void, Never>?
    @State private var searchTask: Task<Void, Never>?
    /// 搜索批次号：新搜索发起后，旧批次迟到的结果直接丢弃
    @State private var searchSeq = 0
    /// 程序设置 query（点历史/建议/清除）时跳过一次 onChange，避免把刚发起的搜索取消
    @State private var suppressQueryChange = false
    @State private var pickerVideo: VideoFile?
    @State private var didAutoFocus = false
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var currentScrollY: CGFloat = 0
    @State private var savedScrollY: CGFloat?
    @FocusState private var fieldFocused: Bool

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
            header
            if submitted {
                resultsPane
            } else {
                panelPane
            }
        }
        .background(Color.background.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let player = appState.player,
               player.isMiniVisible,
               !appState.isPlayerPresented,
               !player.isClosed {
                MiniPlayerBar(
                    player: player,
                    onOpen: { appState.openPlayer() },
                    onClose: { appState.closePlayer() }
                )
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
        }
        .onAppear {
            history = Database.shared.searchHistory()
            guard !didAutoFocus else { return }
            didAutoFocus = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                if appState.isSearchPresented && !appState.isPlayerPresented {
                    fieldFocused = true
                }
            }
        }
        .onDisappear {
            // 被全屏播放器盖住时也会触发 onDisappear：此时搜索页仍然打开，不能清状态
            if !appState.isSearchPresented {
                suggestTask?.cancel()
                searchTask?.cancel()
                searchSeq += 1
                fieldFocused = false
            }
        }
        .onChange(of: appState.isSearchPresented) { _, presented in
            if !presented {
                fieldFocused = false
                suggestTask?.cancel()
            }
        }
        .onChange(of: appState.isPlayerPresented) { _, presented in
            if presented {
                if savedScrollY == nil { savedScrollY = currentScrollY }
                fieldFocused = false
                dismissKeyboard()
            } else if let y = savedScrollY {
                savedScrollY = nil
                DispatchQueue.main.async {
                    scrollPosition.scrollTo(y: y)
                }
            }
        }
        .onChange(of: viewMode) { _, _ in
            recomputeResults()
            scrollPosition.scrollTo(edge: .top)
            currentScrollY = 0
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
    }

    // MARK: - 顶栏（返回 + 搜索框 + 搜索按钮）

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                closeSearch()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.textPrimary)
                    .frame(width: 38, height: 38)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回")

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15))
                    .foregroundColor(.textTertiary)

                TextField("搜索视频、片源…", text: $query)
                    .font(.system(size: 15))
                    .foregroundColor(.textPrimary)
                    .focused($fieldFocused)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                    .onChange(of: query) { _, _ in onQueryChange() }
                    .onSubmit { runSearch() }

                if !query.isEmpty {
                    Button {
                        clearQuery()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundColor(.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(Color.surfaceElevated, in: Capsule())

            Button("搜索") { runSearch() }
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(query.trimmingCharacters(in: .whitespaces).isEmpty ? .textTertiary : .accent)
                .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty)
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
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

            // 计数行（对齐 .vh-sources-meta：共 N 条 + 片源搜索中…）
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
        switch viewMode {
        case .all:
            // 本地 + 跨源去重后的片源（本地已加载的源结果也参与合并）
            let localSources = localResults.filter(\.isSource)
            let merged = SourceDedupe.dedupe(localSources + onlineResults)
            results = localResults.filter { !$0.isSource } + merged
        case .local:
            results = localResults.filter { !$0.isSource }
        case .source:
            results = SourceDedupe.dedupe(localResults.filter(\.isSource) + onlineResults)
        }
    }

    // MARK: - 行为

    private func onQueryChange() {
        if suppressQueryChange {
            suppressQueryChange = false
            return
        }
        // 已提交结果后用户手动改词：回到建议面板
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

    /// 在后台线程做本地搜索/建议，避免大媒体库输入时阻塞主线程
    private static func makeSuggestions(_ q: String) -> [SuggestItem] {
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

    /// 点历史 / 建议：程序化改词并立即搜索，不能被 onChange 里的重置逻辑取消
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
        fieldFocused = false
        dismissKeyboard()
        scrollPosition.scrollTo(edge: .top)
        currentScrollY = 0

        searchSeq += 1
        let seq = searchSeq
        let sources = Database.shared.allSources().filter { $0.enabled && !$0.isSubscription }
        onlineLoading = !sources.isEmpty

        searchTask = Task {
            // 1) 本地库（含已加载的源视频）立即出结果（放后台线程，避免大库卡输入）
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
            await withTaskGroup(of: [VideoFile].self) { group in
                for source in sources {
                    group.addTask {
                        await SourceService.shared.search(source: source, query: q)
                    }
                }
                for await entries in group {
                    if Task.isCancelled { break }
                    await MainActor.run {
                        guard seq == searchSeq else { return }
                        // 本地已加载的源条目和在线结果 id 相同：合并去重，避免重复卡片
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
        fieldFocused = true
        scrollPosition.scrollTo(edge: .top)
        currentScrollY = 0
    }

    private func handlePlay(_ video: VideoFile) {
        // 跨源合并卡：先选线路，与片源页一致
        if let variants = video.variants, variants.count > 1 {
            pickerVideo = video
            return
        }
        play(video)
    }

    private func play(_ video: VideoFile) {
        savedScrollY = currentScrollY
        fieldFocused = false
        dismissKeyboard()

        // 队列用整个媒体库 + 本次在线搜索结果，保证自动连播能跨集
        var candidates = Database.shared.allVideos()
        var seen = Set(candidates.map(\.id))
        for item in localResults + onlineResults where seen.insert(item.id).inserted {
            candidates.append(item)
        }
        let queue = VideoLibraryService.shared.queueFor(video: video, in: candidates)
        // 注意：不关闭搜索页，也不 dismiss —— 搜索页留在全屏播放器下面
        appState.play(video: video, queue: queue.isEmpty ? [video] : queue)
    }

    private func closeSearch() {
        fieldFocused = false
        dismissKeyboard()
        suggestTask?.cancel()
        searchTask?.cancel()
        searchSeq += 1
        appState.closeSearch()
    }

    private func dismissKeyboard() {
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
