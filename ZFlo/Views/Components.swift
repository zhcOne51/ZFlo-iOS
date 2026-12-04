import SwiftUI
import UIKit

// 通用组件：视频卡片 / 网格 / 空态 / 骨架屏 / 收藏服务
// 布局严格照抄手机网页版 mobile-web：.vh-card / .vh-scard / .vh-grid / .vh-skeleton-grid

// MARK: - 收藏服务（统一读写收藏表，各视图订阅变更刷新）

final class FavoriteService: ObservableObject {
    static let shared = FavoriteService()
    @Published private(set) var favoritePaths: Set<String> = []

    private init() { reload() }

    func reload() {
        favoritePaths = Set(Database.shared.allFavorites().map(\.path))
    }

    func isFavorite(_ video: VideoFile) -> Bool {
        favoritePaths.contains(video.path)
    }

    func toggle(_ video: VideoFile) {
        if favoritePaths.contains(video.path) {
            Database.shared.deleteFavorite(path: video.path)
        } else {
            Database.shared.upsertFavorite(Favorite(
                path: video.path,
                name: video.name,
                addedAt: Date().timeIntervalSince1970,
                thumbnail: video.thumbnail,
                duration: video.duration
            ))
        }
        reload()
        NotificationCenter.default.post(name: .zfloFavoritesDidChange, object: nil)
    }
}

extension Notification.Name {
    static let zfloFavoritesDidChange = Notification.Name("zfloFavoritesDidChange")
}

// MARK: - 封面地址归一化（对齐 SourcesView.jsx absoluteCoverUrl）

enum CoverURL {
    /// 采集站 vod_pic 常是 `//img.x/1.jpg` 或 `/upload/1.jpg`，直接请求必然失败，
    /// 必须按播放地址补成绝对地址。
    static func absolute(_ raw: String?, base: String?) -> String? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasPrefix("//") { return "https:" + s }
        if s.hasPrefix("http://") || s.hasPrefix("https://") || s.hasPrefix("data:") || s.hasPrefix("file:") { return s }
        guard let base, !base.isEmpty, let resolved = URL(string: s, relativeTo: URL(string: base)) else { return nil }
        guard let scheme = resolved.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return resolved.absoluteString
    }
}

// MARK: - 视频卡片（照抄 .vh-card + .vh-scard）

struct VideoCard: View {
    let video: VideoFile
    var highlight: String = ""

    @State private var thumb: UIImage?
    @State private var showingPlaylistPicker = false
    @ObservedObject private var favorites = FavoriteService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // ── 封面：16:10、bg-tertiary 底、右下角标、底部进度条 ──
            ZStack(alignment: .bottomTrailing) {
                Color.surfaceElevated

                GeometryReader { geo in
                    if let thumb {
                        // 必须显式给定容器尺寸再裁剪：只写 aspectRatio(.fill) 而不设 frame，
                        // 图片会按自身比例撑出容器，相邻卡片互相重叠
                        Image(uiImage: thumb)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                    } else {
                        // 占位：无封面/加载失败时显示居中胶片图标（对齐 .ph-icon）
                        Image(systemName: "film")
                            .font(.system(size: 30))
                            .foregroundColor(.textTertiary.opacity(0.5))
                            .frame(width: geo.size.width, height: geo.size.height)
                    }
                }

                // 跨源合并角标（左上）：variants > 1 时显示「N 源」
                if let variants = video.variants, variants.count > 1 {
                    badge("\(variants.count) 源")
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(6)
                }

                // 右下角标：格式 + 时长（对齐 .vh-card .badges）
                HStack(spacing: 4) {
                    if let ext = formatLabel {
                        badge(ext)
                    }
                    if let duration = video.duration, duration > 0 {
                        badge(Formatters.duration(duration))
                    }
                }
                .padding(6)

                // 底部续播进度条：3px 半透底轨 + accent 填充
                if let pct = progressPct, pct > 0.01 {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Color.progressTrack
                            Color.accent.frame(width: geo.size.width * pct)
                        }
                    }
                    .frame(height: 3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
            }
            .aspectRatio(Thumb.ratio, contentMode: .fit)
            .clipped()

            // ── 元信息：标题固定两行 + 副信息行（对齐 .vh-card .meta）──
            VStack(alignment: .leading, spacing: 3) {
                highlightedName
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.textPrimary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // 固定两行高度：标题长短不一时同一行卡片仍对齐
                    .frame(minHeight: 2 * 13 * 1.35, alignment: .topLeading)

                HStack(spacing: 8) {
                    if video.isSource {
                        if let sourceName = video.sourceName, !sourceName.isEmpty {
                            Text(sourceName)
                                .lineLimit(1)
                        }
                    } else {
                        if video.size > 0 {
                            Text(Formatters.size(video.size))
                        }
                        if let createdAt = video.createdAt, createdAt > 0 {
                            Text(Formatters.date(createdAt))
                        }
                    }
                }
                .font(.system(size: 12))
                .foregroundColor(.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(EdgeInsets(top: 8, leading: 10, bottom: 10, trailing: 10))
        }
        .background(Color.surface)
        .clipShape(RoundedRectangle(cornerRadius: Thumb.corner, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: Thumb.corner, style: .continuous))
        .task(id: video.id) { await loadThumb() }
        .contextMenu {
            Button {
                favorites.toggle(video)
            } label: {
                Label(favorites.isFavorite(video) ? "取消收藏" : "收藏",
                      systemImage: favorites.isFavorite(video) ? "star.slash" : "star")
            }
            Button {
                showingPlaylistPicker = true
            } label: {
                Label("加入播放列表", systemImage: "text.badge.plus")
            }
            if video.isSource, let url = video.networkUrl ?? Optional(video.path) {
                Button {
                    if video.isHls {
                        DownloadService.shared.addHLS(url: url, name: video.name + ".ts",
                                                      referer: video.referer,
                                                      headers: video.userAgent.map { ["User-Agent": $0] })
                    } else {
                        DownloadService.shared.addDirect(url: url, name: video.name + video.extension,
                                                         referer: video.referer,
                                                         headers: video.userAgent.map { ["User-Agent": $0] })
                    }
                } label: {
                    Label("下载", systemImage: "arrow.down.circle")
                }
            }
        }
        .sheet(isPresented: $showingPlaylistPicker) {
            PlaylistPickerView(video: video)
        }
    }

    // 标题搜索高亮（对齐 VideoCard.jsx nameHtml：命中片段 accent 加粗）
    private var highlightedName: Text {
        let name = video.name
        let q = highlight.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty,
              let range = name.range(of: q, options: .caseInsensitive) else {
            return Text(name)
        }
        return Text(String(name[..<range.lowerBound]))
            + Text(String(name[range])).foregroundColor(.accent).bold()
            + Text(String(name[range.upperBound...]))
    }

    private var formatLabel: String? {
        let ext = video.extension.trimmingCharacters(in: .whitespaces)
        if !ext.isEmpty {
            return ext.hasPrefix(".") ? String(ext.dropFirst()).uppercased() : ext.uppercased()
        }
        // 源条目常没有扩展名，用 HLS 标记兜底，别让这一格空着
        if video.isSource && video.isHls { return "M3U8" }
        return nil
    }

    private var progressPct: Double? {
        guard let pos = video.lastPosition, let dur = video.duration,
              dur > 0, pos > 5 else { return nil }
        return min(1, pos / dur)
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.badgeBackground, in: RoundedRectangle(cornerRadius: 6))
    }

    private func loadThumb() async {
        // 源视频：远程封面（vod_pic），地址先归一化再带 Referer 请求
        if video.isSource {
            guard let raw = CoverURL.absolute(video.thumbnail, base: video.networkUrl ?? video.path) else { return }
            if let cached = RemoteImageService.shared.cachedImage(for: raw) {
                thumb = cached
                return
            }
            let image = await RemoteImageService.shared.image(for: raw, referer: video.referer)
            if let image { thumb = image }
            return
        }
        // 本地视频：AVFoundation 截帧
        if let cached = ThumbnailService.shared.thumbURL(for: video) {
            thumb = UIImage(contentsOfFile: cached.path)
            return
        }
        await withCheckedContinuation { continuation in
            _ = ThumbnailService.shared.thumbnail(for: video) { url in
                DispatchQueue.main.async {
                    if let url { thumb = UIImage(contentsOfFile: url.path) }
                    continuation.resume()
                }
            }
        }
    }
}

// MARK: - 网格（照抄 .vh-grid：2 列起步、gap 12、按宽度加列）

struct VideoGrid: View {
    let videos: [VideoFile]
    let onPlay: (VideoFile) -> Void
    var highlight: String = ""

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: GridSpec.gap),
                                   count: GridSpec.columns(for: geo.size.width)),
                    spacing: GridSpec.gap
                ) {
                    ForEach(videos, id: \.id) { video in
                        Button { onPlay(video) } label: {
                            VideoCard(video: video, highlight: highlight)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(GridSpec.padding)
            }
        }
    }
}

// MARK: - 空态

struct EmptyStateView: View {
    let icon: String
    let title: String
    let subtitle: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 44))
                .foregroundColor(.textTertiary)
                .padding(.bottom, 4)
            Text(title)
                .font(.headline)
                .foregroundColor(.textPrimary)
            Text(subtitle)
                .font(.callout)
                .foregroundColor(.textSecondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.accent)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 骨架屏（照抄 .vh-skeleton-grid）

struct SkeletonCard: View {
    @State private var shimmer = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RoundedRectangle(cornerRadius: Thumb.corner)
                .fill(Color.surfaceElevated)
                .aspectRatio(Thumb.ratio, contentMode: .fit)
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.surfaceElevated)
                .frame(height: 12)
                .frame(maxWidth: .infinity)
        }
        .opacity(shimmer ? 0.4 : 1)
        .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: shimmer)
        .onAppear { shimmer = true }
    }
}

struct SkeletonGrid: View {
    var count = 6

    var body: some View {
        GeometryReader { geo in
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: GridSpec.gap),
                               count: GridSpec.columns(for: geo.size.width)),
                spacing: GridSpec.gap
            ) {
                ForEach(0..<count, id: \.self) { _ in SkeletonCard() }
            }
            .padding(GridSpec.padding)
        }
    }
}

// MARK: - 加入播放列表

struct PlaylistPickerView: View {
    let video: VideoFile
    @Environment(\.dismiss) private var dismiss
    @State private var playlists: [Playlist] = []
    @State private var newName = ""
    @State private var showingNew = false

    var body: some View {
        NavigationStack {
            List {
                if playlists.isEmpty {
                    Text("还没有播放列表，先创建一个。")
                        .foregroundColor(.textSecondary)
                }
                ForEach(playlists, id: \.id) { playlist in
                    Button {
                        Database.shared.addPlaylistItem(playlistId: playlist.id, videoPath: video.path)
                        dismiss()
                    } label: {
                        HStack {
                            Image(systemName: "list.bullet.rectangle")
                                .foregroundColor(Color.accent)
                            Text(playlist.name)
                            Spacer()
                            Text("\(Database.shared.playlistItems(id: playlist.id).count)")
                                .font(.caption)
                                .foregroundColor(.textSecondary)
                        }
                    }
                }
            }
            .navigationTitle("加入播放列表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingNew = true } label: { Image(systemName: "plus") }
                }
            }
            .alert("新建播放列表", isPresented: $showingNew) {
                TextField("名称", text: $newName)
                Button("创建") {
                    let name = newName.trimmingCharacters(in: .whitespaces)
                    guard !name.isEmpty else { return }
                    let now = Date().timeIntervalSince1970
                    let playlist = Playlist(id: UUID().uuidString, name: name, createdAt: now, updatedAt: now)
                    Database.shared.upsertPlaylist(playlist)
                    newName = ""
                    reload()
                }
                Button("取消", role: .cancel) {}
            }
            .onAppear(perform: reload)
        }
    }

    private func reload() {
        playlists = Database.shared.allPlaylists()
    }
}

// MARK: - 格式化工具（对齐 mobile-web utils fmtDur / fmtSize / fmtDate）

enum Formatters {
    static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "--:--" }
        let s = Int(seconds)
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
        return String(format: "%02d:%02d", m, sec)
    }

    static func size(_ bytes: Int64) -> String {
        let b = Double(bytes)
        if b >= 1_073_741_824 { return String(format: "%.1f GB", b / 1_073_741_824) }
        if b >= 1_048_576 { return String(format: "%.1f MB", b / 1_048_576) }
        if b >= 1024 { return String(format: "%.0f KB", b / 1024) }
        return "\(bytes) B"
    }

    static func date(_ timestamp: Double?) -> String {
        guard let timestamp, timestamp > 0 else { return "" }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date(timeIntervalSince1970: timestamp))
    }
}
