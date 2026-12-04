import SwiftUI
import UIKit

struct RootView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        ZStack(alignment: .bottom) {
            // 各 tab 用独立的 NavigationStack 常驻，切换不销毁视图 → 滚动位置自然保留
            TabView(selection: $appState.currentTab) {
                LibraryView()
                    .tabItem { Label("媒体库", systemImage: "play.rectangle.on.rectangle") }
                    .tag(Tab.library)
                SourcesView()
                    .tabItem { Label("片源", systemImage: "antenna.radiowaves.left.and.right") }
                    .tag(Tab.sources)
                PlaylistsView()
                    .tabItem { Label("列表", systemImage: "list.bullet.rectangle") }
                    .tag(Tab.playlists)
                FavoritesView()
                    .tabItem { Label("收藏", systemImage: "star") }
                    .tag(Tab.favorites)
                StatsView()
                    .tabItem { Label("统计", systemImage: "chart.bar") }
                    .tag(Tab.stats)
            }
            .tint(Color.accent)

            // 底部 mini 播放条（液态玻璃胶囊）：封面 + 名称 + 进度 + 播放键
            if let player = appState.player, player.isMiniVisible {
                MiniPlayerBar(
                    player: player,
                    onOpen: {
                        let current = appState.player
                        appState.player = nil
                        DispatchQueue.main.async {
                            appState.player = current
                        }
                    },
                    onClose: {
                        player.close()
                        appState.player = nil
                    }
                )
                .padding(.horizontal, 12)
                .padding(.bottom, 54)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .fullScreenCover(item: $appState.player) { player in
            PlayerView(presentation: player, onClose: { appState.player = nil })
        }
        .preferredColorScheme(.dark)
    }
}

struct MiniPlayerBar: View {
    @ObservedObject var player: PlayerPresentation
    var onOpen: () -> Void = {}
    var onClose: () -> Void = {}
    @State private var cover: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            // 左侧：当前视频封面
            Button(action: onOpen) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.surfaceElevated)
                    if let cover {
                        Image(uiImage: cover)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: "film")
                            .font(.system(size: 16))
                            .foregroundColor(.textTertiary)
                    }
                }
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)

            // 中间：名称 + 进度条
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(player.title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .foregroundColor(.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.2))
                            Capsule().fill(Color.accent)
                                .frame(width: geo.size.width * player.progress)
                        }
                    }
                    .frame(height: 3)
                }
            }
            .buttonStyle(.plain)

            // 右侧：播放/暂停
            Button {
                player.toggle()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 18))
                    .foregroundColor(.textPrimary)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)

            // 关闭
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.textSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassEffect(.regular.interactive(), in: .capsule)
        .task(id: player.video.id) { await loadCover() }
    }

    private func loadCover() async {
        let video = player.video
        if video.isSource {
            guard let raw = CoverURL.absolute(video.thumbnail, base: video.networkUrl ?? video.path) else { return }
            cover = await RemoteImageService.shared.image(for: raw, referer: video.referer)
        } else if let cached = ThumbnailService.shared.thumbURL(for: video) {
            cover = UIImage(contentsOfFile: cached.path)
        } else {
            await withCheckedContinuation { continuation in
                _ = ThumbnailService.shared.thumbnail(for: video) { url in
                    DispatchQueue.main.async {
                        if let url { cover = UIImage(contentsOfFile: url.path) }
                        continuation.resume()
                    }
                }
            }
        }
    }
}
