import SwiftUI
import UIKit

struct RootView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        TabView(selection: $appState.currentTab) {
            Tab("媒体库", systemImage: "play.rectangle.on.rectangle", value: Tab.library) {
                LibraryView()
            }
            Tab("片源", systemImage: "antenna.radiowaves.left.and.right", value: Tab.sources) {
                SourcesView()
            }
            Tab("列表", systemImage: "list.bullet.rectangle", value: Tab.playlists) {
                PlaylistsView()
            }
            Tab("收藏", systemImage: "star", value: Tab.favorites) {
                FavoritesView()
            }
            Tab("统计", systemImage: "chart.bar", value: Tab.stats) {
                StatsView()
            }

            // 搜索按钮：右下角独立的玻璃圆形按钮，与底部导航栏同一水平线。
            // role: .search 由系统自动放在最右侧独立胶囊位。
            Tab("搜索", systemImage: "magnifyingglass", value: Tab.search, role: .search) {
                SearchPageView()
            }
        }
        .tint(Color.accent)
        .onChange(of: appState.currentTab) { oldTab, newTab in
            // 记录上一个非搜索 Tab，供搜索页左上角「返回」使用
            if newTab != .search, oldTab != .search {
                appState.previousTab = oldTab
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .zfloRequestCloseMiniPlayer)) { note in
            guard let session = note.object as? PlayerPresentation, appState.player === session else { return }
            appState.closePlayer()
        }
        .tabViewBottomAccessory {
            if let player = appState.player,
               player.isMiniVisible,
               !appState.isPlayerPresented,
               !player.isClosed {
                MiniPlayerBar(player: player)
            }
        }
        .fullScreenCover(isPresented: $appState.isPlayerPresented) {
            if let player = appState.player {
                PlayerView(
                    presentation: player,
                    onMinimize: { appState.minimizePlayer() },
                    onClose: { appState.closePlayer() }
                )
                // 新会话强制重建 PlayerView：确保 onAppear 触发 startPlayback，且手势/进度条本地状态清零
                .id(player.id)
            } else {
                Color.black.ignoresSafeArea()
            }
        }
        .preferredColorScheme(.dark)
    }
}

/// 独立搜索 Tab 的页面：真正的全屏搜索页（自带返回/切换其他 Tab），不是弹窗。
/// 点结果播放视频时只是弹出全屏播放器盖在上面，搜索页本身不销毁 → 退出播放器后滚动位置原样保留。
struct SearchPageView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        SearchView {
            // 搜索页「返回」：回到上一个 Tab（默认媒体库）
            if appState.previousTab != .search {
                appState.currentTab = appState.previousTab
            } else {
                appState.currentTab = .library
            }
        }
    }
}

// MARK: - mini 播放条（放在原生 tabViewBottomAccessory 中，自动融入底部玻璃栏上方）

struct MiniPlayerBar: View {
    @ObservedObject var player: PlayerPresentation
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        if placement == .inline {
            // 底栏折叠时横排在胶囊内：名称 + 播放/暂停 + 关闭
            HStack(spacing: 10) {
                Button {
                    appState.openPlayerIfNeeded(player)
                } label: {
                    Text(player.title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .foregroundColor(.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)

                Button {
                    player.toggle()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.textPrimary)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    player.closeSession()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.textSecondary)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
        } else {
            HStack(spacing: 12) {
                // 左侧整块（封面 + 标题 + 进度）点击展开全屏
                Button {
                    appState.openPlayerIfNeeded(player)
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

                // 播放 / 暂停：独立按钮，不套 interactive 玻璃
                Button {
                    player.toggle()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundColor(.textPrimary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                // 关闭：独立按钮
                Button {
                    player.closeSession()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.textSecondary)
                        .frame(width: 34, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭播放")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
    }
}

private extension PlayerPresentation {
    /// mini 条关闭：停止并通知 RootView / AppState 释放会话
    func closeSession() {
        NotificationCenter.default.post(name: .zfloRequestCloseMiniPlayer, object: self)
        close()
    }
}

extension Notification.Name {
    static let zfloRequestCloseMiniPlayer = Notification.Name("zfloRequestCloseMiniPlayer")
}

private extension AppState {
    func openPlayerIfNeeded(_ session: PlayerPresentation) {
        guard !session.isClosed else { return }
        if player !== session { player = session }
        isPlayerPresented = true
    }

    var previousTab: Tab {
        get { UserDefaults.standard.string(forKey: "zflo.previousTab").flatMap { Tab(rawValue: $0) } ?? .library }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "zflo.previousTab") }
    }
}
