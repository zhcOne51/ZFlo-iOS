import SwiftUI
import UIKit

/// 搜索视图：照抄手机网页版 SearchView.jsx
/// 胶囊搜索框（放大镜/清除/搜索按钮）→ 历史/建议面板 ↔ 结果层（全部/仅本地/仅片源 分段）
/// 搜索 = 本地库 + 所有启用源的在线搜索（wd 参数），边到边追加，与电脑版一致。
struct SearchView: View {
    let videos: [VideoFile]
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var appState: AppState

    @State private var query = ""
    @State private var submitted = false
    @State private var localResults: [VideoFile] = []
    @State private var onlineResults: [VideoFile] = []
    @State private var onlineLoading = false
    @State private var history: [String] = []
    @State private var suggestions: [SuggestItem] = []
    @State private var viewMode: SearchMode = .all
    @State private var suggestTask: Task<Void, Never>?
    @State private var searchTask: Task<Void, Never>?
    /// 搜索批次号：新搜索发起后，旧批次迟到的结果直接丢弃
    @State private var searchSeq = 0

    enum SearchMode: String, CaseIterable {
        case all = "全部"
        case local = "仅本地"
        case source = "仅片源"
    }

    struct SuggestItem: Identifiable {
        let id = UUID()
        let text: String
        let type: SuggestType
    }
    enum SuggestType: String {
        case filename = "视频"
        case folder = "文件夹"
        case tag = "标签"
        case recent = "最近"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchField
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)

                if submitted {
                    resultsPane
                } else {
                    panelPane
                }
            }
            .background(Color.background.ignoresSafeArea())
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear { history = Database.shared.searchHistory() }
        }
    }

    // MARK: - 搜索框（对齐 .vh-search-field）

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16))
                .foregroundColor(.textTertiary)

            TextField("搜索视频...", text: $query)
                .font(.system(size: 15))
                .foregroundColor(.textPrimary)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onChange(of: query) { _ in onQueryChange() }
                .onSubmit { runSearch() }

            Button {
                clearQuery()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.textTertiary)
                    .frame(width: 22, height: 22)
                    .background(Color.textTertiary.opacity(0.22), in: Circle())
            }
            .buttonStyle(.plain)
            .opacity(query.isEmpty ? 0 : 1)
            .disabled(query.isEmpty)

            Rectangle()
                .fill(Color.separator)
                .frame(width: 1, height: 20)

            Button("搜索") { runSearch() }
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.accent)
                .buttonStyle(.plain)
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(height: 40)
        .background(Color.surfaceElevated, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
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
                    HStack {
                        Button {
                            query = item
                            runSearch()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "clock")
                                    .font(.system(size: 14))
                                    .foregroundColor(.textTertiary)
                                Text(item)
                                    .font(.system(size: 15))
                                    .foregroundColor(.textPrimary)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button {
                            Database.shared.deleteSearchHistory(item)
                            history = Database.shared.searchHistory()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 12))
                                .foregroundColor(.textTertiary)
                                .padding(4)
                        }
                        .buttonStyle(.plain)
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
                        query = s.text
                        runSearch()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: iconName(for: s.type))
                                .font(.system(size: 14))
                                .foregroundColor(iconColor(for: s.type))
                            highlightedText(s.text, query: query)
                                .font(.system(size: 15))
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
                Text("共 \(filteredResults.count) 条")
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

            if filteredResults.isEmpty {
                if onlineLoading {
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
                VideoGrid(videos: filteredResults, onPlay: play, highlight: query)
            }
        }
    }

    private var filteredResults: [VideoFile] {
        switch viewMode {
        case .all:
            // 本地 + 跨源去重后的片源（本地已加载的源结果也参与合并）
            let localSources = localResults.filter(\.isSource)
            let merged = SourceDedupe.dedupe(localSources + onlineResults)
            return localResults.filter { !$0.isSource } + merged
        case .local:
            return localResults.filter { !$0.isSource }
        case .source:
            return SourceDedupe.dedupe(localResults.filter(\.isSource) + onlineResults)
        }
    }

    // MARK: - 行为

    private func onQueryChange() {
        submitted = false
        suggestTask?.cancel()
        searchTask?.cancel()
        onlineLoading = false
        onlineResults = []
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else {
            suggestions = []
            return
        }
        suggestTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { buildSuggestions(q) }
        }
    }

    private func buildSuggestions(_ q: String) {
        var items: [SuggestItem] = []
        var seen = Set<String>()
        let tags = Database.shared.allTags()
        let local = VideoLibraryService.shared.search(query: q, videos: videos, tags: tags)
        for v in local.prefix(8) where !seen.contains(v.name) {
            seen.insert(v.name)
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
        suggestions = Array(items.prefix(12))
    }

    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        suggestTask?.cancel()
        searchTask?.cancel()
        suggestions = []
        submitted = true
        onlineResults = []
        Database.shared.addSearchHistory(q)
        history = Database.shared.searchHistory()
        dismissKeyboard()

        searchSeq += 1
        let seq = searchSeq
        onlineLoading = true

        searchTask = Task {
            // 1) 本地库（含已加载的源视频）立即出结果
            let tags = Database.shared.allTags()
            let found = VideoLibraryService.shared.search(query: q, videos: videos, tags: tags)
            await MainActor.run {
                guard seq == searchSeq else { return }
                localResults = found
            }

            // 2) 所有启用源在线搜索：并发发起，每个源回来就追加（流式）
            let sources = Database.shared.allSources().filter { $0.enabled && !$0.isSubscription }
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
                        // 按 id 去重追加，新结果直接出现在网格尾部
                        let known = Set(onlineResults.map(\.id))
                        let fresh = entries.filter { !known.contains($0.id) }
                        if !fresh.isEmpty {
                            onlineResults.append(contentsOf: fresh)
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
        query = ""
        submitted = false
        localResults = []
        onlineResults = []
        onlineLoading = false
        suggestions = []
        suggestTask?.cancel()
        searchTask?.cancel()
    }

    private func play(_ video: VideoFile) {
        let queue = VideoLibraryService.shared.queueFor(video: video, in: videos)
        appState.player = PlayerPresentation(video: video, queue: queue.isEmpty ? [video] : queue)
        dismiss()
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func highlightedText(_ text: String, query: String) -> Text {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, let range = text.range(of: q, options: .caseInsensitive) else {
            return Text(text).foregroundColor(.textPrimary)
        }
        return Text(String(text[..<range.lowerBound])).foregroundColor(.textPrimary)
            + Text(String(text[range])).foregroundColor(.accent)
            + Text(String(text[range.upperBound...])).foregroundColor(.textPrimary)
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
