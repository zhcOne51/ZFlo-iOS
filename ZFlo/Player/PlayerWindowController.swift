import SwiftUI
import UIKit

extension Notification.Name {
    static let zfloPlayerWindowVisibilityChanged = Notification.Name("zfloPlayerWindowVisibilityChanged")
    static let zfloFullscreenModeChanged = Notification.Name("zfloFullscreenModeChanged")
}

/// 全屏锁定方向模式：
/// - autoRotate：普通模式（跟随手机方向旋转，不隐藏控制栏之外的东西）
/// - portrait：竖屏全屏（强制竖屏铺满 + 隐藏状态栏）
/// - landscape：横屏全屏（强制横屏铺满 + 隐藏状态栏）
enum PlayerFullscreenMode {
    case autoRotate
    case portrait
    case landscape

    var isFullscreen: Bool { self != .autoRotate }
}

/// 承载容器：包住播放器 UIHostingController 的 view。
/// 当强制横屏/竖屏全屏时，直接旋转该容器的 transform 并交换宽高，让内部播放器拿到真实的横屏/竖屏尺寸进行布局。
/// 相比 requestGeometryUpdate 请求系统旋转（在独立 UIWindow 上经常被系统忽略静默无效），
/// 手动 transform 100% 立即生效，且内部 view 的 frame 就是真实横/竖屏宽高，按钮与安全区不会错位。
private final class PlayerRotationContainerView: UIView {
    var rotationAngle: CGFloat = 0
    var targetWidth: CGFloat = 0
    var targetHeight: CGFloat = 0
    var fixedInsets: UIEdgeInsets = UIEdgeInsets(top: 44, left: 0, bottom: 0, right: 0) {
        didSet {
            if oldValue != fixedInsets {
                for sub in subviews { sub.setNeedsLayout() }
            }
        }
    }
    override var safeAreaInsets: UIEdgeInsets { fixedInsets }

    func applyGeometry() {
        guard let superview else { return }
        let sw = superview.bounds.width
        let sh = superview.bounds.height
        guard sw > 0, sh > 0 else { return }
        let rad = rotationAngle
        let c = abs(cos(rad))
        let s = abs(sin(rad))
        // 旋转后视觉外接矩形宽高 = sw*cos + sh*sin（按交换后目标尺寸计算）
        let w = targetWidth > 0 ? targetWidth : (c * sw + s * sh)
        let h = targetHeight > 0 ? targetHeight : (s * sw + c * sh)
        // 先设旋转再设 bounds 与 center，确保 frame 不受角度插值影响
        transform = CGAffineTransform(rotationAngle: rad)
        bounds = CGRect(x: 0, y: 0, width: w, height: h)
        center = CGPoint(x: sw / 2, y: sh / 2)
        for sub in subviews {
            sub.frame = CGRect(x: 0, y: 0, width: w, height: h)
            sub.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }
    }
}

final class PlayerWindowController {
    static let shared = PlayerWindowController()

    private(set) var isVisible = false
    private var window: UIWindow?
    private weak var mainWindow: UIWindow?
    private var rotationContainer: PlayerRotationContainerView?
    private var hosting: PlayerHostingController?
    private(set) var currentSessionID: UUID?

    private var lockedAngle: CGFloat = 0 // 强制旋转角度（0 = 竖屏，±pi/2 = 横屏）

    var fullscreenMode: PlayerFullscreenMode = .autoRotate {
        didSet {
            guard oldValue != fullscreenMode else { return }
            applyFullscreenLayout(animated: true)
            NotificationCenter.default.post(name: .zfloFullscreenModeChanged, object: self)
        }
    }

    private init() {}

    func show(session: PlayerPresentation) {
        guard !session.isClosed else { return }
        ensureWindow(session: session)
        if let scene = window?.windowScene {
            window?.frame = scene.coordinateSpace.bounds
        }
        isVisible = true
        window?.makeKeyAndVisible()
        UIApplication.shared.isIdleTimerDisabled = true
        applyFullscreenLayout(animated: false)
        NotificationCenter.default.post(name: .zfloPlayerWindowVisibilityChanged, object: self)
        session.engine.refreshDrawable()
        hosting?.setNeedsStatusBarAppearanceUpdate()
    }

    func hide() {
        guard window != nil else { return }
        fullscreenMode = .autoRotate
        window?.isHidden = true
        isVisible = false
        UIApplication.shared.isIdleTimerDisabled = false
        restoreMainKeyWindow()
        NotificationCenter.default.post(name: .zfloPlayerWindowVisibilityChanged, object: self)
        restorePortraitForMainApp()
    }

    func close() {
        fullscreenMode = .autoRotate
        window?.isHidden = true
        isVisible = false
        UIApplication.shared.isIdleTimerDisabled = false
        restoreMainKeyWindow()
        currentSessionID = nil
        hosting = nil
        window = nil
        rotationContainer = nil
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
        lockedAngle = 0
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            ws.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
    }

    /// 核心布局：根据 fullscreenMode 决定容器旋转角度与尺寸
    private func applyFullscreenLayout(animated: Bool) {
        guard let window, let container = rotationContainer, let hosting else { return }

        let screenBounds = window.windowScene?.coordinateSpace.bounds ?? UIScreen.main.bounds
        window.frame = screenBounds
        container.superview?.bounds = CGRect(origin: .zero, size: screenBounds.size)

        switch fullscreenMode {
        case .autoRotate:
            // 普通模式：尝试请求系统按当前允许方向旋转（保持原生方向响应），容器角度归零
            lockedAngle = 0
            hosting.supportedOrientations = .allButUpsideDown
            hosting.shouldRotate = true
            hosting.setNeedsUpdateOfSupportedInterfaceOrientations()
            runLayoutChange(animated: animated) {
                container.rotationAngle = 0
                container.targetWidth = screenBounds.width
                container.targetHeight = screenBounds.height
                container.applyGeometry()
            }
            // 同时尝试让系统在 autoRotate 下切到设备当前方向
            if let scene = window.windowScene {
                let isDeviceLandscape = UIDevice.current.orientation.isLandscape
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: isDeviceLandscape ? .landscape : .portrait))
            }
            container.fixedInsets = UIEdgeInsets(top: 44, left: 0, bottom: 0, right: 0)
            hosting.setNeedsStatusBarAppearanceUpdate()
            setNeedsStatusBarHidden(true)

        case .portrait:
            hosting.supportedOrientations = .portrait
            hosting.shouldRotate = false
            hosting.setNeedsUpdateOfSupportedInterfaceOrientations()
            lockedAngle = 0
            runLayoutChange(animated: animated) {
                container.rotationAngle = 0
                container.targetWidth = screenBounds.width
                container.targetHeight = screenBounds.height
                container.applyGeometry()
            }
            container.fixedInsets = UIEdgeInsets(top: 40, left: 0, bottom: 0, right: 0)
            setNeedsStatusBarHidden(true)

        case .landscape:
            hosting.supportedOrientations = .landscape
            hosting.shouldRotate = false
            hosting.setNeedsUpdateOfSupportedInterfaceOrientations()
            // 根据当前容器已旋转的方向决定 +pi/2 还是 -pi/2（保持方向切换最短路径）
            let currentRad = container.rotationAngle
            let targetRad: CGFloat = currentRad < 0 ? -.pi / 2 : .pi / 2
            // 按手机握持方向决定横屏旋转角度：设备摄像头/顶部朝左 (landscapeLeft) 时内容顶部也应转到左侧 (-pi/2)
            let dev = UIDevice.current.orientation
            let signedAngle: CGFloat
            if dev == .landscapeLeft { signedAngle = -.pi / 2 }
            else if dev == .landscapeRight { signedAngle = .pi / 2 }
            else { signedAngle = targetRad }
            _ = lockedAngle
            container.fixedInsets = UIEdgeInsets(top: 0, left: 48, bottom: 0, right: 48)
            let actualTargetRad = signedAngle
            lockedAngle = actualTargetRad
            // 宽高互换：容器旋转 90 度后占据整个屏幕，内容宽高分别是屏幕高、屏幕宽
            runLayoutChange(animated: animated) {
                container.rotationAngle = actualTargetRad
                container.targetWidth = screenBounds.height
                container.targetHeight = screenBounds.width
                container.applyGeometry()
            }
            setNeedsStatusBarHidden(true)
        }
        // 兜底刷新 window 尺寸与 VLC drawable 尺寸
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.isVisible else { return }
            self.window?.frame = screenBounds
            if self.fullscreenMode != .autoRotate {
                container.superview?.frame = CGRect(origin: .zero, size: screenBounds.size)
            }
            self.refreshVLCViewSize()
            self.hosting?.setNeedsStatusBarAppearanceUpdate()
        }
    }

    private func runLayoutChange(animated: Bool, block: @escaping () -> Void) {
        if animated {
            UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState], animations: block, completion: { _ in
                self.refreshVLCViewSize()
            })
        } else {
            block()
            refreshVLCViewSize()
        }
    }

    private var vlcDrawableSize: CGSize = .zero

    private func refreshVLCViewSize() {
        guard let container = rotationContainer else { return }
        let w = container.bounds.width
        let h = container.bounds.height
        guard w > 0, h > 0 else { return }
        vlcDrawableSize = CGSize(width: w, height: h)
        NotificationCenter.default.post(name: .zfloPlayerDrawableSizeChanged, object: self, userInfo: ["size": vlcDrawableSize])
    }

    private func setNeedsStatusBarHidden(_ hidden: Bool) {
        guard let window else { return }
        // 直接通过 UIWindow 的 rootViewController prefersStatusBarHidden 驱动系统状态栏隐藏
        hosting?.statusBarHidden = hidden
        window.rootViewController?.setNeedsStatusBarAppearanceUpdate()
        if #available(iOS 16.0, *) {
            for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                for w in scene.windows where w.windowScene != nil {
                    w.rootViewController?.setNeedsStatusBarAppearanceUpdate()
                }
            }
        }
    }

    func enterFullscreen(videoSize: CGSize) {
        // 横屏视频 -> 横屏全屏；竖屏视频 -> 竖屏全屏
        let isLandscapeVideo = videoSize.width > 0 && videoSize.height > 0 && videoSize.width >= videoSize.height
        fullscreenMode = isLandscapeVideo ? .landscape : .portrait
    }

    func exitFullscreen() {
        fullscreenMode = .autoRotate
    }

    func setLandscapeFromDevice(_ landscape: Bool) {
        guard fullscreenMode == .autoRotate else { return }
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
        if currentSessionID != session.id || hosting == nil || rotationContainer == nil {
            rebuildWindowHierarchy(appState: appState, session: session)
            currentSessionID = session.id
        }
        applyFullscreenLayout(animated: false)
    }

    private func rebuildWindowHierarchy(appState: AppState, session: PlayerPresentation) {
        guard let win = window else { return }
        let host = PlayerHostingController(session: session, appState: appState)
        host.view.backgroundColor = .black
        let root = PlayerWindowRootController(content: host)
        root.view.backgroundColor = .black
        win.rootViewController = root
        root.view.frame = win.bounds
        root.view.setNeedsLayout()
        root.view.layoutIfNeeded()

        hosting = host
        rotationContainer = root.container
    }
}

extension Notification.Name {
    static let zfloPlayerDrawableSizeChanged = Notification.Name("zfloPlayerDrawableSizeChanged")
}

/// 独立播放器窗口的根控制器：view 不旋转（保持全屏原尺寸），专门负责持有旋转容器和控制状态栏显隐
private final class PlayerWindowRootController: UIViewController {
    let contentController: PlayerHostingController
    let container: PlayerRotationContainerView = PlayerRotationContainerView(frame: .zero)

    init(content: PlayerHostingController) {
        self.contentController = content
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let v = UIView(frame: UIScreen.main.bounds)
        v.backgroundColor = .black
        container.backgroundColor = .black
        v.addSubview(container)
        addChild(contentController)
        contentController.view.backgroundColor = .black
        container.addSubview(contentController.view)
        contentController.didMove(toParent: self)
        view = v
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // 让容器的外层尺寸跟随 root view 的当前屏幕尺寸，旋转角度与目标宽高由 applyGeometry 统一计算
        let b = view.bounds
        if container.rotationAngle != 0 {
            container.targetWidth = b.height
            container.targetHeight = b.width
        } else {
            container.targetWidth = b.width
            container.targetHeight = b.height
        }
        container.applyGeometry()
    }

    override var prefersStatusBarHidden: Bool {
        PlayerWindowController.shared.isVisible
    }

    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

    override var prefersHomeIndicatorAutoHidden: Bool {
        true
    }

    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        PlayerWindowController.shared.fullscreenMode == .autoRotate ? [] : .bottom
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }
    override var shouldAutorotate: Bool { false }
}

private final class PlayerHostingController: UIHostingController<AnyView> {
    private let session: PlayerPresentation
    var supportedOrientations: UIInterfaceOrientationMask = .allButUpsideDown
    var shouldRotate: Bool = true
    var statusBarHidden: Bool = false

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

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { supportedOrientations }
    override var shouldAutorotate: Bool { shouldRotate }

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

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func orientationChanged() {
        guard PlayerWindowController.shared.isVisible, fullscreenModeAllowsDeviceRotate() else { return }
        let orientation = UIDevice.current.orientation
        if orientation.isLandscape {
            PlayerWindowController.shared.setLandscapeFromDevice(true)
        } else if orientation.isPortrait {
            PlayerWindowController.shared.setLandscapeFromDevice(false)
        }
    }

    private func fullscreenModeAllowsDeviceRotate() -> Bool {
        PlayerWindowController.shared.fullscreenMode == .autoRotate
    }

    @objc private func appWillEnterForeground() {
        session.engine.refreshDrawable()
    }
}
