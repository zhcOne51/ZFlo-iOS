import Foundation
import UIKit
import MediaPlayer
import AVFoundation

/// 锁屏控制 + 后台播放桥接
final class NowPlayingBridge {
    static let shared = NowPlayingBridge()

    private var engine: PlayerEngine?
    private let commandCenter = MPRemoteCommandCenter.shared()
    private var commandsRegistered = false

    private init() {}

    func setupAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
    }

    /// 绑定播放引擎，注册远程控制
    func bind(engine: PlayerEngine) {
        self.engine = engine
        setupCommandCenter()
    }

    private func setupCommandCenter() {
        guard !commandsRegistered else { return }
        commandsRegistered = true
        commandCenter.playCommand.addTarget { [weak self] _ in
            self?.engine?.resume()
            return .success
        }
        commandCenter.pauseCommand.addTarget { [weak self] _ in
            self?.engine?.pause()
            return .success
        }
        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.engine?.togglePlayPause()
            return .success
        }
        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self?.engine?.seek(to: e.positionTime)
            return .success
        }
    }

    /// 更新锁屏 Now Playing 信息（每次播放/暂停/跳转调用）
    func updateNowPlaying(title: String, artist: String = "ZFlo", artwork: UIImage? = nil, duration: TimeInterval, elapsed: TimeInterval, rate: Double = 1) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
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
