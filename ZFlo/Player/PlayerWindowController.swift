import SwiftUI
import UIKit

extension Notification.Name {
    static let zfloPlayerWindowVisibilityChanged = Notification.Name("zfloPlayerWindowVisibilityChanged")
    static let zfloFullscreenModeChanged = Notification.Name("zfloFullscreenModeChanged")
}

/// 全屏锁定方向模式：
/// - autoRotate：普通播放（跟随手机方向旋转）
/// - portrait：竖屏全屏（锁定竖屏 + 隐藏系统状态栏）
/// - landscape：横屏全屏（锁定横屏 + 隐藏系统状态栏）
enum PlayerFullscreenMode {
    case autoRotate
    case portrait
    case landscape

    var isFullscreen: Bool { self != .autoRotate }
}

/// 全屏播放器管理器：
/// 通过 UIKit 原生 fullScreen 模态视图控制器在主 window 内 present 播放器。
/// 为什么不用独立 UIWindow(windowLevel = normal + 1)：
/// - iOS 只向 .normal 窗口询问 prefersStatusBarHidden，normal+1 的窗口无法真正隐藏系统状态栏（时间/信号/电量）；
/// - 高 windowLevel 窗口也不参与 scene 的原生界面方向旋转，requestGeometryUpdate 经常被静默忽略。
/// 播放器引擎 PlayerPresentation/engine 常驻在 AppState.player 中：
/// 收起（dismiss 模态）只隐藏界面、不销毁引擎与 VLC drawable（复用同一 drawableView 不黑屏、不重播）；
/// 从 mini 条再展开时 present 同一个 session 的 VC 即可无缝继续播放。
final class PlayerWindowController {
    static let shared = PlayerWindowController()

    private(set) var isVisible = false
    private var presentedHost: PlayerFullscreenHostingController?
    private weak var sessionRef: PlayerPresentation?

    private var lockedMode: PlayerFullscreenMode = .autoRotate
    var fullscreenMode: PlayerFullscreenMode {
        get { lockedMode }
        set {
            guard lockedMode != newValue else { return }
            lockedMode = newValue
            applyRotationForCurrentMode(animated: true)
            NotificationCenter.default.post(name: .zfloFullscreenModeChanged, object: self)
        }
    }

    private init() {}

    // MARK: - 展示 / 收起 / 关闭

    private var pendingShowRetries = 0

    func show(session: PlayerPresentation) {
        guard !session.isClosed else { return }
        sessionRef = session

        if let host = presentedHost, isVisible, host.presentingViewController != nil, !host.isBeingDismissed {
            host.session = session
            host.rootView = makeRootView(session: session)
            isVisible = true
            UIApplication.shared.isIdleTimerDisabled = true
            NotificationCenter.default.post(name: .zfloPlayerWindowVisibilityChanged, object: self)
            session.engine.refreshDrawable()
            return
        }

        presentWhenReady(session: session)
    }

    private func presentWhenReady(session: PlayerPresentation) {
        guard !session.isClosed else { return }
        sessionRef = session

        // 若旧播放器模态还在：先无动画 dismiss 再弹新会话
        if let old = presentedHost, old.presentingViewController != nil {
            if old.isBeingDismissed {
                scheduleRetryPresent(session: session, delay: 0.12)
                return
            }
            old.dismiss(animated: false) { [weak self] in
                self?.presentedHost = nil
                self?.presentWhenReady(session: session)
            }
            return
        }

        guard let root = rootPresenter() else {
            scheduleRetryPresent(session: session, delay: 0.15)
            return
        }

        // 找到当前最顶层的已展示视图控制器；若存在非播放器的弹窗（选源 sheet 等）且正在关闭或仍挂在屏幕上，
        // 直接从根视图控制器统一 dismiss 所有弹窗（无动画，立即让位），完成后立刻弹播放器。
        if let top = topMostPresenter(), top !== root {
            root.dismiss(animated: false) { [weak self] in
                self?.doPresentPlayer(session: session)
            }
            scheduleFallbackForcePresent(session: session)
            return
        }

        doPresentPlayer(session: session)
    }

    private func doPresentPlayer(session: PlayerPresentation) {
        guard !session.isClosed else { return }
        if let existing = presentedHost, existing.presentingViewController != nil, !existing.isBeingDismissed {
            return
        }
        guard let presenter = rootPresenter() else { return }

        pendingShowRetries = 0
        let host = PlayerFullscreenHostingController(
            session: session,
            rootView: makeRootView(session: session),
            controllerRef: self
        )
        host.modalPresentationStyle = .fullScreen
        host.modalTransitionStyle = .crossDissolve
        presentedHost = host

        isVisible = true
        lockedMode = .autoRotate
        presenter.present(host, animated: true) { [weak self] in
            guard let self else { return }
            UIApplication.shared.isIdleTimerDisabled = true
            self.applyRotationForCurrentMode(animated: false)
            NotificationCenter.default.post(name: .zfloPlayerWindowVisibilityChanged, object: self)
            session.engine.refreshDrawable()
            host.setNeedsStatusBarAppearanceUpdate()
        }

        // 0.8 秒后自检：若这次 present 被系统吞了（host 不在 window 上），自动重试直到成功
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            if self.presentedHost === host, host.view.window == nil {
                self.presentedHost = nil
                self.presentedHost = nil
                self.presentWhenReady(session: session)
            }
        }
    }

    private func scheduleRetryPresent(session: PlayerPresentation, delay: TimeInterval) {
        pendingShowRetries += 1
        guard pendingShowRetries < 25 else {
            doPresentPlayer(session: session)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.presentWhenReady(session: session)
        }
    }

    private func scheduleFallbackForcePresent(session: PlayerPresentation) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, !session.isClosed else { return }
            if self.presentedHost?.view.window == nil {
                self.doPresentPlayer(session: session)
            }
        }
    }

    private func rootPresenter() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return nil }
        return scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
            ?? scene.windows.first(where: { !$0.isHidden })?.rootViewController
    }

    /// 收起为 mini 播放条：dismiss 模态但不停止播放、不释放会话与 drawable
    func hide() {
        guard let host = presentedHost, host.presentingViewController != nil else {
            isVisible = false
            restoreMainWindowStatusBarAndOrientation()
            NotificationCenter.default.post(name: .zfloPlayerWindowVisibilityChanged, object: self)
            return
        }
        lockedMode = .autoRotate
        isVisible = false
        UIApplication.shared.isIdleTimerDisabled = false
        host.dismiss(animated: true) { [weak self] in
            self?.restoreMainWindowStatusBarAndOrientation()
            self?.presentedHost = nil
            NotificationCenter.default.post(name: .zfloPlayerWindowVisibilityChanged, object: self)
        }
        NotificationCenter.default.post(name: .zfloPlayerWindowVisibilityChanged, object: self)
    }

    /// 彻底关闭播放器：dismiss 模态（引擎由 AppState.closePlayer 释放）
    func close() {
        let host = presentedHost
        lockedMode = .autoRotate
        isVisible = false
        UIApplication.shared.isIdleTimerDisabled = false
        if let host, host.presentingViewController != nil {
            host.dismiss(animated: true) { [weak self] in
                self?.restoreMainWindowStatusBarAndOrientation()
                self?.presentedHost = nil
            }
        } else {
            presentedHost = nil
            restoreMainWindowStatusBarAndOrientation()
        }
        NotificationCenter.default.post(name: .zfloPlayerWindowVisibilityChanged, object: self)
    }

    func enterFullscreen(videoSize: CGSize) {
        let isLandscape = videoSize.width > 0 && videoSize.height > 0 && videoSize.width >= videoSize.height
        fullscreenMode = isLandscape ? .landscape : .portrait
    }

    func exitFullscreen() {
        fullscreenMode = .autoRotate
    }

    func setLandscapeFromDevice(_ landscape: Bool) {
        guard fullscreenMode == .autoRotate, let scene = presentedHost?.view.window?.windowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscape : .portrait))
        presentedHost?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    // MARK: - 原生方向与状态栏

    private func applyRotationForCurrentMode(animated: Bool) {
        guard let host = presentedHost, host.presentingViewController != nil else { return }
        let mask: UIInterfaceOrientationMask
        switch fullscreenMode {
        case .autoRotate: mask = .allButUpsideDown
        case .portrait: mask = .portrait
        case .landscape: mask = .landscape
        }

        host.orientationMask = mask
        host.allowAutorotate = (fullscreenMode == .autoRotate)
        host.setNeedsUpdateOfSupportedInterfaceOrientations()
        host.parent?.setNeedsUpdateOfSupportedInterfaceOrientations()
        host.presentingViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()

        let rotateBlock = {
            if let scene = host.view.window?.windowScene {
                // 注意 requestGeometryUpdate 必须传方向族（.landscape 或 .portrait），不能传单个 .landscapeRight
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
            }
            UIViewController.attemptRotationToDeviceOrientation()
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            self.sessionRef?.engine.refreshDrawable()
            host.setNeedsStatusBarAppearanceUpdate()
        }

        if animated {
            UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState], animations: rotateBlock, completion: { _ in
                self.sessionRef?.engine.refreshDrawable()
            })
        } else {
            rotateBlock()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.isVisible else { return }
            self.sessionRef?.engine.refreshDrawable()
            self.presentedHost?.setNeedsStatusBarAppearanceUpdate()
        }
    }

    private func restoreMainWindowStatusBarAndOrientation() {
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for w in scene.windows where w !== (presentedHost?.view.window) {
                if !w.isHidden {
                    w.rootViewController?.setNeedsStatusBarAppearanceUpdate()
                }
            }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
    }

    private func topMostPresenter() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first,
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
              ?? scene.windows.first(where: { !$0.isHidden })?.rootViewController else { return nil }
        var top = root
        while let presented = top.presentedViewController {
            top = presented
        }
        return top
    }

    private func makeRootView(session: PlayerPresentation) -> AnyView {
        AnyView(
            PlayerView(
                presentation: session,
                onMinimize: { AppState.shared.minimizePlayer() },
                onClose: { AppState.shared.closePlayer() }
            )
            .environmentObject(AppState.shared)
            .preferredColorScheme(.dark)
        )
    }
}

// MARK: - 原生全屏承载 VC（直接负责状态栏隐藏与界面方向）

final class PlayerFullscreenHostingController: UIHostingController<AnyView> {
    var session: PlayerPresentation
    var orientationMask: UIInterfaceOrientationMask = .allButUpsideDown
    var allowAutorotate = true
    weak var controllerRef: PlayerWindowController?

    init(session: PlayerPresentation, rootView: AnyView, controllerRef: PlayerWindowController) {
        self.session = session
        self.controllerRef = controllerRef
        super.init(rootView: rootView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { orientationMask }
    override var shouldAutorotate: Bool { allowAutorotate }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        if orientationMask == .landscape { return .landscapeRight }
        return .portrait
    }

    override var modalPresentationCapturesStatusBarAppearance: Bool {
        get { true }
        set {}
    }

    override var prefersStatusBarHidden: Bool { true }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        controllerRef?.fullscreenMode == .autoRotate ? [] : .bottom
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        modalPresentationCapturesStatusBarAppearance = true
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

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        session.engine.refreshDrawable()
        setNeedsStatusBarAppearanceUpdate()
    }

    @objc private func orientationChanged() {
        guard controllerRef?.fullscreenMode == .autoRotate, isVisibleInWindow else { return }
        let o = UIDevice.current.orientation
        if o.isLandscape {
            controllerRef?.setLandscapeFromDevice(true)
        } else if o.isPortrait {
            controllerRef?.setLandscapeFromDevice(false)
        }
    }

    private var isVisibleInWindow: Bool { viewIfLoaded?.window != nil }

    @objc private func appWillEnterForeground() {
        session.engine.refreshDrawable()
        setNeedsStatusBarAppearanceUpdate()
    }
}
