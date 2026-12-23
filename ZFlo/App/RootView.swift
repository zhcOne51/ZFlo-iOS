import SwiftUI
import UIKit

struct RootView: View {
    @EnvironmentObject var appState: AppState
    /// 首次进入某个 tab 才挂载，之后常驻（opacity 切换）保留滚动位置；
    /// 避免启动时 5 个页面一起加载缩略图/查库。
    @State private var visitedTabs: Set<Tab> = [.library]

    var body: some View {
        ZStack {
            // 五个 tab 常驻（opacity 切换）：切换不销毁 NavigationStack / ScrollView，
            // 滚动位置与已加载内容都保留。底部导航与搜索按钮由 safeAreaInset 统一承载。
            tabContent
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    bottomArea
                }

            // 搜索是独立全屏页面（不是弹窗）：播放视频时它仍然挂载在下面，
            // 退出播放器后回到搜索页，滚动位置/结果原样保留。
            if appState.isSearchPresented {
                SearchView()
                    .transition(.move(edge: .trailing))
                    .zIndex(10)
            }
        }
        .background(Color.background.ignoresSafeArea())
        .onChange(of: appState.currentTab) { _, tab in
            visitedTabs.insert(tab)
        }
        .animation(.easeInOut(duration: 0.25), value: appState.isSearchPresented)
        .fullScreenCover(isPresented: $appState.isPlayerPresented) {
            if let player = appState.player {
                PlayerView(
                    presentation: player,
                    onMinimize: { appState.minimizePlayer() },
                    onClose: { appState.closePlayer() }
                )
            } else {
                Color.black.ignoresSafeArea()
            }
        }
        .preferredColorScheme(.dark)
    }

    private var tabContent: some View {
        ZStack {
            if shouldMount(.library) {
                tabPage(.library) { LibraryView() }
            }
            if shouldMount(.sources) {
                tabPage(.sources) { SourcesView() }
            }
            if shouldMount(.playlists) {
                tabPage(.playlists) { PlaylistsView() }
            }
            if shouldMount(.favorites) {
                tabPage(.favorites) { FavoritesView() }
            }
            if shouldMount(.stats) {
                tabPage(.stats) { StatsView() }
            }
        }
    }

    /// 当前 tab 立即挂载（避免切换瞬间空白）；访问过的 tab 常驻保留状态
    private func shouldMount(_ tab: Tab) -> Bool {
        visitedTabs.contains(tab) || appState.currentTab == tab
    }

    @ViewBuilder
    private func tabPage<Content: View>(_ tab: Tab, @ViewBuilder content: () -> Content) -> some View {
        let active = appState.currentTab == tab
        content()
            .opacity(active ? 1 : 0)
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
            .zIndex(active ? 1 : 0)
    }

    /// 底部区域：mini 播放条 + 底部导航 + 独立搜索按钮
    private var bottomArea: some View {
        VStack(spacing: 8) {
            if let player = appState.player,
               player.isMiniVisible,
               !appState.isPlayerPresented,
               !player.isClosed {
                MiniPlayerBar(
                    player: player,
                    onOpen: { appState.openPlayer() },
                    onClose: { appState.closePlayer() }
                )
                .padding(.horizontal, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            AppTabBar()
        }
        .padding(.bottom, 6)
        .animation(.easeInOut(duration: 0.22), value: appState.player?.isMiniVisible)
    }
}

// MARK: - 底部导航 + 右下角搜索按钮

struct AppTabBar: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                ForEach(Tab.allCases) { tab in
                    Button {
                        guard appState.currentTab != tab else { return }
                        appState.currentTab = tab
                        UISelectionFeedbackGenerator().selectionChanged()
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 17, weight: .medium))
                                .frame(height: 20)
                            Text(tab.rawValue)
                                .font(.system(size: 10, weight: .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .foregroundColor(appState.currentTab == tab ? .accent : .textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            Capsule()
                                .fill(appState.currentTab == tab ? Color.white.opacity(0.12) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tab.rawValue)
                    .accessibilityAddTraits(appState.currentTab == tab ? [.isSelected] : [])
                }
            }
            .padding(.horizontal, 6)
            .glassEffect(.regular, in: .capsule)

            // 独立搜索按钮：固定在屏幕右下角，与底部导航栏同一水平线
            Button {
                appState.openSearch()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 52, height: 52)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("搜索")
        }
        .padding(.horizontal, 12)
    }
}

// MARK: - mini 播放条（液态玻璃胶囊）：封面 + 名称 + 进度 + 播放键 + 关闭

struct MiniPlayerBar: View {
    @ObservedObject var player: PlayerPresentation
    var onOpen: () -> Void = {}
    var onClose: () -> Void = {}

    var body: some View {
        HStack(spacing: 12) {
            // 左侧：当前视频封面
            Button(action: onOpen) {
                VideoThumbnail(video: player.currentVideo, iconSize: 16)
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
                                .frame(width: geo.size.width * min(1, max(0, player.progress)))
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
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            // 关闭
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.textSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭播放")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}
