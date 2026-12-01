import SwiftUI
import Combine

/// 播放演示（供 RootView 的 mini bar + fullScreenCover）
final class PlayerPresentation: ObservableObject, Identifiable {
    let id = UUID()
    let video: VideoFile
    let queue: [VideoFile]

    @Published var engine = PlayerEngine()
    @Published var title: String
    @Published var progress: Double = 0
    @Published var isPlaying = false
    @Published var isMiniVisible = false

    private var cancellables = Set<AnyCancellable>()
    private var queueIndex: Int

    init(video: VideoFile, queue: [VideoFile]) {
        self.video = video
        self.queue = queue
        self.title = video.name
        self.queueIndex = queue.firstIndex(where: { $0.path == video.path }) ?? 0
        super.init()

        engine.onProgress = { [weak self] time, duration in
            self?.saveProgress(time: time, duration: duration)
        }

        engine.$currentTime
            .combineLatest(engine.$duration)
            .sink { [weak self] time, duration in
                guard let self else { return }
                self.progress = duration > 0 ? time / duration : 0
            }
            .store(in: &cancellables)

        engine.$isPlaying.sink { [weak self] playing in
            self?.isPlaying = playing
        }
        .store(in: &cancellables)

        NowPlayingBridge.shared.bind(engine: engine)
    }

    func startPlayback() {
        engine.play(urlString: video.isSource ? (video.networkUrl ?? video.path) : video.path,
                    fromStart: false,
                    resume: video.lastPosition ?? 0,
                    referer: video.isSource ? video.referer : nil)
        isMiniVisible = true
        updateNowPlaying()
    }

    func toggle() {
        engine.togglePlayPause()
        updateNowPlaying()
    }

    func next() {
        guard !queue.isEmpty else { return }
        queueIndex = (queueIndex + 1) % queue.count
        playCurrent()
    }

    func previous() {
        guard !queue.isEmpty else { return }
        queueIndex = (queueIndex - 1 + queue.count) % queue.count
        playCurrent()
    }

    private func playCurrent() {
        let v = queue[queueIndex]
        engine.play(urlString: v.isSource ? (v.networkUrl ?? v.path) : v.path,
                    fromStart: false,
                    referer: v.isSource ? v.referer : nil)
        title = v.name
        updateNowPlaying()
    }

    private var watchStart: Date?

    func saveProgress(time: Double, duration: Double) {
        let v = queue[queueIndex]
        // 统计：从播放开始累计真实观看时长
        if engine.isPlaying {
            if watchStart == nil { watchStart = Date() }
        } else if let start = watchStart {
            let seconds = Date().timeIntervalSince(start)
            StatsService.shared.record(videoKey: v.isSource ? (v.networkUrl ?? v.path) : v.path,
                                       name: v.name,
                                       watchSeconds: seconds)
            watchStart = nil
        }
        let key = v.isSource ? (v.networkUrl ?? v.path) : v.path
        Database.shared.upsertPosition(PlayPosition(
            videoKey: key,
            name: v.name,
            position: time,
            duration: duration,
            updatedAt: Date().timeIntervalSince1970,
            isSource: v.isSource,
            networkUrl: v.isSource ? (v.networkUrl ?? v.path) : nil,
            referer: v.referer,
            thumbnail: v.thumbnail
        ))
        // 更新视频表
        if var dbVideo = Database.shared.video(path: v.path) {
            dbVideo.lastPosition = time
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
            let v = queue[queueIndex]
            StatsService.shared.record(videoKey: v.isSource ? (v.networkUrl ?? v.path) : v.path,
                                       name: v.name,
                                       watchSeconds: seconds)
            watchStart = nil
        }
        engine.saveProgress()
        isMiniVisible = false
        engine.stop()
        NowPlayingBridge.shared.clearNowPlaying()
    }
}
