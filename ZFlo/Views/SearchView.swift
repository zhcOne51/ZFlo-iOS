import SwiftUI
import UIKit

struct SearchView: View {
    let videos: [VideoFile]
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [VideoFile] = []
    @State private var history: [String] = []
    @State private var player: PlayerPresentation?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundColor(.textSecondary)
                    TextField("搜索视频、文件夹、片源", text: $query)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onSubmit { performSearch() }
                    if !query.isEmpty {
                        Button { query = ""; results = [] } label: {
                            Image(systemName: "xmark.circle.fill").foregroundColor(.textSecondary)
                        }
                    }
                }
                .padding(10)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal)

                if query.isEmpty {
                    if history.isEmpty {
                        EmptyStateView(icon: "magnifyingglass", title: "搜索媒体库", subtitle: "支持拼音首字母、模糊匹配；本地与片源一起搜")
                    } else {
                        List {
                            Section {
                                ForEach(history, id: \.self) { item in
                                    Button {
                                        query = item
                                        performSearch()
                                    } label: {
                                        HStack {
                                            Image(systemName: "clock").foregroundColor(.textSecondary)
                                            Text(item)
                                            Spacer()
                                        }
                                    }
                                    .swipeActions {
                                        Button(role: .destructive) {
                                            Database.shared.deleteSearchHistory(item)
                                            history = Database.shared.searchHistory()
                                        } label: {
                                            Label("删除", systemImage: "trash")
                                        }
                                    }
                                }
                                Button(role: .destructive) {
                                    Database.shared.clearSearchHistory()
                                    history = []
                                } label: {
                                    Label("清空搜索历史", systemImage: "trash")
                                }
                            } header: {
                                Text("搜索历史")
                            }
                        }
                        .listStyle(.insetGrouped)
                    }
                } else if results.isEmpty {
                    EmptyStateView(icon: "doc.text.magnifyingglass", title: "没有匹配结果", subtitle: "换个关键词试试")
                } else {
                    VideoGrid(videos: results, onPlay: play)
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
            .fullScreenCover(item: $player) { presentation in
                PlayerView(presentation: presentation, closeOnDisappear: true)
            }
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
        let queue = VideoLibraryService.shared.queueFor(video: video, in: videos)
        player = PlayerPresentation(video: video, queue: queue.isEmpty ? [video] : queue)
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
