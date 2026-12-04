import Foundation
import UIKit
#if canImport(MobileVLCKit)
import MobileVLCKit
#elseif canImport(VLCKit)
import VLCKit
#endif
import Combine

/// VLC 播放器封装：状态机 + 事件桥接
/// 对标 mobile-web/player.js 的 playerController（去掉了局域网会话概念，本地直播）
final class PlayerEngine: NSObject, ObservableObject {
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var errorMessage: String?
    @Published var playbackRate: Float = 1.0
    @Published var isBuffering = false

    @Published var audioTracks: [(index: Int, name: String)] = []
    @Published var subtitleTracks: [(index: Int, name: String)] = []
    @Published var currentAudioIndex: Int = -1
    @Published var currentSubtitleIndex: Int = -1

    private(set) var mediaPlayer = VLCMediaPlayer()
    private var timeObserver: Timer?
    private var bufferWatchdog: Timer?
    private var isSeeking = false
    private var pendingStart: Double = 0
    private var hasStartedPlaying = false

    /// 播放结束回调（由 PlayerPresentation 注入，用于自动连播）
    var onEnded: (() -> Void)?
    /// 进度保存回调（由 PlayerPresentation 注入）
    var onProgress: ((Double, Double) -> Void)?
    /// seek 发起回调：UI 立即跟手，防止 VLC 0.5s tick 把进度条刷回旧位置
    var onSeek: ((Double) -> Void)?

    override init() {
        super.init()
        setup()
    }

    private func setup() {
        mediaPlayer.delegate = self
        timeObserver = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.tick()
        }
    }

    // MARK: - 播放

    /// 播放本地文件或网络 URL；fromStart=true 从头播
    func play(url: URL,
              fromStart: Bool,
              resume: Double = 0,
              referer: String? = nil,
              userAgent: String? = nil) {
        mediaPlayer.stop()
        invalidateWatchdog()

        errorMessage = nil
        isPlaying = false
        isBuffering = true
        currentTime = 0
        duration = 0
        lastSaved = 0
        isSeeking = false
        hasStartedPlaying = false

        let media = VLCMedia(url: url)
        // VLCKit 的媒体选项必须带前导冒号，否则会被当成 MRL 附加项而不是 libvlc 选项
        media.addOption(":avcodec-hw=videotoolbox")
        // 源视频控制延迟主要来自 1.5s 的网络缓冲：降到 600ms，兼顾流畅与跟手
        let isNetwork = url.scheme?.hasPrefix("http") == true || url.scheme?.hasPrefix("rtmp") == true
        media.addOption(":network-caching=\(isNetwork ? 600 : 300)")
        media.addOption(":live-caching=600")
        media.addOption(":rtsp-timeout=10000")
        media.addOption(":http-reconnect=true")
        media.addOption(":adaptive-logic=highest")
        if let referer, !referer.isEmpty {
            media.addOption(":http-referrer=\(referer)")
        }
        // 很多采集站/CDN 会拒绝 VLC 默认 UA，统一伪装浏览器
        let ua = (userAgent?.isEmpty == false ? userAgent! : HTTPClient.desktopUserAgent)
        media.addOption(":http-user-agent=\(ua)")

        mediaPlayer.media = media
        pendingStart = fromStart ? 0 : max(0, resume)
        mediaPlayer.play()

        // 打开/缓冲超时保护：VLCKit 对 403/网络不可达有时不会进入 error 状态
        bufferWatchdog = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
            guard let self, self.isBuffering, !self.hasStartedPlaying else { return }
            self.errorMessage = "打开超时（20 秒）：地址不可达、防盗链或格式不支持"
            self.isBuffering = false
            self.mediaPlayer.stop()
        }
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
        mediaPlayer.isPlaying ? mediaPlayer.pause() : mediaPlayer.play()
    }

    func pause() { mediaPlayer.pause() }
    func resume() { mediaPlayer.play() }

    func seek(to seconds: Double) {
        isSeeking = true
        var target = max(0, seconds)
        if duration > 1 {
            target = min(target, max(0, duration - 0.5))
        }
        // 用绝对时间 seek，不用 position：position 是浮点比例，HLS/直播源下
        // duration 尚未就绪或变化时会被 VLC 量化回旧位置（快进后弹回+卡死的根因）
        mediaPlayer.time = VLCTime(int: Int32(target * 1000))
        currentTime = target
        onSeek?(target)
        // 给 VLC 0.6s 应用新位置；期间 tick 不覆盖 currentTime，UI 不闪回
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.isSeeking = false
        }
    }

    func seekRelative(_ delta: Double) {
        // currentTime 每 0.5s 才刷新一次；优先用 VLC 当前时间，避免连续快进叠加偏差
        let vlcTime = Double(mediaPlayer.time.intValue) / 1000.0
        let base = vlcTime > 0 ? vlcTime : currentTime
        seek(to: base + delta)
    }

    func setRate(_ rate: Float) {
        playbackRate = rate
        mediaPlayer.rate = rate
    }

    /// 画面比例：auto=原始比例自适应；16:9/4:3 强制宽高比；fill=裁剪填满。
    /// MobileVLCKit 的 videoAspectRatio / videoCropGeometry 是 C 字符串（strdup 后由 VLC 释放）。
    /// 不碰 scaleFactor：它是 macOS VLCKit 的 API，MobileVLCKit 没有，会导致编译失败。
    func setAspectMode(_ mode: String) {
        switch mode {
        case "16:9":
            mediaPlayer.videoAspectRatio = strdup("16:9")
            mediaPlayer.videoCropGeometry = nil
        case "4:3":
            mediaPlayer.videoAspectRatio = strdup("4:3")
            mediaPlayer.videoCropGeometry = nil
        case "fill":
            // fill 用 crop geometry 把画面裁成 drawable 的宽高比（等效 CSS cover）
            mediaPlayer.videoAspectRatio = nil
            let screen = UIScreen.main.bounds
            let w = Int(max(screen.width, screen.height))
            let h = Int(min(screen.width, screen.height))
            mediaPlayer.videoCropGeometry = strdup("\(w)x\(h)+0+0")
        default:
            mediaPlayer.videoAspectRatio = nil
            mediaPlayer.videoCropGeometry = nil
        }
    }

    func setAudioTrack(index: Int) {
        mediaPlayer.currentAudioTrackIndex = Int32(index)
        currentAudioIndex = index
    }

    func setSubtitleTrack(index: Int) {
        mediaPlayer.currentVideoSubTitleIndex = Int32(index)
        currentSubtitleIndex = index
    }

    func snapshot() -> UIImage? {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zflo-snap-\(UUID().uuidString).jpg")
        mediaPlayer.saveVideoSnapshot(at: tmp.path, withWidth: 0, andHeight: 0)
        let img = UIImage(contentsOfFile: tmp.path)
        try? FileManager.default.removeItem(at: tmp)
        return img
    }

    func stop() {
        saveProgress()
        invalidateWatchdog()
        mediaPlayer.stop()
        isPlaying = false
        isBuffering = false
    }

    func detach() {
        timeObserver?.invalidate()
        timeObserver = nil
        invalidateWatchdog()
        mediaPlayer.stop()
    }

    private func invalidateWatchdog() {
        bufferWatchdog?.invalidate()
        bufferWatchdog = nil
    }

    // MARK: - 定时刷新

    private var lastSaved = 0.0
    private func tick() {
        guard mediaPlayer.media != nil else { return }
        // seek 窗口期内不读 VLC 时间：旧位置还没切过去，读回来会让进度条闪回
        if !isSeeking {
            currentTime = Double(mediaPlayer.time.intValue) / 1000.0
        }
        let length = Double(mediaPlayer.media?.length.intValue ?? 0) / 1000.0
        if length > 0 { duration = length }

        if mediaPlayer.isPlaying {
            isPlaying = true
            isBuffering = false
            hasStartedPlaying = true
            // 断点续播：等媒体长度可用后按时间 seek 一次
            if pendingStart > 1 {
                let target = pendingStart
                pendingStart = 0
                seek(to: target)
            }
        }

        // 每 5 秒保存一次
        if !isSeeking, currentTime - lastSaved > 5 {
            lastSaved = currentTime
            saveProgress()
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

extension PlayerEngine: VLCMediaPlayerDelegate {
    func mediaPlayerStateChanged(_ aNotification: Notification) {
        let state = mediaPlayer.state
        switch state {
        case .buffering, .opening:
            if !hasStartedPlaying { isBuffering = true }
        case .playing:
            isBuffering = false
            isPlaying = true
            hasStartedPlaying = true
            invalidateWatchdog()
            refreshTracks()
            if pendingStart > 1 {
                let target = pendingStart
                pendingStart = 0
                seek(to: target)
            }
        case .paused:
            isPlaying = false
        case .stopped:
            isPlaying = false
            isBuffering = false
        case .ended:
            isPlaying = false
            isBuffering = false
            saveProgress()
            onEnded?()
        case .error:
            errorMessage = "播放失败（格式不支持、防盗链或网络不可达）"
            isBuffering = false
            isPlaying = false
            invalidateWatchdog()
        default:
            break
        }
    }
}
