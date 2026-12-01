import SwiftUI

struct SearchView: View {
    let videos: [VideoFile]
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) var dismiss
    @State private var query = ""
    @State private var results: [VideoFile] = []
    @State private var history: [String] = []

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundColor(.textSecondary)
                    TextField("搜索视频、文件夹", text: $query)
                        .autocorrectionDisabled()
                        .onSubmit { performSearch() }
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundColor(.textSecondary) }
                    }
                }
                .padding(10)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal)

                if query.isEmpty {
                    // 搜索历史
                    if history.isEmpty {
                        EmptyStateView(icon: "magnifyingglass", title: "搜索媒体库", subtitle: "支持拼音首字母、模糊匹配")
                    } else {
                        List {
                            Section("搜索历史") {
                                ForEach(history, id: \.self) { item in
                                    Button {
                                        query = item
                                        performSearch()
                                    } label: {
                                        HStack {
                                            Image(systemName: "clock").foregroundColor(.textSecondary)
                                            Text(item)
                                        }
                                    }
                                }
                                .onDelete { offsets in
                                    // 简单删除（本地内存）
                                }
                            }
                        }
                        .listStyle(.insetGrouped)
                    }
                } else {
                    if results.isEmpty {
                        EmptyStateView(icon: "doc.text.magnifyingglass", title: "没有匹配结果", subtitle: "换个关键词试试")
                    } else {
                        VideoGrid(videos: results, onPlay: play)
                    }
                }
            }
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

    private func performSearch() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        Database.shared.addSearchHistory(q)
        history = Database.shared.searchHistory()
        let tags = Database.shared.allTags()
        results = VideoLibraryService.shared.search(query: q, videos: videos, tags: tags)
        dismissKeyboard()
    }

    private func play(_ video: VideoFile) {
        let presentation = PlayerPresentation(video: video, queue: [video])
        appState.player = presentation
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
