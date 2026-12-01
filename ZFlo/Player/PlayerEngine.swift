import Foundation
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
    private var isSeeking = false
    private var pendingStart: Double = 0

    // 进度保存回调（由 PlayerView 注入）
    var onProgress: ((Double, Double) -> Void)?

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

    /// 播放本地文件或网络 URL；fromStart=true 从头播
    func play(url: URL, fromStart: Bool, resume: Double = 0, referer: String? = nil) {
        errorMessage = nil
        isPlaying = false
        let media = VLCMedia(url: url)
        // 硬解优先 + 网络缓冲参数（VLCKit API：addOption 单条）
        media.addOption("avcodec-hw=videotoolbox")
        media.addOption("network-caching=1000")
        media.addOption("rtsp-timeout=10000")
        // 防盗链 Referer（源视频 m3u8/直链）
        if let referer, !referer.isEmpty {
            media.addOption("http-referrer=\(referer)")
        }
        mediaPlayer.media = media
        pendingStart = fromStart ? 0 : resume
        mediaPlayer.play()
    }

    func play(urlString: String, fromStart: Bool, resume: Double = 0, referer: String? = nil) {
        guard let url = URL(string: urlString) else {
            errorMessage = "无效的播放地址"
            return
        }
        play(url: url, fromStart: fromStart, resume: resume, referer: referer)
    }

    func togglePlayPause() {
        mediaPlayer.isPlaying ? mediaPlayer.pause() : mediaPlayer.play()
    }

    func pause() { mediaPlayer.pause() }
    func resume() { mediaPlayer.play() }

    func seek(to seconds: Double) {
        isSeeking = true
        let pos = Float(seconds / max(duration, 1))
        mediaPlayer.position = min(1, max(0, pos))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.isSeeking = false
        }
    }

    func seekRelative(_ delta: Double) {
        seek(to: max(0, currentTime + delta))
    }

    func setRate(_ rate: Float) {
        playbackRate = rate
        mediaPlayer.rate = rate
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
            .appendingPathComponent("zflo-snap-(UUID().uuidString).jpg")
        mediaPlayer.saveVideoSnapshot(at: tmp.path, withWidth: 0, andHeight: 0)
        let img = UIImage(contentsOfFile: tmp.path)
        try? FileManager.default.removeItem(at: tmp)
        return img
    }

    func stop() {
        saveProgress()
        mediaPlayer.stop()
        isPlaying = false
    }

    func detach() {
        timeObserver?.invalidate()
        timeObserver = nil
        mediaPlayer.stop()
    }

    /// 定时上报进度（对齐 player.js 的 saveProgress 时机：每 5s + 退出/切集）
    private var lastSaved = 0.0
    private func tick() {
        currentTime = Double(mediaPlayer.time.intValue) / 1000.0
        duration = Double(mediaPlayer.media?.length.intValue ?? 0) / 1000.0
        if mediaPlayer.isPlaying { isPlaying = true }
        // 每 5 秒保存一次
        if currentTime - lastSaved > 5 {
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
        // VLCKit：audioTrackIndexes / videoSubTitlesIndexes 是 NSArray<NSNumber*>，
        // audioTrackNames / videoSubTitlesNames 是 NSArray<NSString*>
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
            isBuffering = true
        case .playing:
            isBuffering = false
            isPlaying = true
            refreshTracks()
            // 恢复断点
            if pendingStart > 0, currentTime < 1 {
                seek(to: pendingStart)
            }
            pendingStart = 0
        case .paused:
            isPlaying = false
        case .stopped, .ended:
            isPlaying = false
        case .error:
            errorMessage = "播放失败（可能格式不支持或网络不可达）"
            isBuffering = false
        default:
            break
        }
    }
}
