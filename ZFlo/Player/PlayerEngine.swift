import Foundation
import UIKit
#if canImport(MobileVLCKit)
import MobileVLCKit
#elseif canImport(VLCKit)
import VLCKit
#endif
import Combine

/// VLC 播放器封装：状态机 + 事件桥接 + 稳定的 seek 状态机。
/// 对标 mobile-web/player.js 的 playerController（去掉了局域网会话概念，本地直播）
final class PlayerEngine: NSObject, ObservableObject {
    @Published var isPlaying = false
    @Published var isBuffering = false
    @Published var isEnded = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var errorMessage: String?
    @Published var playbackRate: Float = 1.0
    @Published var volume: Double = PlayerEngine.storedVolume()
    @Published var isMuted = false

    @Published var audioTracks: [(index: Int, name: String)] = []
    @Published var subtitleTracks: [(index: Int, name: String)] = []
    @Published var currentAudioIndex: Int = -1
    @Published var currentSubtitleIndex: Int = -1

    private(set) var mediaPlayer = VLCMediaPlayer()
    private var timeObserver: Timer?
    private var bufferWatchdog: Timer?

    private var hasStartedPlaying = false
    /// 由外部设置的网络缓存覆盖值（走本地并发预取代理时设为 300ms，直连时默认 3000ms）
    var networkCachingOverride: Int? = nil
    /// 用户显式暂停标记：屏蔽 pause() 调用前已派发的迟到 .playing 回调，防止 UI 被回写成播放中
    private var userPaused = false
    /// 新媒体正在打开：期间忽略上一路媒体迟到的 stopped/paused/ended 事件
    private var isStarting = false
    private var pendingStart: Double = 0
    private var pendingSeek: PendingSeek?
    private var lastSaveDate = Date()

    private var currentAspectMode = "auto"
    private var viewSize: CGSize = .zero
    private var appliedFillKey = ""

    private var snapshotCompletion: ((UIImage?) -> Void)?
    private var snapshotPath: String?
    private var snapshotTimeout: DispatchWorkItem?

    /// 播放结束回调（由 PlayerPresentation 注入，用于自动连播）
    var onEnded: (() -> Void)?
    /// 进度保存回调（由 PlayerPresentation 注入）
    var onProgress: ((Double, Double) -> Void)?
    /// seek 发起回调：UI 立即跟手，锁屏进度同步
    var onSeek: ((Double) -> Void)?

    /// 一次 seek 的目标与结算状态。VLC 的 seek 是异步的，`mediaPlayer.time`
    /// 在真正完成前会继续回读旧位置；在「到达目标附近」或超时之前，
    /// 一律以 target 作为显示时间，进度条就不会闪回/来回跳。
    private struct PendingSeek {
        var target: Double
        var from: Double
        var issuedAt: Date
        var retries: Int
    }

    private static let settleTolerance: Double = 0.5
    private static let settleTimeout: TimeInterval = 2.5

    override init() {
        super.init()
        setup()
    }

    deinit {
        timeObserver?.invalidate()
        bufferWatchdog?.invalidate()
        snapshotTimeout?.cancel()
        mediaPlayer.delegate = nil
    }

    private static func storedVolume() -> Double {
        let key = "zflo.playerVolume"
        guard UserDefaults.standard.object(forKey: key) != nil else { return 0.7 }
        return min(1, max(0, UserDefaults.standard.double(forKey: key)))
    }

    private func setup() {
        mediaPlayer.delegate = self
        // 放进 .common 模式：拖动/滚动时默认 RunLoop 模式下的定时器会被暂停
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        timeObserver = timer
    }

    // MARK: - 播放

    /// 播放本地文件或网络 URL；fromStart=true 从头播
    func play(url: URL,
              fromStart: Bool,
              resume: Double = 0,
              referer: String? = nil,
              userAgent: String? = nil) {
        pendingSeekWork?.cancel()
        pendingSeekWork = nil
        isStarting = true
        userPaused = false
        mediaPlayer.stop()
        invalidateWatchdog()
        cancelSnapshot()

        errorMessage = nil
        isPlaying = false
        isEnded = false
        let resumeAt = fromStart ? 0 : max(0, resume)
        // 如果有历史进度，UI 时间直接定位到续播点，避免先显示 00:00 再跳变
        currentTime = resumeAt
        duration = 0
        hasStartedPlaying = false
        pendingSeek = nil
        pendingStart = 0
        lastSaveDate = Date()
        setBuffering(true, delayShow: false) // 首次打开立即显示加载提示

        let media = VLCMedia(url: url)
        // VLCKit 的媒体选项必须带前导冒号，否则会被当成 MRL 附加项而不是 libvlc 选项
        media.addOption(":avcodec-hw=videotoolbox")
        let isNetwork = url.scheme?.hasPrefix("http") == true || url.scheme?.hasPrefix("rtmp") == true
        let isLoopbackProxy = url.host == "127.0.0.1" || url.host == "localhost"
        // 反汇编确认：libvlc network-caching(ms) 就是起播/每次 seek 必须攒满的媒体时长（pts_delay），
        // 调大反而导致每次快进黑屏等 N 秒才出画面！本地预取代理走 400ms，直连 HLS 走 650ms（快速出首帧，后台继续拉分片）。
        let networkCache: Int
        if isLoopbackProxy {
            networkCache = 400
        } else if isNetwork {
            networkCache = 650
        } else {
            networkCache = 300
        }
        media.addOption(":network-caching=\(networkCachingOverride ?? networkCache)")
        media.addOption(":live-caching=\(isLoopbackProxy ? 400 : 600)")
        media.addOption(":rtsp-timeout=10000")
        media.addOption(":http-reconnect=true")
        // 精确 seek：绝不开启 :input-fast-seek（它会停在关键帧导致 6:35 跳成 6:05）；
        // 也不使用 :start-time（libvlc 的 start-time 按 demux 分片起点跳转，同样会提前几十秒开播）。
        // 续播统一在起播后立即执行一次精确 seek（exact=true）校准到目标秒数。
        if !isLoopbackProxy {
            media.addOption(":adaptive-logic=predictive")
        }
        if resumeAt > 0 {
            pendingStart = resumeAt
        }
        if let referer, !referer.isEmpty {
            media.addOption(":http-referrer=\(referer)")
        }
        // 很多采集站/CDN 会拒绝 VLC 默认 UA，统一伪装浏览器
        let ua = (userAgent?.isEmpty == false ? userAgent! : HTTPClient.desktopUserAgent)
        media.addOption(":http-user-agent=\(ua)")

        mediaPlayer.media = media
        mediaPlayer.play()

        // 打开/缓冲超时保护：VLCKit 对 403/网络不可达有时不会进入 error 状态
        let watchdog = Timer(timeInterval: 20, repeats: false) { [weak self] _ in
            guard let self, self.isBuffering, !self.hasStartedPlaying else { return }
            self.errorMessage = "打开超时（20 秒）：地址不可达、防盗链或格式不支持"
            self.isBuffering = false
            self.isStarting = false
            self.mediaPlayer.stop()
        }
        RunLoop.main.add(watchdog, forMode: .common)
        bufferWatchdog = watchdog
    }

    func play(urlString: String,
              fromStart: Bool,
              resume: Double = 0,
              referer: String? = nil,
              userAgent: String? = nil) {
        let raw = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let url: URL
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") ||
            raw.hasPrefix("rtmp://") || raw.hasPrefix("rtsp://") ||
            raw.hasPrefix("rtp://") || raw.hasPrefix("udp://") ||
            raw.hasPrefix("file://") {
            guard let parsed = URL(string: raw) else {
                errorMessage = "无效的播放地址"
                return
            }
            url = parsed
        } else {
            // 本地路径必须用 fileURLWithPath；URL(string:) 会把 /var/... 当成相对 URL，
            // VLCMedia 会按网络地址处理，导致本地视频全部播放失败。
            url = URL(fileURLWithPath: raw)
        }
        play(url: url, fromStart: fromStart, resume: resume, referer: referer, userAgent: userAgent)
    }

    func togglePlayPause() {
        // 确保所有 VLC 状态操作都在主线程
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.togglePlayPause() }
            return
        }
        if isEnded || mediaPlayer.state == .ended {
            replay()
            return
        }
        // 判断「当前确实在播放」：绝不能包含 willPlay —— VLC 暂停后底层会话仍在，
        // willPlay 可能为 true，若把 willPlay 算进暂停分支，点播放就会再次执行 pause，永远恢复不了。
        // 判断「用户视角是否在播放/加载中」：用 !userPaused + isPlaying/willPlay/isBuffering/isStarting。
        // 注意不要用 willPlay 单独判断暂停恢复——必须配合 !userPaused，保证暂停后 userPaused=true 时必走 resume()。
        let currentlyPlaying = !userPaused && (
            isPlaying || mediaPlayer.isPlaying || mediaPlayer.willPlay || isBuffering || isStarting
        )
        if currentlyPlaying {
            pause()
        } else {
            resume()
        }
    }

    func pause() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.pause() }
            return
        }
        invalidateWatchdog()
        isStarting = false
        isBuffering = false
        isPlaying = false
        isEnded = false
        userPaused = true
        // VLCMediaPlayer.pause() 底层是 libvlc_media_player_set_pause(mp, 1)，本身就是幂等的强制暂停
        mediaPlayer.pause()
    }

    func resume() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.resume() }
            return
        }
        userPaused = false
        if isEnded || mediaPlayer.state == .ended {
            replay()
            return
        }
        invalidateWatchdog()
        // 若播放器已处于 stopped 状态，libvlc play 会重新拉起输入线程从头开始，
        // 记录当前位置交给 pendingStart 在 .playing 到达时自动 seek 回原进度。
        let stoppedAt = currentTime
        let wasStopped = mediaPlayer.state == .stopped
        mediaPlayer.play()
        if wasStopped, stoppedAt > 1 {
            pendingStart = stoppedAt
        }
        isEnded = false
        setBuffering(true, delayShow: true)
        // 乐观更新播放图标（配合 resumeWatchdog 超时对账，避免永远停在假播放态）
        isPlaying = true
        scheduleResumeWatchdog()
    }

    /// 播完后重播
    func replay() {
        pendingSeek = nil
        pendingSeekWork?.cancel()
        pendingSeekWork = nil
        isEnded = false
        userPaused = false
        setCurrentTime(0)
        mediaPlayer.time = makeVLCTime(0)
        mediaPlayer.play()
        isPlaying = true
    }

    func seek(to seconds: Double) {
        guard mediaPlayer.media != nil else { return }
        var target = max(0, seconds)
        if duration > 1 {
            target = min(target, max(0, duration - 0.5))
        }
        target = min(target, Double(Int32.max - 1000) / 1000.0)
        guard target.isFinite else { return }

        // 精确 seek：立即下发目标时间给 VLC（无防抖延迟、无 fast-seek 关键帧近似），
        // 确保拖到 6:35 就精确在 6:35 播放，不会先落到 6:05 的分片/关键帧上。
        pendingSeekWork?.cancel()
        pendingSeekWork = nil
        pendingSeekWork?.cancel()
        pendingSeekWork = nil
        pendingSeek = PendingSeek(target: target, from: currentTime, issuedAt: Date(), retries: 0)
        seekSettleProtectUntil = nil
        isEnded = false
        setCurrentTime(target)
        mediaPlayer.time = makeVLCTime(target)
        onSeek?(target)
    }

    /// 精确 seek 到目标秒数：若底层 input 尚未建立（start 瞬间），挂起 pendingStart 在 .playing 回调里立即补发一次精确 seek
    private func preciseSeekNow(to target: Double) {
        pendingSeek = PendingSeek(target: target, from: currentTime, issuedAt: Date(), retries: 0)
        setCurrentTime(target)
        mediaPlayer.time = makeVLCTime(target)
    }

    // MARK: - 缓冲菊花防闪烁（仅在持续缓冲 > 0.6 秒且正在播放时才显示）

    private var showLoadingWork: DispatchWorkItem?
    private var pendingSeekWork: DispatchWorkItem?
    private var seekSettleProtectUntil: Date?

    private func setBuffering(_ buffering: Bool, delayShow: Bool) {
        showLoadingWork?.cancel()
        showLoadingWork = nil
        if !buffering {
            if isBuffering { isBuffering = false }
            return
        }
        guard !userPaused else { return }
        if isBuffering { return }
        // 只有已经起播过的流（快进/网络抖动缓冲）才延迟 0.6 秒显示；首次打开立即显示
        if delayShow && hasStartedPlaying {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.userPaused, !self.mediaPlayer.isPlaying else { return }
                // 确认此刻 VLC 仍处于非播放状态才亮菊花
                self.isBuffering = true
            }
            showLoadingWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
        } else {
            isBuffering = true
        }
    }

    /// 秒 → VLCTime（毫秒），夹紧到 Int32 范围避免浮点舍入导致 Int32 转换 trap
    private func makeVLCTime(_ seconds: Double) -> VLCTime {
        let ms = min(Double(Int32.max - 1), max(0, seconds * 1000))
        return VLCTime(int: Int32(ms))
    }

    func seekRelative(_ delta: Double) {
        // 上一次 seek 还没结算时，基于它的目标值继续叠加；不能读 mediaPlayer.time
        // 的旧缓存值，否则连续快进会跳回原位（用户反馈的「无法正常快进」）
        let base = pendingSeek?.target ?? currentTime
        seek(to: base + delta)
    }

    func setRate(_ rate: Float) {
        let clamped = min(4, max(0.25, rate))
        playbackRate = clamped
        mediaPlayer.rate = clamped
    }

    // MARK: - 音量

    func setVolume(_ value: Double) {
        let v = min(1, max(0, value))
        volume = v
        if v > 0.001 { isMuted = false }
        applyVolume()
        UserDefaults.standard.set(v, forKey: "zflo.playerVolume")
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        applyVolume()
    }

    func toggleMute() {
        setMuted(!isMuted)
    }

    private func applyVolume() {
        mediaPlayer.audio?.volume = isMuted ? 0 : Int32(volume * 100)
    }

    // MARK: - 画面比例

    /// 画面比例：auto=原始比例自适应；16:9/4:3 强制宽高比；fill=裁剪填满。
    /// libvlc 的 setter 会复制字符串，用 withCString 传入后立即释放，避免 strdup 泄漏。
    func setAspectMode(_ mode: String) {
        currentAspectMode = mode
        appliedFillKey = ""
        applyAspectMode()
    }

    /// 由视频承载视图在 layout 后上报真实可用尺寸（横竖屏切换时自动重算 fill 裁剪）
    func updateViewSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let changed = abs(size.width - viewSize.width) > 1 || abs(size.height - viewSize.height) > 1
        viewSize = size
        if changed, currentAspectMode == "fill" {
            appliedFillKey = ""
            applyAspectMode()
        }
    }

    private func applyAspectMode() {
        switch currentAspectMode {
        case "16:9":
            setAspectRatio("16:9")
            setCropGeometry(nil)
        case "4:3":
            setAspectRatio("4:3")
            setCropGeometry(nil)
        case "fill":
            setAspectRatio(nil)
            let video = mediaPlayer.videoSize
            guard video.width > 0, video.height > 0 else {
                // 视频尺寸还没出来（opening/buffering），tick 里会重试
                return
            }
            if let geometry = fillCropGeometry(videoSize: video) {
                let key = "\(geometry)|\(Int(viewSize.width))x\(Int(viewSize.height))"
                if key != appliedFillKey {
                    appliedFillKey = key
                    setCropGeometry(geometry)
                }
            } else {
                appliedFillKey = "none"
                setCropGeometry(nil)
            }
        default:
            setAspectRatio(nil)
            setCropGeometry(nil)
        }
    }

    /// 按视频像素尺寸与承载视图宽高比计算 cover 裁剪区域（WxH+X+Y）。
    /// 之前直接用屏幕点尺寸当裁剪几何是错的（会把 1080p 视频裁成极小区域）。
    private func fillCropGeometry(videoSize video: CGSize) -> String? {
        let view = viewSize.width > 0 && viewSize.height > 0 ? viewSize : UIScreen.main.bounds.size
        guard view.width > 0, view.height > 0 else { return nil }
        let videoAspect = video.width / video.height
        let viewAspect = view.width / view.height
        guard abs(videoAspect - viewAspect) > 0.01 else { return nil }

        var cropW = video.width
        var cropH = video.height
        if videoAspect > viewAspect {
            cropW = (video.height * viewAspect).rounded()
        } else {
            cropH = (video.width / viewAspect).rounded()
        }
        cropW = max(2, min(video.width, cropW))
        cropH = max(2, min(video.height, cropH))
        let x = ((video.width - cropW) / 2).rounded()
        let y = ((video.height - cropH) / 2).rounded()
        return "\(Int(cropW))x\(Int(cropH))+\(Int(x))+\(Int(y))"
    }

    private func setAspectRatio(_ value: String?) {
        guard let value else {
            mediaPlayer.videoAspectRatio = nil
            return
        }
        value.withCString { ptr in
            mediaPlayer.videoAspectRatio = UnsafeMutablePointer(mutating: ptr)
        }
    }

    private func setCropGeometry(_ value: String?) {
        guard let value else {
            mediaPlayer.videoCropGeometry = nil
            return
        }
        value.withCString { ptr in
            mediaPlayer.videoCropGeometry = UnsafeMutablePointer(mutating: ptr)
        }
    }

    // MARK: - 轨道

    func setAudioTrack(index: Int) {
        mediaPlayer.currentAudioTrackIndex = Int32(index)
        currentAudioIndex = index
    }

    func setSubtitleTrack(index: Int) {
        mediaPlayer.currentVideoSubTitleIndex = Int32(index)
        currentSubtitleIndex = index
    }

    // MARK: - 截图（VLC 是异步写文件，必须等 snapshot 完成回调）

    func captureSnapshot(completion: @escaping (UIImage?) -> Void) {
        // saveVideoSnapshot 在无视频输出时会抛 ObjC 异常，Swift 无法捕获，必须先判断
        guard mediaPlayer.media != nil, mediaPlayer.hasVideoOut else {
            completion(nil)
            return
        }
        cancelSnapshot()
        snapshotCompletion = completion
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("zflo-snap-\(UUID().uuidString).jpg").path
        snapshotPath = path
        try? FileManager.default.removeItem(atPath: path)
        mediaPlayer.saveVideoSnapshot(at: path, withWidth: 0, andHeight: 0)

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.snapshotPath == path else { return }
            self.finishSnapshot(nil)
        }
        snapshotTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func finishSnapshot(_ image: UIImage?) {
        snapshotTimeout?.cancel()
        snapshotTimeout = nil
        let completion = snapshotCompletion
        snapshotCompletion = nil
        if let path = snapshotPath {
            try? FileManager.default.removeItem(atPath: path)
        }
        snapshotPath = nil
        completion?(image)
    }

    private func cancelSnapshot() {
        snapshotTimeout?.cancel()
        snapshotTimeout = nil
        if let completion = snapshotCompletion {
            completion(nil)
        }
        snapshotCompletion = nil
        if let path = snapshotPath {
            try? FileManager.default.removeItem(atPath: path)
        }
        snapshotPath = nil
    }

    // MARK: - 停止 / 释放

    func stop() {
        saveProgress()
        invalidateWatchdog()
        cancelSnapshot()
        pendingSeek = nil
        isStarting = false
        mediaPlayer.stop()
        isPlaying = false
        isBuffering = false
        isEnded = false
    }

    func detach() {
        timeObserver?.invalidate()
        timeObserver = nil
        invalidateWatchdog()
        cancelSnapshot()
        mediaPlayer.delegate = nil
        mediaPlayer.stop()
        isPlaying = false
        isBuffering = false
    }

    private var resumeWatchdog: Timer?

    private func scheduleResumeWatchdog() {
        resumeWatchdog?.invalidate()
        let t = Timer(timeInterval: 8, repeats: false) { [weak self] _ in
            guard let self, !self.userPaused else { return }
            if !self.mediaPlayer.isPlaying {
                self.isPlaying = false
                if self.isBuffering, self.errorMessage == nil {
                    self.errorMessage = "恢复播放超时：源站响应缓慢或流已断开，请点重试"
                    self.isBuffering = false
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        resumeWatchdog = t
    }

    private func invalidateWatchdog() {
        bufferWatchdog?.invalidate()
        bufferWatchdog = nil
        resumeWatchdog?.invalidate()
        resumeWatchdog = nil
    }

    // MARK: - 时间刷新与进度保存

    private func tick() {
        guard mediaPlayer.media != nil else { return }
        refreshTime()

        if mediaPlayer.isPlaying, !userPaused {
            if !isPlaying { isPlaying = true }
            if isBuffering { setBuffering(false, delayShow: false) }
            hasStartedPlaying = true
            isStarting = false
            if pendingStart > 1 {
                let target = pendingStart
                pendingStart = 0
                // 起播后立即精确 seek 到续播秒数（避免 :start-time 落在分片起点先播 6:05 的问题）
                preciseSeekNow(to: target)
            }
        } else if userPaused && mediaPlayer.isPlaying {
            // 用户刚点了暂停，VLC 底层还在播放：再补一次强制暂停确保画面真正停住
            mediaPlayer.pause()
        } else if !userPaused, !mediaPlayer.isPlaying, mediaPlayer.state == .paused {
            // 用户想播但底层确实处于 paused（resume 未被处理）：立即对账回暂停 UI，不卡假播放图标
            isPlaying = false
        }

        // fill 模式在视频尺寸就绪后补一次裁剪计算
        if currentAspectMode == "fill", appliedFillKey.isEmpty {
            let video = mediaPlayer.videoSize
            if video.width > 0, video.height > 0 {
                applyAspectMode()
            }
        }

        // 每 5 秒保存一次（按墙钟，seek 回退后不会长时间不保存）
        if pendingSeek == nil, isPlaying, currentTime > 5,
           Date().timeIntervalSince(lastSaveDate) >= 5 {
            lastSaveDate = Date()
            onProgress?(currentTime, duration)
        }
    }

    private func vlcCurrentSeconds() -> Double {
        Double(mediaPlayer.time.intValue) / 1000.0
    }

    /// 用 VLC 缓存时间刷新 currentTime；seek 未结算期间保持目标值。
    private func refreshTime() {
        guard mediaPlayer.media != nil else { return }
        let raw = Double(mediaPlayer.time.intValue) / 1000.0
        let vlcTime = raw.isFinite && raw > 0 ? raw : 0

        if let pending = pendingSeek {
            // 方向感知的结算条件：只有 VLC 真正到达目标 ±0.6s 内才结算
            let settled: Bool
            if pending.target >= pending.from {
                settled = vlcTime >= pending.target - Self.settleTolerance
            } else {
                settled = vlcTime <= pending.target + Self.settleTolerance
            }
            if settled {
                // 进入 1.8s 结算保护期：期间若 VLC 缓存时间回跳到远离目标处（libvlc seek 后 PTS 回读抖动），继续屏蔽
                pendingSeek = nil
                seekSettleProtectUntil = Date().addingTimeInterval(1.8)
                setCurrentTime(vlcTime)
            } else if userPaused || mediaPlayer.state == .paused {
                setCurrentTime(pending.target)
            } else if Date().timeIntervalSince(pending.issuedAt) > 8.0 {
                pendingSeek = nil
                seekSettleProtectUntil = Date().addingTimeInterval(1.5)
                setCurrentTime(max(vlcTime, pending.target >= pending.from ? currentTime : 0))
            } else {
                // 未结算：严格锁定在目标值（绝不回退到旧时间，也不乱闪）
                setCurrentTime(pending.target)
            }
        } else if let protectUntil = seekSettleProtectUntil {
            if Date() < protectUntil {
                // 保护期内：时间只允许单调向前推进（或原地不动），拒绝 VLC 缓存回跳
                if vlcTime >= currentTime - 0.3 {
                    setCurrentTime(vlcTime)
                }
            } else {
                seekSettleProtectUntil = nil
                setCurrentTime(vlcTime)
            }
        } else {
            // 正常播放态同样防小幅回跳抖动（HLS 分片切换时 VLC time 偶有 <0.6s 的小幅回落，忽略之避免进度条跳动感）
            if vlcTime >= currentTime - 0.6 || abs(vlcTime - currentTime) > 3.0 {
                setCurrentTime(vlcTime)
            }
        }

        let length = Double(mediaPlayer.media?.length.intValue ?? 0) / 1000.0
        if length.isFinite, length > 0, abs(length - duration) > 0.2 {
            duration = length
        }
    }

    /// 保持 drawable 引用：用于窗口重新展开/回前台后刷新画面输出尺寸
    private weak var drawableView: UIView?

    func currentDrawableView() -> UIView? {
        if let v = drawableView { return v }
        return mediaPlayer.drawable as? UIView
    }

    func attachDrawable(_ view: UIView) {
        drawableView = view
        if (mediaPlayer.drawable as? UIView) !== view {
            mediaPlayer.drawable = view
        }
        DispatchQueue.main.async { [weak self] in
            self?.refreshDrawable()
        }
    }

    /// 触发 VLC 重新布局视频输出（不改变播放进度）
    func refreshDrawable() {
        guard let view = drawableView else { return }
        if (mediaPlayer.drawable as? UIView) !== view {
            mediaPlayer.drawable = view
        }
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    private func setCurrentTime(_ value: Double) {
        let clamped = max(0, value)
        if abs(clamped - currentTime) >= 0.01 {
            currentTime = clamped
        }
    }

    func saveProgress() {
        guard currentTime > 5 else { return }
        onProgress?(currentTime, duration)
    }

    // MARK: - 轨道枚举（started 后可用）

    func refreshTracks() {
        let audioIndexes = (mediaPlayer.audioTrackIndexes as? [NSNumber]) ?? []
        let audioNames = (mediaPlayer.audioTrackNames as? [String]) ?? []
        audioTracks = zip(audioIndexes, audioNames).map { (Int($0.intValue), $1) }
        let subIndexes = (mediaPlayer.videoSubTitlesIndexes as? [NSNumber]) ?? []
        let subNames = (mediaPlayer.videoSubTitlesNames as? [String]) ?? []
        subtitleTracks = zip(subIndexes, subNames).map { (Int($0.intValue), $1) }
        currentAudioIndex = Int(mediaPlayer.currentAudioTrackIndex)
        currentSubtitleIndex = Int(mediaPlayer.currentVideoSubTitleIndex)
    }
}

// MARK: - VLC 事件

extension PlayerEngine: VLCMediaPlayerDelegate {
    @objc func mediaPlayerTimeChanged(_ aNotification: Notification) {
        // seek 未结算/冷却保护期间不响应高频 timeChanged 事件（避免与 0.5s tick 并发读不同缓存时间造成回跳闪烁）
        guard pendingSeek == nil, seekSettleProtectUntil == nil || Date() >= seekSettleProtectUntil! else { return }
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.refreshTime() }
            return
        }
        refreshTime()
    }

    /// 快照异步写完后 VLCKit 会回调（selector 未在公开头文件里声明，@objc 保证可被运行时发现）
    @objc func mediaPlayerSnapshot(_ aNotification: Notification) {
        guard snapshotCompletion != nil else { return }
        let image = mediaPlayer.lastSnapshot
            ?? snapshotPath.flatMap { UIImage(contentsOfFile: $0) }
        finishSnapshot(image)
    }

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.mediaPlayerStateChanged(aNotification) }
            return
        }
        let state = mediaPlayer.state
        switch state {
        case .buffering, .opening:
            // 快进/网络抖动缓冲延迟 0.6 秒才显示菊花（首次打开立即显示）
            setBuffering(true, delayShow: true)
        case .playing:
            if userPaused {
                if mediaPlayer.isPlaying { mediaPlayer.pause() }
                isPlaying = false
                return
            }
            setBuffering(false, delayShow: false)
            isPlaying = true
            isEnded = false
            hasStartedPlaying = true
            isStarting = false
            invalidateWatchdog()
            refreshTracks()
            applyRate()
            applyVolume()
            applyAspectMode()
            refreshTime()
            // 原生 :start-time 生效后 VLC 到达的位置已在目标附近（±3s）就不再重复 seek
            if pendingStart > 1 {
                let target = pendingStart
                pendingStart = 0
                // 起播后立即精确 seek 到续播秒数（避免 :start-time 落在分片起点先播 6:05 的问题）
                preciseSeekNow(to: target)
            }
        case .paused:
            setBuffering(false, delayShow: false)
            // userPaused 只由用户主动 pause() 写入：resume() 后迟到的旧 .paused 绝不反写 userPaused
            isPlaying = false
        case .stopped:
            if isStarting || (!userPaused && isPlaying && mediaPlayer.willPlay) { break }
            isPlaying = false
            isBuffering = false
            pendingSeek = nil
        case .ended:
            isPlaying = false
            isBuffering = false
            isStarting = false
            isEnded = true
            pendingSeek = nil
            saveProgress()
            onEnded?()
        case .error:
            errorMessage = "播放失败（格式不支持、防盗链或网络不可达）"
            isBuffering = false
            isPlaying = false
            isEnded = false
            isStarting = false
            pendingSeek = nil
            invalidateWatchdog()
        default:
            break
        }
    }

    private func applyRate() {
        mediaPlayer.rate = playbackRate
    }
}
