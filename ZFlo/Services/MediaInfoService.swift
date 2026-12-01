import Foundation
#if canImport(MobileVLCKit)
import MobileVLCKit
#elseif canImport(VLCKit)
import VLCKit
#endif

/// 媒体信息探测：用 VLC 获取时长/分辨率/编码信息（对标 FfprobeService）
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
        // parse(options:) 是 VLCMedia 的解析入口（同步阻塞）
        media.parse(withOptions: [.parseLocal, .fetchLocal])
        var info = MediaInfo()
        info.duration = media.length.value > 0 ? Double(media.length.value) / 1000.0 : nil
        for track in media.tracks where track.trackType == .video {
            info.width = track.videoWidth > 0 ? Int(track.videoWidth) : nil
            info.height = track.videoHeight > 0 ? Int(track.videoHeight) : nil
            info.codec = track.codecName
            if track.fps > 0 { info.fps = track.fps }
            break
        }
        info.bitrate = media.bitRate > 0 ? Int64(media.bitRate) : nil
        return info
    }
}
