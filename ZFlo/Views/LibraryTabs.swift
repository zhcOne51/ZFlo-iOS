import SwiftUI
import GRDB

/// 播放列表 / 收藏 / 统计 / 下载 四个 Tab

// MARK: - 播放列表

struct PlaylistsView: View {
    @EnvironmentObject var appState: AppState
    @State private var playlists: [Playlist] = []
    @State private var showingNew = false
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                ForEach(playlists, id: \.id) { playlist in
                    NavigationLink {
                        PlaylistDetailView(playlist: playlist)
                    } label: {
                        playlistRow(playlist)
                    }
                }
                .onDelete(perform: deletePlaylists)
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Color.background)
            .overlay {
                if playlists.isEmpty {
                    EmptyStateView(icon: "list.bullet.rectangle", title: "还没有播放列表", subtitle: "从视频长按或详情里加入")
                }
            }
            .navigationTitle("播放列表")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingNew = true } label: { Image(systemName: "plus") }
                }
            }
        }
        .alert("新建播放列表", isPresented: $showingNew) {
            TextField("名称", text: $newName)
            Button("创建") {
                guard !newName.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                let now = Date().timeIntervalSince1970
                let pl = Playlist(id: UUID().uuidString, name: newName, createdAt: now, updatedAt: now)
                Database.shared.upsertPlaylist(pl)
                newName = ""
                reload()
            }
            Button("取消", role: .cancel) {}
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        playlists = Database.shared.allPlaylists()
    }

    @ViewBuilder
    private func playlistRow(_ playlist: Playlist) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "list.bullet.rectangle")
                .foregroundColor(Color.accent)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name).font(.subheadline.weight(.medium))
                Text(itemCountText(playlist)).font(.caption2).foregroundColor(.textSecondary)
            }
        }
    }

    private func itemCountText(_ playlist: Playlist) -> String {
        let count = Database.shared.playlistItems(id: playlist.id).count
        return "\(count) 个视频"
    }

    private func deletePlaylists(_ offsets: IndexSet) {
        for idx in offsets {
            let pl = playlists[idx]
            try? Database.shared.dbQueue.write { db in
                try Playlist.filter(Column("id") == pl.id).deleteAll(db)
                try PlaylistItem.filter(Column("playlistId") == pl.id).deleteAll(db)
            }
        }
        reload()
    }
}

struct PlaylistDetailView: View {
    @EnvironmentObject var appState: AppState
    let playlist: Playlist
    @State private var videos: [VideoFile] = []

    var body: some View {
        Group {
            if videos.isEmpty {
                EmptyStateView(icon: "list.bullet.rectangle", title: "列表是空的", subtitle: "从媒体库长按视频加入")
            } else {
                VideoGrid(videos: videos, onPlay: play)
            }
        }
        .navigationTitle(playlist.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: loadVideos)
    }

    private func loadVideos() {
        let items = Database.shared.playlistItems(id: playlist.id)
            .sorted { $0.sortOrder < $1.sortOrder }
        // 源视频按 networkUrl 兜底，避免加入列表后源条目丢失
        videos = items.compactMap {
            Database.shared.video(path: $0.videoPath) ?? Database.shared.video(networkUrl: $0.videoPath)
        }
    }

    private func play(_ video: VideoFile) {
        let queue = videos
        let presentation = PlayerPresentation(video: video, queue: queue.isEmpty ? [video] : queue)
        appState.player = presentation
    }
}

// MARK: - 收藏

struct FavoritesView: View {
    @EnvironmentObject var appState: AppState
    @State private var favorites: [Favorite] = []

    var body: some View {
        NavigationStack {
            Group {
                if favorites.isEmpty {
                    EmptyStateView(icon: "star", title: "还没有收藏", subtitle: "播放时点星标收藏")
                } else {
                    List {
                        ForEach(favorites, id: \.path) { fav in
                            Button {
                                play(fav)
                            } label: {
                                HStack(spacing: 12) {
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(Color.favorite.opacity(0.25))
                                        .frame(width: 44, height: 44)
                                        .overlay(Image(systemName: "star.fill").foregroundColor(.favorite))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(fav.name).font(.subheadline).lineLimit(1)
                                        Text(Formatters.duration(fav.duration)).font(.caption2).foregroundColor(.textSecondary)
                                    }
                                    Spacer()
                                }
                            }
                        }
                        .onDelete { offsets in
                            for idx in offsets {
                                Database.shared.deleteFavorite(path: favorites[idx].path)
                            }
                            reload()
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .background(Color.background)
                }
            }
            .navigationTitle("收藏")
            .onAppear(perform: reload)
            .onReceive(NotificationCenter.default.publisher(for: .zfloFavoritesDidChange)) { _ in
                reload()
            }
        }
    }

    private func play(_ fav: Favorite) {
        // 本地视频按 path 查；源视频收藏的是合成 path（源ID:URL），先按 path 查，
        // 查不到再按 networkUrl 兜底，避免收藏源视频点了没反应。
        let video = Database.shared.video(path: fav.path)
            ?? Database.shared.video(networkUrl: fav.path)
        guard let video else { return }
        let queue = VideoLibraryService.shared.queueFor(video: video, in: Database.shared.allVideos())
        appState.player = PlayerPresentation(video: video, queue: queue.isEmpty ? [video] : queue)
    }

    private func reload() {
        favorites = Database.shared.allFavorites()
    }
}

// MARK: - 统计

struct StatsView: View {
    @State private var stats = PlayStatsPayload()
    @State private var topVideos: [(name: String, count: Int, duration: Double)] = []
    @State private var showingSettings = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    HStack {
                        StatCard(icon: "clock.fill", color: .accent, title: "总观看时长",
                                 value: String(format: "%.1f 小时", stats.totalWatchTime / 3600))
                        StatCard(icon: "play.circle.fill", color: .success, title: "总播放次数",
                                 value: "\(stats.videoWatchCount.values.reduce(0, +))")
                    }
                    HStack {
                        StatCard(icon: "film.fill", color: .warning, title: "看过影片",
                                 value: "\(stats.videoWatchCount.count)")
                        StatCard(icon: "calendar", color: .favorite, title: "最近 7 天",
                                 value: "\(last7DaysDuration / 60) 分钟")
                    }

                    if !topVideos.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("常看榜").font(.headline)
                            ForEach(topVideos.prefix(10), id: \.name) { item in
                                HStack {
                                    Text(item.name).font(.subheadline).lineLimit(1)
                                    Spacer()
                                    Text("\(item.count) 次")
                                        .font(.caption)
                                        .foregroundColor(.textSecondary)
                                }
                            }
                        }
                        .padding()
                        .background(Color.surface, in: RoundedRectangle(cornerRadius: .radiusCard))
                    }
                }
                .padding()
            }
            .navigationTitle("统计")
            .background(Color.background.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingSettings = true } label: {
                        Image(systemName: "gearshape.fill")
                    }
                }
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView()
            }
            .onAppear(perform: load)
        }
    }

    private var last7DaysDuration: Int {
        let now = Date().timeIntervalSince1970
        let weekAgo = now - 7 * 86400
        return stats.dailyStats
            .filter { key, _ in
                // 简化：key 是 YYYY-MM-DD，用日期比较
                if let date = DateFormatter.zhDate.date(from: key) {
                    return date.timeIntervalSince1970 >= weekAgo
                }
                return false
            }
            .values
            .reduce(0) { Int($0) + Int($1) }
    }

    private func load() {
        stats = Database.shared.loadStats()
        topVideos = stats.videoWatchCount
            .sorted { $0.value > $1.value }
            .prefix(10)
            .map { key, count in
                let name = Database.shared.position(key: key)?.name
                    ?? Database.shared.video(path: key)?.name
                    ?? Database.shared.video(networkUrl: key)?.name
                    ?? key
                return (name: name, count: count, duration: stats.videoWatchDuration[key] ?? 0)
            }
    }
}

struct StatCard: View {
    let icon: String
    let color: Color
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon).foregroundColor(color)
            Text(value)
                .font(.title3.weight(.semibold))
                .lineLimit(1)
            Text(title)
                .font(.caption)
                .foregroundColor(.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color.surface, in: RoundedRectangle(cornerRadius: .radiusCard))
    }
}

extension DateFormatter {
    static let zhDate: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}

// MARK: - 下载

struct DownloadsView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var service = DownloadService.shared
    @State private var tasks: [DownloadTask] = []

    var body: some View {
        NavigationStack {
            Group {
                if tasks.isEmpty {
                    EmptyStateView(icon: "arrow.down.circle", title: "没有下载任务", subtitle: "播放源视频时点下载")
                } else {
                    List {
                        ForEach(tasks, id: \.id) { task in
                            DownloadRow(task: task) { action in
                                handle(action, for: task)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .background(Color.background)
                }
            }
            .navigationTitle("下载")
            .onAppear { tasks = service.tasks }
            .onChange(of: service.tasks) { newTasks in tasks = newTasks }
        }
    }

    private func handle(_ action: DownloadAction, for task: DownloadTask) {
        switch action {
        case .start: service.start(taskID: task.id)
        case .pause: service.pause(taskID: task.id)
        case .delete: service.remove(taskID: task.id)
        }
    }
}

enum DownloadAction {
    case start, pause, delete
}

struct DownloadRow: View {
    let task: DownloadTask
    let onAction: (DownloadAction) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: statusIcon)
                .foregroundColor(statusColor)
                .font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text(task.name).font(.subheadline).lineLimit(1)
                ProgressView(value: task.percent)
                    .tint(statusColor)
                Text("\(Formatters.size(task.downloadedSize)) / \(Formatters.size(task.totalSize))")
                    .font(.caption2)
                    .foregroundColor(.textSecondary)
            }
            Spacer()
            if task.status == "running" {
                Button { onAction(.pause) } label: { Image(systemName: "pause.circle").font(.title3) }
            } else if task.status == "queued" || task.status == "paused" {
                Button { onAction(.start) } label: { Image(systemName: "play.circle").font(.title3) }
            } else if task.status == "error" {
                Button { onAction(.start) } label: { Image(systemName: "arrow.clockwise.circle").font(.title3) }
            }
            Button { onAction(.delete) } label: {
                Image(systemName: "trash").font(.title3).foregroundColor(.danger)
            }
        }
    }

    private var statusIcon: String {
        switch task.status {
        case "running": return "arrow.down.circle.fill"
        case "done": return "checkmark.circle.fill"
        case "error": return "exclamationmark.triangle.fill"
        case "paused": return "pause.circle"
        default: return "clock"
        }
    }

    private var statusColor: Color {
        switch task.status {
        case "done": return .success
        case "error": return .danger
        case "running": return .accent
        default: return .textSecondary
        }
    }
}
