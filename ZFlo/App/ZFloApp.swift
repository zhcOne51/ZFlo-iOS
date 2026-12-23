import SwiftUI
import UIKit

@main
struct ZFloApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(appState)
                .preferredColorScheme(.dark)
                .tint(Color.accent)
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // 沙盒目录初始化 + 媒体库目录
        FileSystem.setup()
        // 数据库迁移
        try? Database.shared.migrate()
        // 音频会话：后台播放
        NowPlayingBridge.shared.setupAudioSession()
        return true
    }
}

final class AppState: ObservableObject {
    @Published var currentTab: Tab = .library
    /// 当前播放会话；收起全屏后仍保留，供底部 mini 播放条使用
    @Published var player: PlayerPresentation?
    /// 全屏播放器是否展示中（与 player 分离，才能实现「收起为 mini 而不销毁」）
    @Published var isPlayerPresented = false
    /// 搜索独立页面是否展示中
    @Published var isSearchPresented = false

    /// 统一的播放入口：各页面不再各自 new PlayerPresentation / 拼队列
    func play(video: VideoFile, queue: [VideoFile]) {
        // 同一个视频正在播放（例如从 mini 条或再次点同一项）：直接展开，保留进度
        if let existing = player, !existing.isClosed, existing.currentVideo.id == video.id {
            isPlayerPresented = true
            return
        }
        if let old = player {
            old.close()
        }
        let items = queue.isEmpty ? [video] : queue
        player = PlayerPresentation(video: video, queue: items)
        isPlayerPresented = true
    }

    func play(video: VideoFile, in videos: [VideoFile]) {
        let queue = VideoLibraryService.shared.queueFor(video: video, in: videos)
        play(video: video, queue: queue.isEmpty ? [video] : queue)
    }

    /// 全屏播放器收起到底部 mini 条（继续播放）
    func minimizePlayer() {
        guard let player else { return }
        player.handleMinimize()
        isPlayerPresented = false
    }

    /// 从 mini 条重新展开全屏播放器
    func openPlayer() {
        guard player != nil, !(player?.isClosed ?? true) else { return }
        isPlayerPresented = true
    }

    /// 彻底停止并关闭播放会话
    func closePlayer() {
        guard let current = player else {
            isPlayerPresented = false
            return
        }
        current.close()
        isPlayerPresented = false
        // 等 fullScreenCover 收起动画完成后再释放，避免收起过程中内容变成空视图
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            if self?.player === current {
                self?.player = nil
            }
        }
    }

    func openSearch() {
        isSearchPresented = true
    }

    func closeSearch() {
        isSearchPresented = false
    }
}

enum Tab: String, CaseIterable, Identifiable {
    case library = "媒体库"
    case sources = "片源"
    case playlists = "列表"
    case favorites = "收藏"
    case stats = "统计"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .library: return "play.rectangle.on.rectangle"
        case .sources: return "antenna.radiowaves.left.and.right"
        case .playlists: return "list.bullet.rectangle"
        case .favorites: return "star"
        case .stats: return "chart.bar"
        }
    }
}
