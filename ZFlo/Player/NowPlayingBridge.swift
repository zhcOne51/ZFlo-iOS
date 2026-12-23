import Foundation
import UIKit
import MediaPlayer
import AVFoundation

/// 锁屏控制 + 后台播放桥接
final class NowPlayingBridge {
    static let shared = NowPlayingBridge()

    private var engine: PlayerEngine?
    private var onNext: (() -> Void)?
    private var onPrevious: (() -> Void)?
    private let commandCenter = MPRemoteCommandCenter.shared()
    private var commandsRegistered = false

    private init() {}

    func setupAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
    }

    /// 绑定播放引擎，注册远程控制（上一集/下一集按队列可用性启用）
    func bind(engine: PlayerEngine, onNext: (() -> Void)? = nil, onPrevious: (() -> Void)? = nil) {
        self.engine = engine
        self.onNext = onNext
        self.onPrevious = onPrevious
        setupCommandCenter()
        commandCenter.nextTrackCommand.isEnabled = onNext != nil
        commandCenter.previousTrackCommand.isEnabled = onPrevious != nil
    }

    func unbind(engine: PlayerEngine) {
        guard self.engine === engine else { return }
        self.engine = nil
        self.onNext = nil
        self.onPrevious = nil
        commandCenter.nextTrackCommand.isEnabled = false
        commandCenter.previousTrackCommand.isEnabled = false
    }

    private func setupCommandCenter() {
        guard !commandsRegistered else { return }
        commandsRegistered = true
        commandCenter.playCommand.addTarget { [weak self] _ in
            guard let engine = self?.engine else { return .noSuchContent }
            DispatchQueue.main.async { engine.resume() }
            return .success
        }
        commandCenter.pauseCommand.addTarget { [weak self] _ in
            guard let engine = self?.engine else { return .noSuchContent }
            DispatchQueue.main.async { engine.pause() }
            return .success
        }
        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let engine = self?.engine else { return .noSuchContent }
            DispatchQueue.main.async { engine.togglePlayPause() }
            return .success
        }
        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent,
                  let engine = self?.engine else { return .commandFailed }
            DispatchQueue.main.async { engine.seek(to: e.positionTime) }
            return .success
        }
        commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            guard let handler = self?.onNext else { return .commandFailed }
            DispatchQueue.main.async { handler() }
            return .success
        }
        commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            guard let handler = self?.onPrevious else { return .commandFailed }
            DispatchQueue.main.async { handler() }
            return .success
        }
    }

    /// 更新锁屏 Now Playing 信息（每次播放/暂停/跳转/切歌调用）
    func updateNowPlaying(title: String, artist: String = "ZFlo", artwork: UIImage? = nil, duration: TimeInterval, elapsed: TimeInterval, rate: Double = 1) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyPlaybackDuration: max(0, duration),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, elapsed),
            MPNowPlayingInfoPropertyPlaybackRate: rate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if let artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func clearNowPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
}
