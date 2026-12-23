import SwiftUI

/// 播放列表 / 收藏 / 统计 / 下载

// MARK: - 播放列表

struct PlaylistsView: View {
    @EnvironmentObject var appState: AppState
    @State private var playlists: [Playlist] = []
    @State private var itemCounts: [String: Int] = [:]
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
                    EmptyStateView(icon: "list.bullet.rectangle", title: "还没有播放列表", subtitle: "长按视频卡片，选择「加入播放列表」")
                }
            }
            .navigationTitle("播放列表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingNew = true } label: { Image(systemName: "plus") }
                }
            }
        }
        .onChange(of: appState.currentTab) { _, tab in
            if tab == .playlists { reload() }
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
        let list = Database.shared.allPlaylists()
        playlists = list
        itemCounts = Database.shared.playlistItemCounts()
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
        "\(itemCounts[playlist.id] ?? 0) 个视频"
    }

    private func deletePlaylists(_ offsets: IndexSet) {
        for idx in offsets {
            let pl = playlists[idx]
            Database.shared.deletePlaylist(playlistId: pl.id)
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
                EmptyStateView(icon: "list.bullet.rectangle", title: "列表是空的", subtitle: "长按视频卡片，选择「加入播放列表」")
            } else {
                List {
                    ForEach(videos, id: \.id) { video in
                        Button {
                            play(video)
                        } label: {
                            HStack(spacing: 10) {
                                VideoThumbnail(video: video, iconSize: 16, placeholderIcon: "play.rectangle")
                                    .frame(width: 64, height: 40)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(video.name).font(.subheadline).lineLimit(2)
                                    Text(Formatters.duration(video.duration))
                                        .font(.caption2)
                                        .foregroundColor(.textSecondary)
                                }
                                Spacer()
                                Image(systemName: "play.circle.fill")
                                    .foregroundColor(Color.accent)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                remove(video)
                            } label: {
                                Label("移出列表", systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .background(Color.background)
            }
        }
        .navigationTitle(playlist.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: loadVideos)
        .onChange(of: appState.isPlayerPresented) { _, presented in
            if !presented { loadVideos() }
        }
    }

    private func remove(_ video: VideoFile) {
        Database.shared.deletePlaylistItem(playlistId: playlist.id, videoPath: video.path)
        loadVideos()
    }

    private func loadVideos() {
        let playlistId = playlist.id
        Task.detached(priority: .userInitiated) {
            let items = Database.shared.playlistItems(id: playlistId)
                .sorted { $0.sortOrder < $1.sortOrder }
            let list: [VideoFile] = items.compactMap { item in
                if let found = Database.shared.video(path: item.videoPath)
                    ?? Database.shared.video(networkUrl: item.videoPath) {
                    return found
                }
                let path = item.videoPath
                let networkUrl: String?
                if path.hasPrefix("http://") || path.hasPrefix("https://") {
                    networkUrl = path
                } else if let range = path.range(of: ":http") {
                    networkUrl = String(path[range.lowerBound...].dropFirst())
                } else {
                    networkUrl = nil
                }
                guard let networkUrl else { return nil }
                var referer: String?
                var userAgent: String?
                if let colon = path.firstIndex(of: ":"), path[..<colon].contains("-") {
                    let sourceId = String(path[..<colon])
                    if let source = Database.shared.source(id: sourceId) {
                        referer = source.headers["Referer"]
                        userAgent = source.headers["User-Agent"]
                    }
                }
                let name = Database.shared.position(key: networkUrl)?.name
                    ?? URL(string: networkUrl)?.lastPathComponent
                    ?? "在线视频"
                return VideoFile(
                    id: path,
                    name: name,
                    path: path,
                    size: 0,
                    extension: "",
                    folderPath: "在线播放",
                    sourceId: "online",
                    sourceName: "在线播放",
                    sourceType: "vod",
                    networkUrl: networkUrl,
                    referer: referer,
                    userAgent: userAgent
                )
            }
            await MainActor.run { videos = list }
        }
    }

    private func play(_ video: VideoFile) {
        let queue = videos
        appState.play(video: video, queue: queue.isEmpty ? [video] : queue)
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
                            // 同步 FavoriteService，卡片长按菜单/播放器星标才会跟着变
                            FavoriteService.shared.reload()
                            reload()
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .background(Color.background)
                }
            }
            .navigationTitle("收藏")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear(perform: reload)
            .onChange(of: appState.currentTab) { _, tab in
                if tab == .favorites { reload() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .zfloFavoritesDidChange)) { _ in
                reload()
            }
        }
    }

    private func play(_ fav: Favorite) {
        // 本地视频按 path 查；源视频收藏的是合成 path（源ID:URL），先按 path 查，
        // 查不到再按 networkUrl 兜底；在线搜索结果不在库里时从合成 path 还原可播放条目。
        let found = Database.shared.video(path: fav.path)
            ?? Database.shared.video(networkUrl: fav.path)
        let video: VideoFile
        if let found {
            video = found
        } else {
            let networkUrl: String?
            if fav.path.hasPrefix("http://") || fav.path.hasPrefix("https://") {
                networkUrl = fav.path
            } else if let range = fav.path.range(of: ":http") {
                networkUrl = String(fav.path[range.lowerBound...].dropFirst())
            } else {
                networkUrl = nil
            }
            if networkUrl == nil, fav.path.hasPrefix("/"), FileManager.default.fileExists(atPath: fav.path) {
                let ext = URL(fileURLWithPath: fav.path).pathExtension
                let fallback = VideoFile(
                    id: fav.path, name: fav.name, path: fav.path, size: 0,
                    extension: ext.isEmpty ? "" : "." + ext,
                    folderPath: (fav.path as NSString).deletingLastPathComponent,
                    duration: fav.duration
                )
                appState.play(video: fallback, queue: [fallback])
                return
            }
            guard let networkUrl else { return }
            // 合成 path = "源ID:URL"；在线搜索结果不在库里，但源本身在库里，
            // 取回 Referer/UA，避免防盗链源收藏后播放 403。
            var referer: String?
            var userAgent: String?
            if let colon = fav.path.firstIndex(of: ":"), fav.path[..<colon].contains("-") {
                let sourceId = String(fav.path[..<colon])
                if let source = Database.shared.source(id: sourceId) {
                    referer = source.headers["Referer"]
                    userAgent = source.headers["User-Agent"]
                }
            }
            video = VideoFile(
                id: fav.path,
                name: fav.name,
                path: fav.path,
                size: 0,
                extension: "",
                folderPath: "在线播放",
                thumbnail: fav.thumbnail,
                sourceId: "favorite",
                sourceName: "在线播放",
                sourceType: "vod",
                networkUrl: networkUrl,
                referer: referer,
                userAgent: userAgent,
                createdAt: fav.addedAt,
                duration: fav.duration
            )
        }
        appState.play(video: video, in: Database.shared.allVideos())
    }

    private func reload() {
        favorites = Database.shared.allFavorites()
    }
}

// MARK: - 统计

struct StatsView: View {
    @EnvironmentObject var appState: AppState
    /// 由 fullScreenCover 弹出时注入关闭动作；未注入时回退切换 currentTab
    var onClose: (() -> Void)? = nil
    @State private var stats = PlayStatsPayload()
    @State private var topVideos: [(name: String, count: Int, duration: Double)] = []
    @State private var showingSettings = false

    var body: some View {
        VStack(spacing: 0) {
            // 单层自绘顶栏：左侧退出按钮、紧邻右侧「统计」标题、最右侧设置齿轮严格同一行上下对齐
            HStack(spacing: 12) {
                Button {
                    closeStats()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("退出统计")

                Text("统计")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.textPrimary)

                Spacer()

                Button {
                    showingSettings = true
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.accent)
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("设置")
            }
            .frame(height: 44)
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 12)

            // 剩余元素整体上移：紧跟顶栏，不再被内层 NavigationStack 的第二行工具栏占位
            ScrollView {
                VStack(spacing: 14) {
                    HStack(spacing: 12) {
                        StatCard(icon: "clock.fill", color: .accent, title: "总观看时长",
                                 value: String(format: "%.1f 小时", stats.totalWatchTime / 3600))
                        StatCard(icon: "play.circle.fill", color: .success, title: "总播放次数",
                                 value: "\(stats.videoWatchCount.values.reduce(0, +))" as String)
                    }
                    HStack(spacing: 12) {
                        StatCard(icon: "film.fill", color: .warning, title: "看过影片",
                                 value: "\(stats.videoWatchCount.count)" as String)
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
                .padding(.horizontal, 14)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.background.ignoresSafeArea())
        .sheet(isPresented: $showingSettings) {
            SettingsView()
        }
        .onAppear(perform: load)
        .onChange(of: appState.currentTab) { _, tab in
            if tab == .stats { load() }
        }
    }

    private func closeStats() {
        if let onClose {
            onClose()
            return
        }
        let prev = appState.previousTab
        appState.currentTab = (prev == .stats || prev == .search) ? .library : prev
    }

    private var last7DaysDuration: Int {
        let now = Date().timeIntervalSince1970
        let weekAgo = now - 7 * 86400
        return stats.dailyStats
            .filter { key, _ in
                if let date = DateFormatter.zhDate.date(from: key) {
                    return date.timeIntervalSince1970 >= weekAgo
                }
                return false
            }
            .values
            .reduce(0) { Int($0) + Int($1) }
    }

    private func load() {
        Task.detached(priority: .userInitiated) {
            let loadedStats = Database.shared.loadStats()
            let entries = loadedStats.videoWatchCount
                .sorted { $0.value > $1.value }
                .prefix(10)
                .map { key, count in
                    let name = Database.shared.position(key: key)?.name
                        ?? Database.shared.video(path: key)?.name
                        ?? Database.shared.video(networkUrl: key)?.name
                        ?? key
                    return (name: name, count: count, duration: loadedStats.videoWatchDuration[key] ?? 0)
                }
            await MainActor.run {
                stats = loadedStats
                topVideos = entries
            }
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
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { tasks = service.tasks }
            .onChange(of: service.tasks) { _, newTasks in tasks = newTasks }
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
