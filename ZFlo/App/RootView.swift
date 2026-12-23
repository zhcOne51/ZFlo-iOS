import SwiftUI
import UIKit

struct RootView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        TabView(selection: $appState.currentTab) {
            Tab("媒体库", systemImage: "play.rectangle.on.rectangle", value: AppTab.library) {
                LibraryView()
            }
            Tab("片源", systemImage: "antenna.radiowaves.left.and.right", value: AppTab.sources) {
                SourcesView()
            }
            Tab("列表", systemImage: "list.bullet.rectangle", value: AppTab.playlists) {
                PlaylistsView()
            }
            Tab("收藏", systemImage: "star", value: AppTab.favorites) {
                FavoritesView()
            }
            Tab("统计", systemImage: "chart.bar", value: AppTab.stats) {
                StatsView()
            }

            // 右下角独立搜索按钮：系统 role: .search 自动放在底栏右侧独立胶囊位，
            // 与 .searchable 搜索框联动（重复点击右下角搜索圆钮系统也会自动聚焦输入框）
            Tab(value: AppTab.search, role: .search) {
                SearchView()
            } label: {
                Label("搜索", systemImage: "magnifyingglass")
            }
        }
        .tint(Color.accent)
        .onChange(of: appState.currentTab) { oldTab, newTab in
            if newTab == .search, oldTab != .search {
                appState.previousTab = oldTab
            }
        }
        .tabViewBottomAccessory {
            if let player = appState.player,
               player.isMiniVisible,
               !appState.isPlayerPresented,
               !player.isClosed {
                MiniPlayerBar(player: player, appState: appState)
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - mini 播放条（放在原生 tabViewBottomAccessory 中）

struct MiniPlayerBar: View {
    @ObservedObject var player: PlayerPresentation
    var appState: AppState
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        if placement == .inline {
            HStack(spacing: 4) {
                Button {
                    appState.openPlayer()
                } label: {
                    Text(player.title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .foregroundColor(.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    player.toggle()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.textPrimary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    appState.closePlayer()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.textSecondary)
                        .frame(width: 44, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } else {
            HStack(spacing: 8) {
                Button {
                    appState.openPlayer()
                } label: {
                    HStack(spacing: 12) {
                        VideoThumbnail(video: player.currentVideo, iconSize: 16)
                            .frame(width: 40, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                        VStack(alignment: .leading, spacing: 5) {
                            Text(player.title)
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                                .foregroundColor(.textPrimary)
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.white.opacity(0.2))
                                    Capsule().fill(Color.accent)
                                        .frame(width: geo.size.width * min(1, max(0, player.progress)))
                                }
                            }
                            .frame(height: 3)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 2)

                Button {
                    player.toggle()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundColor(.textPrimary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                Button {
                    appState.closePlayer()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭播放")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        }
    }
}
