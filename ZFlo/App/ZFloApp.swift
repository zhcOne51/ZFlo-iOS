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
                .tint(Color(hex: 0x5AC8FA))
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
    @Published var player: PlayerPresentation?
}

enum Tab: String, CaseIterable {
    case library = "媒体库"
    case sources = "片源"
    case playlists = "列表"
    case favorites = "收藏"
    case stats = "统计"
}
