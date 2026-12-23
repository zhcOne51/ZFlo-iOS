import SwiftUI
import UIKit

extension Notification.Name {
    static let zfloPlayerWindowVisibilityChanged = Notification.Name("zfloPlayerWindowVisibilityChanged")
}

/// 全屏播放器独立窗口容器
/// 关键设计：收起（hide）只把窗口 hidden 掉，窗口与 VLC drawable 都不销毁，
/// 因此「收起 mini 再展开」「锁屏回来」都是原实例原画面，不会黑屏、不会重新起播，
/// 也不会与 sheet 的关闭动画竞争导致 isPlayerPresented 卡死在 true。
final class PlayerWindowController {
    static let shared = PlayerWindowController()

    private(set) var isVisible = false
    private var window: UIWindow?
    private var hosting: UIHostingController<PlayerWindowContent>?
    private(set) var currentSessionID: UUID?

    private init() {}

    func show(session: PlayerPresentation) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !session.isClosed else { return }
        ensureWindow(session: session)
        // 先让主窗口恢复竖屏几何（若之前全屏播放器转过横屏，AppDelegate 已限制主界面竖屏）
        window?.isHidden = false
        isVisible = true
        NotificationCenter.default.post(name: .zfloPlayerWindowVisibilityChanged, object: self)
        // 同步状态栏与方向
        hosting?.setNeedsUpdateOfSupportedInterfaceOrientations()
        UIViewController.attemptRotationToDeviceOrientation()
    }

    func hide() {
        guard window != nil else { return }
        window?.isHidden = true
        isVisible = false
        NotificationCenter.default.post(name: .zfloPlayerWindowVisibilityChanged, object: self)
        // 回到竖屏主界面
        restorePortraitForMainApp()
    }

    func close() {
        window?.isHidden = true
        isVisible = false
        currentSessionID = nil
        hosting = nil
        window = nil
        NotificationCenter.default.post(name: .zfloPlayerWindowVisibilityChanged, object: self)
        restorePortraitForMainApp()
    }

    /// 让主界面恢复竖屏（请求 scene 的几何更新）
    func restorePortraitForMainApp() {
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            ws.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
        UIViewController.attemptRotationToDeviceOrientation()
    }

    /// 播放器内切换横竖屏
    func setLandscape(_ landscape: Bool) {
        guard let scene = window?.windowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscape : .portrait))
        hosting?.setNeedsUpdateOfSupportedInterfaceOrientations()
        UIViewController.attemptRotationToDeviceOrientation()
    }

    private func ensureWindow(session: PlayerPresentation) {
        let appState = AppState.shared
        if window == nil {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
            let win = UIWindow(windowScene: scene)
            win.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1)
            win.backgroundColor = .black
            win.isHidden = true
            window = win
        }

        if currentSessionID != session.id || hosting == nil {
            let root = PlayerWindowContent(session: session)
                .environmentObject(appState)
                .preferredColorScheme(.dark)
            if let host = hosting {
                host.rootView = root
            } else {
                let host = PlayerHostingController(rootView: root)
                host.view.backgroundColor = .black
                hosting = host
                window?.rootViewController = host
            }
            currentSessionID = session.id
        }
        hosting?.view.frame = window?.bounds ?? UIScreen.main.bounds
    }
}

private final class PlayerHostingController<Content: View>: UIHostingController<Content> {
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        .allButUpsideDown
    }

    override var shouldAutorotate: Bool { true }

    override var prefersStatusBarHidden: Bool { false }
}

/// 播放器窗口根视图：跟随设备物理方向切换横竖屏
struct PlayerWindowContent: View {
    let session: PlayerPresentation

    var body: some View {
        PlayerView(
            presentation: session,
            onMinimize: { AppState.shared.minimizePlayer() },
            onClose: { AppState.shared.closePlayer() }
        )
        .id(session.id)
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            let orientation = UIDevice.current.orientation
            guard PlayerWindowController.shared.isVisible else { return }
            if orientation.isLandscape {
                PlayerWindowController.shared.setLandscape(true)
            } else if orientation.isPortrait {
                PlayerWindowController.shared.setLandscape(false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            // 回前台时重设 drawable 大小，防止黑屏有声音
            session.engine.refreshDrawable()
        }
    }
}
