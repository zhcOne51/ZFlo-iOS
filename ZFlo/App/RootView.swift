import SwiftUI
import UIKit

struct RootView: View {
    @EnvironmentObject var appState: AppState
    @State private var showFullPlayer = false

    var body: some View {
        ZStack(alignment: .bottom) {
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

            // 底部 mini 播放条（全屏播放器收起后继续播放）
            if let player = appState.player, !showFullPlayer {
                MiniPlayerHost(player: player, showFullPlayer: $showFullPlayer)
                    .padding(.bottom, 49)
                    .transition(.move(edge: .bottom))
            }
        }
        // 用 item 驱动：切到下一集（appState.player 不变）不会把播放器顶掉重开；
        // 新起一次播放（player 变为新实例）才自动展开全屏。
        .fullScreenCover(item: $appState.player, onDismiss: {
            showFullPlayer = false
        }) { player in
            PlayerView(presentation: player, onClose: { appState.player = nil })
        }
        .preferredColorScheme(.dark)
    }
}

struct MiniPlayerHost: View {
    @ObservedObject var player: PlayerPresentation
    @EnvironmentObject var appState: AppState
    @Binding var showFullPlayer: Bool

    var body: some View {
        if player.isMiniVisible {
            MiniPlayerBar(
                player: player,
                onOpen: {
                    // 重新展开同一个会话：驱动 fullScreenCover(item:) 再次上屏，
                    // startPlayback 里 hasStarted 已就位，不会重新起播。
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
        }
    }
}

struct MiniPlayerBar: View {
    @ObservedObject var player: PlayerPresentation
    var onOpen: () -> Void = {}
    var onClose: () -> Void = {}

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.accent.opacity(0.35))
                        .frame(width: 34, height: 46)
                        .overlay(Image(systemName: "play.fill").font(.caption))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(player.title)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .foregroundColor(.textPrimary)
                        ProgressView(value: player.progress)
                            .tint(Color.accent)
                    }
                }
            }
            .buttonStyle(.plain)

            Button {
                player.toggle()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
            }
            .buttonStyle(.plain)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.textSecondary)
                    .padding(6)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 20))
        .padding(.horizontal, 12)
    }
}
