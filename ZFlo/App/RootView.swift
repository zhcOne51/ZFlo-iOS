import SwiftUI
import UIKit

/// 根视图：原生 iOS 26 液态玻璃 TabView。
/// 仅放 4 个普通 Tab（媒体库/片源/列表/收藏）+ 原生 role: .search 搜索 Tab：
/// 普通 Tab ≤ 4 时系统不启用「更多」胶囊，role:.search 渲染为右下角独立、与底栏胶囊平行的圆形玻璃搜索钮。
/// 统计页收在媒体库右上角按钮（独立弹窗打开，避免普通 Tab 超 4 个触发「更多」）。
struct RootView: View {
    @EnvironmentObject var appState: AppState

    private let swipeTabs: [AppTab] = [.library, .sources, .playlists, .favorites]

    private var showMiniPlayer: Bool {
        guard let player = appState.player else { return false }
        return player.isMiniVisible && !appState.isPlayerPresented && !player.isClosed
    }

    var body: some View {
        Group {
            if #available(iOS 26.1, *) {
                mainTabView
                    .tabViewBottomAccessory(isEnabled: showMiniPlayer) {
                        miniPlayerAccessory
                    }
            } else {
                mainTabView
                    .tabViewBottomAccessory {
                        miniPlayerAccessory
                    }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Color.accent)
        // 原生液态玻璃 TabView + 横滑手势切 Tab（严格横向滑动才触发，不影响列表上下滚）
        .simultaneousGesture(tabSwipeGesture)
    }

    private var mainTabView: some View {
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

            // 搜索：原生 role:.search 独立右下角平行圆钮；点击切到搜索 Tab 并由 SearchView 自动聚焦输入框
            Tab(value: AppTab.search, role: .search) {
                SearchView()
            }
        }
        .onChange(of: appState.currentTab) { oldTab, newTab in
            if newTab == .search, oldTab != .search {
                appState.previousTab = oldTab
            }
        }
    }

    /// 左右滑动切换底部标签：横位移 > 80pt 且是纵向位移的 3 倍以上才切页，避免抢列表滚动和横滑 chips
    private var tabSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 30)
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > 80, abs(dx) > abs(dy) * 3 else { return }
                if appState.currentTab == .search {
                    guard dx < 0 else { return }
                    appState.closeSearch()
                    return
                }
                guard let idx = swipeTabs.firstIndex(of: appState.currentTab) else { return }
                if dx < 0, idx < swipeTabs.count - 1 {
                    appState.currentTab = swipeTabs[idx + 1]
                } else if dx > 0, idx > 0 {
                    appState.currentTab = swipeTabs[idx - 1]
                }
            }
    }

    @ViewBuilder
    private var miniPlayerAccessory: some View {
        if let player = appState.player,
           player.isMiniVisible,
           !appState.isPlayerPresented,
           !player.isClosed {
            MiniPlayerBar(player: player, appState: appState)
        }
    }
}

// MARK: - mini 播放条（原生 tabViewBottomAccessory 中）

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
