import SwiftUI
import UIKit

/// 根视图：常驻 5 个主 Tab（opacity 切换保留滚动位置与状态）+ 自定义液态玻璃底栏。
/// 为什么不用原生 TabView + role:.search：
/// iOS 26 在普通 Tab 超过 4 个时会启用「更多 •••」胶囊，把「统计」和搜索都吞进「更多」列表，
/// 导致右下角没有独立搜索圆钮、统计页从「更多」push 出来多出一层 NavigationStack（出现两个返回圆钮）。
/// 自定义底栏把 5 个 Tab 平铺在左侧胶囊、独立放大镜圆钮放在右下角同一水平线，彻底消除「更多」与双层导航栏。
struct RootView: View {
    @EnvironmentObject var appState: AppState
    @State private var visitedTabs: Set<AppTab> = [.library]

    private let mainTabs: [AppTab] = [.library, .sources, .playlists, .favorites, .stats]

    var body: some View {
        ZStack {
            tabContent

            // 搜索页与 5 个主 Tab 共享同一底部 safeAreaInset：底部导航栏与 mini 播放条始终完整可见、零遮挡。
            // 退出搜索只需切回 previousTab，搜索词/结果/滚动位置全部保留。
            if visitedTabs.contains(.search) || appState.currentTab == .search {
                SearchView()
                    .opacity(appState.currentTab == .search ? 1 : 0)
                    .allowsHitTesting(appState.currentTab == .search)
                    .accessibilityHidden(appState.currentTab != .search)
                    .zIndex(5)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomArea
        }
        .background(Color.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onChange(of: appState.currentTab) { _, newTab in
            visitedTabs.insert(newTab)
        }
        .ignoresSafeArea(.keyboard)
        .simultaneousGesture(tabSwipeGesture)
    }

    /// 左右轻扫切换主 Tab（保留原生 TabView 的滑动手感；仅在横向位移明确主导时触发，不与列表/横滑 chips 冲突）
    private var tabSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 40)
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > 70, abs(dx) > abs(dy) * 2.5 else { return }
                let currentIndex = mainTabs.firstIndex(of: appState.currentTab)
                if appState.currentTab == .search {
                    guard dx < 0 else { return }
                    if let prevIndex = mainTabs.firstIndex(of: appState.previousTab), prevIndex < mainTabs.count - 1 {
                        appState.currentTab = mainTabs[prevIndex + 1]
                    } else {
                        appState.closeSearch()
                    }
                    return
                }
                guard let index = currentIndex else { return }
                if dx < 0, index < mainTabs.count - 1 {
                    appState.currentTab = mainTabs[index + 1]
                } else if dx > 0, index > 0 {
                    appState.currentTab = mainTabs[index - 1]
                } else if dx > 0, appState.currentTab != .search {
                    // 在第一个 Tab 右滑不回退到搜索
                    return
                }
            }
    }

    private var tabContent: some View {
        ZStack {
            if visitedTabs.contains(.library) {
                tabPage(.library) { LibraryView() }
            }
            if visitedTabs.contains(.sources) {
                tabPage(.sources) { SourcesView() }
            }
            if visitedTabs.contains(.playlists) {
                tabPage(.playlists) { PlaylistsView() }
            }
            if visitedTabs.contains(.favorites) {
                tabPage(.favorites) { FavoritesView() }
            }
            if visitedTabs.contains(.stats) {
                tabPage(.stats) { StatsView() }
            }
        }
    }

    @ViewBuilder
    private func tabPage<Content: View>(_ tab: AppTab, @ViewBuilder content: () -> Content) -> some View {
        let active = appState.currentTab == tab
        content()
            .opacity(active ? 1 : 0)
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
            .zIndex(active ? 1 : 0)
    }

    /// 底部区域：mini 播放条（如有）+ [5 个 Tab 胶囊 + 独立搜索圆钮] 严格同一水平线
    private var bottomArea: some View {
        VStack(spacing: 8) {
            if let player = appState.player,
               player.isMiniVisible,
               !appState.isPlayerPresented,
               !player.isClosed {
                MiniPlayerBar(player: player, appState: appState)
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            AppBottomBar(mainTabs: mainTabs)
        }
        .padding(.bottom, 6)
        .animation(.easeInOut(duration: 0.22), value: appState.player?.isMiniVisible)
    }
}

// MARK: - 底部导航胶囊 + 右下角独立平行搜索圆钮

struct AppBottomBar: View {
    @EnvironmentObject var appState: AppState
    let mainTabs: [AppTab]

    var body: some View {
        HStack(spacing: 10) {
            // 左侧：5 个主 Tab 平铺在胶囊内
            HStack(spacing: 2) {
                ForEach(mainTabs) { tab in
                    Button {
                        guard appState.currentTab != tab else { return }
                        appState.currentTab = tab
                        UISelectionFeedbackGenerator().selectionChanged()
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 17, weight: .medium))
                                .frame(height: 20)
                            Text(tab.rawValue)
                                .font(.system(size: 10, weight: .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .foregroundColor(appState.currentTab == tab ? .accent : .textSecondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(
                            Capsule()
                                .fill(appState.currentTab == tab ? Color.accent.opacity(0.18) : Color.clear)
                                .padding(.vertical, 4)
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tab.rawValue)
                    .accessibilityAddTraits(appState.currentTab == tab ? [.isSelected] : [])
                }
            }
            .frame(height: 62)
            .padding(.horizontal, 4)
            .glassEffect(.regular, in: .capsule)
            .frame(maxWidth: .infinity)

            // 右侧：屏幕右下角独立圆形玻璃搜索按钮，与左侧底栏胶囊同一 HStack、同高 62pt 严格平行
            Button {
                if appState.currentTab != .search {
                    appState.openSearch()
                } else {
                    NotificationCenter.default.post(name: .zfloFocusSearchInput, object: nil)
                }
                UISelectionFeedbackGenerator().selectionChanged()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(appState.currentTab == .search ? .accent : .white)
                    .frame(width: 62, height: 62)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("搜索")
            .accessibilityAddTraits(appState.currentTab == .search ? [.isSelected] : [])
        }
        .padding(.horizontal, 14)
    }
}

extension Notification.Name {
    static let zfloFocusSearchInput = Notification.Name("zfloFocusSearchInput")
}

// MARK: - mini 播放条（放在自定义底栏上方，液态玻璃胶囊）

struct MiniPlayerBar: View {
    @ObservedObject var player: PlayerPresentation
    var appState: AppState

    var body: some View {
        HStack(spacing: 10) {
            Button {
                appState.openPlayer()
            } label: {
                HStack(spacing: 10) {
                    VideoThumbnail(video: player.currentVideo, iconSize: 16)
                        .frame(width: 40, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 8))

                    VStack(alignment: .leading, spacing: 4) {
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
            .layoutPriority(1)

            Spacer(minLength: 2)

            Button {
                player.toggle()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.textPrimary)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            Button {
                appState.closePlayer()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.textSecondary)
                    .frame(width: 36, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭播放")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
    }
}
