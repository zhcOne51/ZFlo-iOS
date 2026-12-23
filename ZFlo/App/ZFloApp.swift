import SwiftUI
import UIKit

@main
struct ZFloApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState = AppState.shared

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
        FileSystem.setup()
        try? Database.shared.migrate()
        // 清理旧版误存入 Documents 下的 HLS 预取缓存分片目录与数据库脏记录
        DispatchQueue.global(qos: .utility).async {
            let oldCache = FileSystem.documents.appendingPathComponent("HLSCache", isDirectory: true)
            try? FileManager.default.removeItem(at: oldCache)
            Database.shared.purgeCacheVideoRecords()
        }
        NowPlayingBridge.shared.setupAudioSession()
        return true
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        // 播放器模态展示期间允许横竖屏旋转；收起为 mini 后恢复竖屏锁定
        if PlayerWindowController.shared.isVisible {
            return .allButUpsideDown
        }
        return .portrait
    }
}

final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var currentTab: AppTab = .library {
        didSet {
            if currentTab != .search, oldValue != .search {
                previousTab = currentTab
            }
        }
    }
    /// 当前播放会话；收起全屏后仍保留，供底部 mini 播放条使用
    @Published var player: PlayerPresentation?
    /// 全屏播放器窗口当前是否可见（由 PlayerWindowController 回调驱动，不会被卡死）
    @Published var isPlayerPresented = false
    /// 上一个非搜索 Tab（进入搜索时记录，供搜索页返回使用；内存态即可）
    var previousTab: AppTab = .library
    private var visibilityObserver: NSObjectProtocol?

    init() {
        visibilityObserver = NotificationCenter.default.addObserver(
            forName: .zfloPlayerWindowVisibilityChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.isPlayerPresented = PlayerWindowController.shared.isVisible
        }
    }

    deinit {
        if let visibilityObserver {
            NotificationCenter.default.removeObserver(visibilityObserver)
        }
    }

    // MARK: - 播放会话管理

    func play(video: VideoFile, queue: [VideoFile]) {
        // 同一个视频正在播放：直接展开，保留进度
        if let existing = player, !existing.isClosed, existing.currentVideo.id == video.id {
            isPlayerPresented = true
            PlayerWindowController.shared.show(session: existing)
            return
        }
        if let old = player {
            old.close()
        }
        let items = queue.isEmpty ? [video] : queue
        let session = PlayerPresentation(video: video, queue: items)
        player = session
        isPlayerPresented = true
        PlayerWindowController.shared.show(session: session)
    }

    func play(video: VideoFile, in videos: [VideoFile]) {
        let queue = VideoLibraryService.shared.queueFor(video: video, in: videos)
        play(video: video, queue: queue.isEmpty ? [video] : queue)
    }

    /// 收起为底部 mini 条：只隐藏播放器窗口，继续播放
    func minimizePlayer() {
        guard let session = player, !session.isClosed else { return }
        session.handleMinimize()
        PlayerWindowController.shared.hide()
        isPlayerPresented = false
    }

    /// 从 mini 条重新展开同一个播放器窗口（同一 drawable，不黑屏）
    func openPlayer() {
        guard let session = player, !session.isClosed else { return }
        isPlayerPresented = true
        PlayerWindowController.shared.show(session: session)
    }

    func closePlayer() {
        let current = player
        current?.close()
        isPlayerPresented = false
        player = nil
        PlayerWindowController.shared.close()
    }

    func openSearch() {
        if currentTab != .search {
            previousTab = currentTab
            currentTab = .search
        }
    }

    func closeSearch() {
        let target = previousTab
        currentTab = (target == .search || target == .stats) ? .library : target
    }
}

enum AppTab: String, CaseIterable, Identifiable {
    case library = "媒体库"
    case sources = "片源"
    case playlists = "列表"
    case favorites = "收藏"
    case stats = "统计"
    case search = "搜索"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .library: return "play.rectangle.on.rectangle"
        case .sources: return "antenna.radiowaves.left.and.right"
        case .playlists: return "list.bullet.rectangle"
        case .favorites: return "star"
        case .stats: return "chart.bar"
        case .search: return "magnifyingglass"
        }
    }
}
