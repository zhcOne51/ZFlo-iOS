import SwiftUI
import UIKit

extension Notification.Name {
    static let zfloPlayerWindowVisibilityChanged = Notification.Name("zfloPlayerWindowVisibilityChanged")
}

/// 全屏播放器独立窗口容器
/// 收起（hide）只把窗口 hidden 掉，窗口与 VLC drawable 都不销毁：
/// 因此「收起 mini 再展开」「锁屏回来」都是原实例原画面，不会黑屏、不会重新起播，
/// 也不会与 sheet 的关闭动画竞争导致 isPlayerPresented 卡死在 true。
final class PlayerWindowController {
    static let shared = PlayerWindowController()

    private(set) var isVisible = false
    private var window: UIWindow?
    private weak var mainWindow: UIWindow?
    private var hosting: PlayerHostingController?
    private(set) var currentSessionID: UUID?

    private init() {}

    func show(session: PlayerPresentation) {
        guard !session.isClosed else { return }
        ensureWindow(session: session)
        if let scene = window?.windowScene {
            window?.frame = scene.coordinateSpace.bounds
            hosting?.view.frame = window?.bounds ?? .zero
        }
        isVisible = true
        window?.makeKeyAndVisible()
        UIApplication.shared.isIdleTimerDisabled = true
        NotificationCenter.default.post(name: .zfloPlayerWindowVisibilityChanged, object: self)
        session.engine.refreshDrawable()
        hosting?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    func hide() {
        guard window != nil else { return }
        window?.isHidden = true
        isVisible = false
        UIApplication.shared.isIdleTimerDisabled = false
        restoreMainKeyWindow()
        NotificationCenter.default.post(name: .zfloPlayerWindowVisibilityChanged, object: self)
        restorePortraitForMainApp()
    }

    func close() {
        window?.isHidden = true
        isVisible = false
        UIApplication.shared.isIdleTimerDisabled = false
        restoreMainKeyWindow()
        currentSessionID = nil
        hosting = nil
        window = nil
        NotificationCenter.default.post(name: .zfloPlayerWindowVisibilityChanged, object: self)
        restorePortraitForMainApp()
    }

    private func restoreMainKeyWindow() {
        if let mainWindow, !mainWindow.isHidden {
            mainWindow.makeKey()
            return
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            if let w = scene.windows.first(where: { $0 !== window && !$0.isHidden }) {
                mainWindow = w
                w.makeKey()
                return
            }
        }
    }

    func restorePortraitForMainApp() {
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            ws.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
    }

    func setLandscape(_ landscape: Bool) {
        guard let scene = window?.windowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscape : .portrait))
        hosting?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    private func ensureWindow(session: PlayerPresentation) {
        let appState = AppState.shared
        if window == nil {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
            mainWindow = scene.windows.first(where: { !$0.isHidden }) ?? scene.windows.first
            let win = UIWindow(windowScene: scene)
            win.frame = scene.coordinateSpace.bounds
            win.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1)
            win.backgroundColor = .black
            win.isHidden = true
            window = win
        }

        if currentSessionID != session.id || hosting == nil {
            let host = PlayerHostingController(session: session, appState: appState)
            host.view.backgroundColor = .black
            host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.view.frame = window?.bounds ?? .zero
            hosting = host
            window?.rootViewController = host
            currentSessionID = session.id
        }
    }
}

private final class PlayerHostingController: UIHostingController<AnyView> {
    private let session: PlayerPresentation

    init(session: PlayerPresentation, appState: AppState) {
        self.session = session
        let content = PlayerView(
            presentation: session,
            onMinimize: { appState.minimizePlayer() },
            onClose: { appState.closePlayer() }
        )
        .environmentObject(appState)
        .preferredColorScheme(.dark)
        super.init(rootView: AnyView(content))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        .allButUpsideDown
    }

    override var shouldAutorotate: Bool { true }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        session.engine.refreshDrawable()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(orientationChanged),
                                               name: UIDevice.orientationDidChangeNotification,
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(appWillEnterForeground),
                                               name: UIApplication.willEnterForegroundNotification,
                                               object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func orientationChanged() {
        guard PlayerWindowController.shared.isVisible else { return }
        let orientation = UIDevice.current.orientation
        if orientation.isLandscape {
            PlayerWindowController.shared.setLandscape(true)
        } else if orientation.isPortrait {
            PlayerWindowController.shared.setLandscape(false)
        }
    }

    @objc private func appWillEnterForeground() {
        session.engine.refreshDrawable()
    }
}
