import Foundation
#if canImport(MobileVLCKit)
import MobileVLCKit
#elseif canImport(VLCKit)
import VLCKit
#endif

/// 媒体信息探测：用 VLC 获取时长（对标 FfprobeService）
/// MobileVLCKit 不暴露 tracks/bitRate，分辨率等元数据在播放时由 VLCMediaPlayer 提供
final class MediaInfoService {
    static let shared = MediaInfoService()

    private init() {}

    struct MediaInfo {
        var duration: Double?
        var width: Int?
        var height: Int?
        var codec: String?
        var fps: Double?
        var bitrate: Int64?
    }

    /// 同步探测（后台线程调用）；文件不存在返回 nil
    func probe(url: URL) -> MediaInfo? {
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
        let media = VLCMedia(url: url)
        _ = media.parse()
        var info = MediaInfo()
        let ms = media.length.intValue
        if ms > 0 { info.duration = Double(ms) / 1000.0 }
        return info
    }
}
