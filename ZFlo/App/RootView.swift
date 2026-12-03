import SwiftUI
import UIKit

struct RootView: View {
    @EnvironmentObject var appState: AppState
    @State private var tab: Tab = .library

    init() {
        // 液态玻璃风格：TabBar / NavigationBar 半透明毛玻璃
        let tabAppearance = UITabBarAppearance()
        tabAppearance.configureWithTransparentBackground()
        tabAppearance.backgroundEffect = UIBlurEffect(style: .systemUltraThinMaterialDark)
        tabAppearance.backgroundColor = UIColor(white: 0.06, alpha: 0.35)
        UITabBar.appearance().standardAppearance = tabAppearance
        UITabBar.appearance().scrollEdgeAppearance = tabAppearance

        let navAppearance = UINavigationBarAppearance()
        navAppearance.configureWithTransparentBackground()
        navAppearance.backgroundEffect = UIBlurEffect(style: .systemUltraThinMaterialDark)
        navAppearance.titleTextAttributes = [.foregroundColor: UIColor.white]
        navAppearance.largeTitleTextAttributes = [.foregroundColor: UIColor.white]
        UINavigationBar.appearance().standardAppearance = navAppearance
        UINavigationBar.appearance().scrollEdgeAppearance = navAppearance
        UINavigationBar.appearance().compactAppearance = navAppearance
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $tab) {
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

            // 底部 mini 播放条（正在播放时）
            if let player = appState.player, player.isMiniVisible {
                MiniPlayerBar(player: player)
                    .padding(.bottom, 49)
                    .transition(.move(edge: .bottom))
            }
        }
        .fullScreenCover(item: $appState.player, content: { player in
            PlayerView(presentation: player)
        })
        .preferredColorScheme(.dark)
        .onChange(of: appState.currentTab) { newTab in
            tab = newTab
        }
    }
}

struct MiniPlayerBar: View {
    @ObservedObject var player: PlayerPresentation

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.accent.opacity(0.35))
                .frame(width: 34, height: 46)
                .overlay(Image(systemName: "play.fill").font(.caption))
            VStack(alignment: .leading, spacing: 2) {
                Text(player.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                ProgressView(value: player.progress)
                    .tint(Color.accent)
            }
            Button {
                player.toggle()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 12)
    }
}
