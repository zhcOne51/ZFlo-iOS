import SwiftUI
import UIKit

/// 搜索视图：照抄手机网页版 SearchView.jsx
/// 胶囊搜索框（放大镜/清除/搜索按钮）→ 历史/建议面板 ↔ 结果层（全部/仅本地/仅片源 分段）
struct SearchView: View {
    let videos: [VideoFile]
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var appState: AppState

    @State private var query = ""
    @State private var submitted = false
    @State private var searching = false
    @State private var results: [VideoFile] = []
    @State private var history: [String] = []
    @State private var suggestions: [SuggestItem] = []
    @State private var viewMode: SearchMode = .all
    @State private var suggestTask: Task<Void, Never>?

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

    // MARK: - 搜索框（对齐 .vh-search-field：40 高胶囊、accent 描边聚焦、清除/搜索按钮）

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

            // 清除按钮固定占位，出现/消失不推动输入文字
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
        .overlay(alignment: .bottom) {
            // 搜索中：底部 2px accent 进度线
            if searching {
                ProgressView()
                    .scaleEffect(x: 1, y: 0.4)
                    .tint(.accent)
                    .padding(.horizontal, 14)
                    .offset(y: 4)
            }
        }
    }

    // MARK: - 面板层（历史 / 建议）

    @ViewBuilder
    private var panelPane: some View {
        if query.trimmingCharacters(in: .whitespaces).isEmpty {
            if history.isEmpty {
                EmptyStateView(icon: "magnifyingglass",
                               title: "输入关键词搜索视频",
                               subtitle: "支持拼音首字母、模糊匹配；本地与片源一起搜")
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

    // MARK: - 结果层（分段 + 计数 + 混排网格）

    private var resultsPane: some View {
        VStack(spacing: 0) {
            // 视图模式分段（对齐 .vh-smode）
            Picker("", selection: $viewMode) {
                ForEach(SearchMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            // 计数行（对齐 .vh-sources-meta）
            HStack(spacing: 8) {
                Text("共 \(filteredResults.count) 条")
                    .font(.system(size: 12))
                    .foregroundColor(.textTertiary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 6)

            if filteredResults.isEmpty {
                EmptyStateView(icon: "doc.text.magnifyingglass",
                               title: "未找到匹配视频",
                               subtitle: "换个关键词试试")
            } else {
                VideoGrid(videos: filteredResults, onPlay: play, highlight: query)
            }
        }
    }

    private var filteredResults: [VideoFile] {
        switch viewMode {
        case .all: return results
        case .local: return results.filter { !$0.isSource }
        case .source: return results.filter(\.isSource)
        }
    }

    // MARK: - 行为

    private func onQueryChange() {
        submitted = false
        suggestTask?.cancel()
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else {
            suggestions = []
            return
        }
        // 250ms 防抖，与网页版一致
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
        // 文件夹建议
        var folders = Set<String>()
        for v in videos where !v.isSource {
            let folder = (v.folderPath as NSString).lastPathComponent
            guard !folder.isEmpty, !folders.contains(folder) else { continue }
            if Pinyin.fuzzyMatch(text: folder, query: q) {
                folders.insert(folder)
                items.append(SuggestItem(text: folder, type: .folder))
            }
        }
        // 标签建议
        for tag in tags where Pinyin.fuzzyMatch(text: tag.name, query: q) {
            items.append(SuggestItem(text: tag.name, type: .tag))
        }
        suggestions = Array(items.prefix(12))
    }

    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        suggestTask?.cancel()
        suggestions = []
        searching = true
        submitted = true
        Database.shared.addSearchHistory(q)
        history = Database.shared.searchHistory()
        dismissKeyboard()
        Task {
            let tags = Database.shared.allTags()
            let found = VideoLibraryService.shared.search(query: q, videos: videos, tags: tags)
            // 片源结果按桌面端同一套规则跨源去重
            let local = found.filter { !$0.isSource }
            let source = SourceDedupe.dedupe(found.filter(\.isSource))
            await MainActor.run {
                results = local + source
                searching = false
            }
        }
    }

    private func clearQuery() {
        query = ""
        submitted = false
        results = []
        suggestions = []
        suggestTask?.cancel()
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
