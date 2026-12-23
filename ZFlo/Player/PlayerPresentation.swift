import SwiftUI
import Combine
import UIKit
import Photos

/// 播放会话（供 RootView 的全屏播放器 + mini 播放条共享）
/// 全屏收起后对象仍存活，播放不中断；只有 close() 才真正停止并释放。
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
    private(set) var isClosed = false
    private var lastNowPlayingUpdate = Date.distantPast

    /// 显示时间直接取引擎的 currentTime：seek 未结算期间引擎内部保持目标值，
    /// 不再需要单独的 seekOverride 时间窗口（两套超时不一致正是闪回原因之一）。
    var displayTime: Double { engine.currentTime }

    var currentQueueIndex: Int { queueIndex }

    /// 当前播放条目（自动连播切集后会变化；封面/收藏/复用判断都要用它）
    var currentVideo: VideoFile { queue[queueIndex] }

    init(video: VideoFile, queue: [VideoFile]) {
        self.video = video
        // 选源线路或在线搜索结果可能不在传入队列中：此时把当前视频插到队首，
        // 避免 queueIndex 回退到 0 导致「点 A 集播成第一集」。
        let containsVideo = queue.contains { item in
            item.id == video.id
                || item.path == video.path
                || (video.networkUrl != nil && item.networkUrl == video.networkUrl)
        }
        let resolvedQueue: [VideoFile]
        if queue.isEmpty {
            resolvedQueue = [video]
        } else if containsVideo {
            resolvedQueue = queue
        } else {
            resolvedQueue = [video] + queue
        }
        self.queue = resolvedQueue
        self.title = video.name
        self.queueIndex = resolvedQueue.firstIndex(where: { $0.id == video.id })
            ?? resolvedQueue.firstIndex(where: { $0.path == video.path })
            ?? resolvedQueue.firstIndex(where: { video.networkUrl != nil && $0.networkUrl == video.networkUrl })
            ?? 0

        engine.onProgress = { [weak self] time, duration in
            self?.saveProgress(time: time, duration: duration)
        }
        engine.onEnded = { [weak self] in
            self?.handleEnded()
        }
        engine.onSeek = { [weak self] _ in
            self?.updateNowPlaying()
        }

        // 让 PlayerView / RootView 能收到 engine 内部状态变化
        engine.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        engine.$currentTime
            .combineLatest(engine.$duration)
            .sink { [weak self] time, duration in
                guard let self else { return }
                self.progress = duration > 0 ? min(1, max(0, time / duration)) : 0
                // 锁屏进度每秒同步一次，避免只在保存进度时更新
                if Date().timeIntervalSince(self.lastNowPlayingUpdate) >= 1.0 {
                    self.lastNowPlayingUpdate = Date()
                    self.updateNowPlaying()
                }
            }
            .store(in: &cancellables)

        engine.$isPlaying
            .sink { [weak self] playing in
                guard let self else { return }
                self.isPlaying = playing
                if playing {
                    if self.watchStart == nil { self.watchStart = Date() }
                } else {
                    // 暂停 / 结束 / 切集 / 关闭时立即结算观看时长
                    self.flushWatchTime()
                }
                self.updateNowPlaying()
            }
            .store(in: &cancellables)

        NowPlayingBridge.shared.bind(
            engine: engine,
            onNext: self.queue.count > 1 ? { [weak self] in self?.next() } : nil,
            onPrevious: self.queue.count > 1 ? { [weak self] in self?.previousOrRestart() } : nil
        )
    }

    deinit {
        flushWatchTime()
        securityAccess?.stop()
        engine.detach()
        NowPlayingBridge.shared.unbind(engine: engine)
    }

    // MARK: - 生命周期

    func startPlayback() {
        guard !isClosed else { return }
        // 从 mini 条重新展开全屏时不要重新起播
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
        guard !isClosed else { return }
        hasStarted = true
        play(queue[queueIndex], fromStart: false)
        isMiniVisible = true
        updateNowPlaying()
    }

    /// 全屏收起为 mini 条：保存进度但不停止播放
    func handleMinimize() {
        guard !isClosed else { return }
        isMiniVisible = true
        engine.saveProgress()
        updateNowPlaying()
    }

    // MARK: - 播放控制

    func toggle() {
        guard !isClosed else { return }
        engine.togglePlayPause()
        updateNowPlaying()
    }

    func seek(to seconds: Double) {
        engine.seek(to: seconds)
    }

    func seekRelative(_ delta: Double) {
        engine.seekRelative(delta)
    }

    func setRate(_ rate: Float) {
        engine.setRate(rate)
        updateNowPlaying()
    }

    func setAspectMode(_ mode: String) {
        aspectMode = mode
        engine.setAspectMode(mode)
    }

    func setVolume(_ value: Double) {
        engine.setVolume(value)
    }

    func setMuted(_ muted: Bool) {
        engine.setMuted(muted)
    }

    func toggleMute() {
        engine.toggleMute()
    }

    func next() {
        guard queue.count > 1 else { return }
        select(index: (queueIndex + 1) % queue.count)
    }

    func previous() {
        guard queue.count > 1 else { return }
        select(index: (queueIndex - 1 + queue.count) % queue.count)
    }

    /// 播过 3 秒以上时「上一集」先回到本集开头（常见播放器行为）
    func previousOrRestart() {
        if engine.currentTime > 3 || queue.count <= 1 {
            engine.seek(to: 0)
        } else {
            previous()
        }
    }

    /// 播放列表里点某一集直接切换
    func playAt(index: Int) {
        guard index >= 0, index < queue.count else { return }
        if index == queueIndex {
            engine.seek(to: 0)
            return
        }
        select(index: index)
    }

    private func select(index: Int) {
        guard index >= 0, index < queue.count else { return }
        // 切集前取消正在进行的起播，避免旧集后发起播覆盖新集
        loadSeq += 1
        engine.saveProgress()
        flushWatchTime()
        queueIndex = index
        playCurrent()
    }

    private func handleEnded() {
        guard queue.count > 1, !isClosed else { return }
        select(index: (queueIndex + 1) % queue.count)
    }

    private func playCurrent() {
        hasStarted = true
        play(queue[queueIndex], fromStart: true)
        updateNowPlaying()
    }

    private var loadSeq = 0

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

        title = item.name
        if item.isSource {
            // 源视频统一先走本地并发预取代理（解 share 网页直链 + 并发预取 HLS 分片）：
            // localURL 内部可能有 1~3 秒网页探测，放到专用后台队列执行，绝不阻塞主线程。
            loadSeq += 1
            let seq = loadSeq
            let referer = item.referer
            let userAgent = item.userAgent
            let extraHeaders: [String: String] = {
                var h: [String: String] = [:]
                if let ref = referer, !ref.isEmpty { h["Referer"] = ref }
                if let ua = userAgent, !ua.isEmpty { h["User-Agent"] = ua }
                return h
            }()
            engine.isBuffering = true
            engine.errorMessage = nil
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let localProxyURL = LocalHLSProxy.shared.localURL(
                    for: key,
                    referer: referer,
                    userAgent: userAgent,
                    headers: extraHeaders
                )
                DispatchQueue.main.async {
                    guard let self, seq == self.loadSeq, !self.isClosed else { return }
                    let finalURL = localProxyURL?.absoluteString ?? key
                    // 走本地代理时分片已由后台并发预取落盘，本地读取极快；network-caching 设 1500ms 保持播放顺滑不抖
                    self.engine.networkCachingOverride = (localProxyURL != nil) ? 1500 : nil
                    self.engine.play(urlString: finalURL,
                                     fromStart: fromStart,
                                     resume: resume,
                                     referer: localProxyURL != nil ? nil : referer,
                                     userAgent: userAgent)

                    // 兜底保险：若走本地代理 12 秒内仍未能起播（极个别源拦截回环/网络异常），自动切回原始直链重试
                    if localProxyURL != nil {
                        let originalKey = key
                        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                            guard let self, seq == self.loadSeq, !self.isClosed else { return }
                            let targetStart = resume > 0 ? resume : 0
                            if self.engine.isBuffering && abs(self.engine.currentTime - targetStart) < 1.5 && self.engine.errorMessage == nil {
                                self.engine.networkCachingOverride = 4000
                                self.engine.play(urlString: originalKey,
                                                 fromStart: fromStart,
                                                 resume: resume,
                                                 referer: referer,
                                                 userAgent: userAgent)
                            }
                        }
                    }
                }
            }
        } else {
            // 外部文件夹需要 security-scoped 访问；沙盒内文件直接播放
            let access = FileSystem.beginAccess(for: item.path)
            guard access.authorized else {
                engine.errorMessage = "无法访问外部文件夹：请在「文件夹」页移除后重新添加授权"
                return
            }
            securityAccess = access
            engine.networkCachingOverride = nil
            engine.play(urlString: access.url.path,
                        fromStart: fromStart,
                        resume: resume,
                        referer: nil,
                        userAgent: nil)
        }
    }

    // MARK: - 进度 / 统计

    private func flushWatchTime() {
        guard let start = watchStart else { return }
        let seconds = Date().timeIntervalSince(start)
        watchStart = nil
        guard seconds >= StatsService.minWatchSeconds else { return }
        let item = queue[queueIndex]
        let key = item.isSource ? (item.networkUrl ?? item.path) : item.path
        Task.detached(priority: .utility) {
            StatsService.shared.record(videoKey: key, name: item.name, watchSeconds: seconds)
        }
    }

    private let progressSaveLock = NSLock()
    private var isSavingProgress = false
    private var pendingSaveItem: (pos: PlayPosition, isSource: Bool, path: String, storedPosition: Double, duration: Double)?

    func saveProgress(time: Double, duration: Double) {
        updateNowPlaying()
        let item = queue[queueIndex]
        let key = item.isSource ? (item.networkUrl ?? item.path) : item.path
        // 最后 10 秒不写续播点：否则下次打开会从结尾开始
        let storedPosition = (duration > 0 && time >= duration - 10) ? 0 : time
        let pos = PlayPosition(
            videoKey: key,
            name: item.name,
            position: storedPosition,
            duration: duration,
            updatedAt: Date().timeIntervalSince1970,
            isSource: item.isSource,
            networkUrl: item.isSource ? (item.networkUrl ?? item.path) : nil,
            referer: item.referer,
            thumbnail: item.thumbnail
        )
        let snapshot = (pos: pos, isSource: item.isSource, path: item.path, storedPosition: storedPosition, duration: duration)
        // 同步辅助方法内用锁（避免在 async 上下文直接调 NSLock 触发并发诊断）：
        // 后台同时最多一个写任务，期间只保留最新快照，写完后如有更新快照再补写一次，绝不丢最后一次进度。
        if beginSaveOrEnqueue(snapshot) {
            startProgressSaveWorker(initial: snapshot)
        }
    }

    private func beginSaveOrEnqueue(_ snapshot: (pos: PlayPosition, isSource: Bool, path: String, storedPosition: Double, duration: Double)) -> Bool {
        progressSaveLock.lock()
        defer { progressSaveLock.unlock() }
        if isSavingProgress {
            pendingSaveItem = snapshot
            return false
        }
        isSavingProgress = true
        return true
    }

    private func dequeuePendingSnapshot() -> (pos: PlayPosition, isSource: Bool, path: String, storedPosition: Double, duration: Double)? {
        progressSaveLock.lock()
        defer { progressSaveLock.unlock() }
        if let next = pendingSaveItem {
            pendingSaveItem = nil
            return next
        }
        isSavingProgress = false
        return nil
    }

    private func startProgressSaveWorker(initial: (pos: PlayPosition, isSource: Bool, path: String, storedPosition: Double, duration: Double)) {
        Task.detached(priority: .utility) { [weak self] in
            var current: (pos: PlayPosition, isSource: Bool, path: String, storedPosition: Double, duration: Double)? = initial
            while let item = current {
                Database.shared.upsertPosition(item.pos)
                if !item.isSource, var dbVideo = Database.shared.video(path: item.path) {
                    dbVideo.lastPosition = item.storedPosition
                    dbVideo.lastPlayed = Date().timeIntervalSince1970
                    if item.duration > 0 { dbVideo.duration = item.duration }
                    Database.shared.upsertVideo(dbVideo)
                }
                current = self?.dequeuePendingSnapshot()
            }
        }
    }

    func updateNowPlaying() {
        // 关闭后 engine 的定时器/Combine 仍可能在 0.45s 释放窗口内触发，
        // 不能把已清空的锁屏 Now Playing 信息又写回去
        guard !isClosed else { return }
        NowPlayingBridge.shared.updateNowPlaying(
            title: title,
            duration: engine.duration,
            elapsed: engine.currentTime,
            rate: engine.isPlaying ? Double(engine.playbackRate) : 0
        )
    }

    // MARK: - 截图

    func captureSnapshot(completion: @escaping (Bool) -> Void) {
        engine.captureSnapshot { image in
            guard let image else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard status == .authorized || status == .limited else {
                    DispatchQueue.main.async { completion(false) }
                    return
                }
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.creationRequestForAsset(from: image)
                }) { success, _ in
                    DispatchQueue.main.async { completion(success) }
                }
            }
        }
    }

    // MARK: - 关闭

    func close() {
        guard !isClosed else { return }
        isClosed = true
        flushWatchTime()
        isMiniVisible = false
        hasStarted = false
        engine.stop()
        securityAccess?.stop()
        securityAccess = nil
        NowPlayingBridge.shared.unbind(engine: engine)
        NowPlayingBridge.shared.clearNowPlaying()
        NotificationCenter.default.post(name: .zfloPlaybackDidClose, object: nil)
    }
}
