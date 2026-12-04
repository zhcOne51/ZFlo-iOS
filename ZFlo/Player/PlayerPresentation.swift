import SwiftUI
import Combine

/// 播放会话（供 RootView 的 mini bar + fullScreenCover）
final class PlayerPresentation: ObservableObject, Identifiable {
    let id = UUID()
    let video: VideoFile
    let queue: [VideoFile]

    @Published var engine = PlayerEngine()
    @Published var title: String
    @Published var progress: Double = 0
    @Published var isPlaying = false
    @Published var isMiniVisible = false
    /// 画面比例：auto / 16:9 / 4:3 / fill（工具面板切换）
    @Published var aspectMode: String = "auto"

    private var cancellables = Set<AnyCancellable>()
    private var queueIndex: Int
    private var securityAccess: PlaybackAccess?
    private var watchStart: Date?
    private var hasStarted = false
    /// seek 后 0.35s 内用本地时间，屏蔽 VLC 回读的旧位置，进度条/时间不闪回
    private var seekOverride: (time: Double, until: Date)?

    /// UI 显示用时间：seek 后立即跟手，不被 VLC 0.5s 回读覆盖
    var displayTime: Double {
        if let override = seekOverride, Date() < override.until {
            return override.time
        }
        return engine.currentTime
    }

    var currentQueueIndex: Int { queueIndex }

    init(video: VideoFile, queue: [VideoFile]) {
        self.video = video
        self.queue = queue.isEmpty ? [video] : queue
        self.title = video.name
        self.queueIndex = self.queue.firstIndex(where: { $0.id == video.id })
            ?? self.queue.firstIndex(where: { $0.path == video.path })
            ?? 0

        engine.onProgress = { [weak self] time, duration in
            self?.saveProgress(time: time, duration: duration)
        }
        engine.onEnded = { [weak self] in
            self?.handleEnded()
        }

        // 让 PlayerView / RootView 能收到 engine 内部状态变化
        engine.objectWillChange
            .sink { [weak self] _ in
                // seek 瞬间 engine.currentTime 已被改成目标值，但 VLC 回读的旧位置
                // 可能在下一次 tick 又把它刷回去——用 seekOverride 顶住这个窗口
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        engine.onSeek = { [weak self] target in
            guard let self else { return }
            self.seekOverride = (time: target, until: Date().addingTimeInterval(0.35))
            self.objectWillChange.send()
        }

        engine.$currentTime
            .combineLatest(engine.$duration)
            .sink { [weak self] time, duration in
                guard let self else { return }
                self.progress = duration > 0 ? min(1, max(0, time / duration)) : 0
            }
            .store(in: &cancellables)

        engine.$isPlaying
            .sink { [weak self] playing in
                self?.isPlaying = playing
            }
            .store(in: &cancellables)

        NowPlayingBridge.shared.bind(engine: engine)
    }

    deinit {
        securityAccess?.stop()
        engine.detach()
    }

    func startPlayback() {
        // 从 mini bar 重新展开全屏时不要重新起播
        guard !hasStarted else {
            isMiniVisible = true
            updateNowPlaying()
            return
        }
        hasStarted = true
        play(queue[queueIndex], fromStart: false)
        isMiniVisible = true
        updateNowPlaying()
    }

    func retry() {
        hasStarted = true
        play(queue[queueIndex], fromStart: false)
        isMiniVisible = true
        updateNowPlaying()
    }

    func toggle() {
        engine.togglePlayPause()
        updateNowPlaying()
    }

    func next() {
        guard queue.count > 1 else { return }
        queueIndex = (queueIndex + 1) % queue.count
        playCurrent()
    }

    func previous() {
        guard queue.count > 1 else { return }
        queueIndex = (queueIndex - 1 + queue.count) % queue.count
        playCurrent()
    }

    private func handleEnded() {
        guard queue.count > 1 else { return }
        queueIndex = (queueIndex + 1) % queue.count
        playCurrent()
    }

    private func playCurrent() {
        hasStarted = true
        play(queue[queueIndex], fromStart: true)
        updateNowPlaying()
    }

    /// 播放列表里点某一集直接切换
    func playAt(index: Int) {
        guard index >= 0, index < queue.count else { return }
        queueIndex = index
        playCurrent()
    }

    private func play(_ item: VideoFile, fromStart: Bool) {
        // 释放上一集的 security scope
        securityAccess?.stop()
        securityAccess = nil

        let key = item.isSource ? (item.networkUrl ?? item.path) : item.path
        let position = Database.shared.position(key: key)
        let saved = position?.position ?? item.lastPosition ?? 0
        let total = position?.duration ?? item.duration ?? 0
        // 播完/接近结尾时不要从结尾续播，否则一打开就 .ended 并自动跳下一集
        var resume = fromStart ? 0 : saved
        if resume <= 5 || (total > 0 && resume >= total - 10) {
            resume = 0
        }

        if item.isSource {
            engine.play(urlString: key,
                        fromStart: fromStart,
                        resume: resume,
                        referer: item.referer,
                        userAgent: item.userAgent)
        } else {
            // 外部文件夹需要 security-scoped 访问；沙盒内文件直接播放
            let access = FileSystem.beginAccess(for: item.path)
            guard access.authorized else {
                engine.errorMessage = "无法访问外部文件夹：请在「文件夹」页移除后重新添加授权"
                return
            }
            securityAccess = access
            engine.play(urlString: access.url.path,
                        fromStart: fromStart,
                        resume: resume,
                        referer: nil,
                        userAgent: nil)
        }
        title = item.name
    }

    func saveProgress(time: Double, duration: Double) {
        let item = queue[queueIndex]
        // 统计：从播放开始累计真实观看时长
        if engine.isPlaying {
            if watchStart == nil { watchStart = Date() }
        } else if let start = watchStart {
            let seconds = Date().timeIntervalSince(start)
            StatsService.shared.record(videoKey: item.isSource ? (item.networkUrl ?? item.path) : item.path,
                                       name: item.name,
                                       watchSeconds: seconds)
            watchStart = nil
        }
        let key = item.isSource ? (item.networkUrl ?? item.path) : item.path
        // 最后 10 秒不写续播点：否则下次打开会从结尾开始
        let storedPosition = (duration > 0 && time >= duration - 10) ? 0 : time
        Database.shared.upsertPosition(PlayPosition(
            videoKey: key,
            name: item.name,
            position: storedPosition,
            duration: duration,
            updatedAt: Date().timeIntervalSince1970,
            isSource: item.isSource,
            networkUrl: item.isSource ? (item.networkUrl ?? item.path) : nil,
            referer: item.referer,
            thumbnail: item.thumbnail
        ))
        // 更新视频表
        if var dbVideo = Database.shared.video(path: item.path) {
            dbVideo.lastPosition = storedPosition
            dbVideo.lastPlayed = Date().timeIntervalSince1970
            if duration > 0 { dbVideo.duration = duration }
            Database.shared.upsertVideo(dbVideo)
        }
        updateNowPlaying()
    }

    func updateNowPlaying() {
        NowPlayingBridge.shared.updateNowPlaying(
            title: title,
            duration: engine.duration,
            elapsed: engine.currentTime,
            rate: engine.isPlaying ? 1 : 0
        )
    }

    func close() {
        // 结算观看时长
        if let start = watchStart {
            let seconds = Date().timeIntervalSince(start)
            let item = queue[queueIndex]
            StatsService.shared.record(videoKey: item.isSource ? (item.networkUrl ?? item.path) : item.path,
                                       name: item.name,
                                       watchSeconds: seconds)
            watchStart = nil
        }
        engine.saveProgress()
        isMiniVisible = false
        hasStarted = false
        engine.stop()
        securityAccess?.stop()
        securityAccess = nil
        NowPlayingBridge.shared.clearNowPlaying()
    }
}
