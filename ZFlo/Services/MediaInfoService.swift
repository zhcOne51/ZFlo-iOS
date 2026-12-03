import Foundation
import AVFoundation

/// 媒体信息探测：本地文件优先用 AVFoundation（mp4/mov/m4v 等），
/// 其它容器（mkv/avi/rmvb）返回 nil，播放仍由 VLCKit 负责。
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

    func probe(url: URL) async -> MediaInfo? {
        guard url.isFileURL else { return nil }
        // 外部文件夹需要 security scope；syncLibrary 的扫描 scope 此时已关闭
        let access = FileSystem.beginAccess(for: url.path)
        defer { access.stop() }
        guard FileManager.default.fileExists(atPath: access.url.path) else { return nil }

        let asset = AVURLAsset(url: access.url)
        var info = MediaInfo()

        if let duration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(duration)
            if seconds.isFinite, seconds > 0 { info.duration = seconds }
        }

        if let tracks = try? await asset.loadTracks(withMediaType: .video), let track = tracks.first {
            if let size = try? await track.load(.naturalSize) {
                let transformed = size.applying(track.preferredTransform)
                info.width = Int(abs(transformed.width))
                info.height = Int(abs(transformed.height))
            }
            if let rate = try? await track.load(.nominalFrameRate), rate > 0 {
                info.fps = Double(rate)
            }
            if let bitrate = try? await track.load(.estimatedDataRate), bitrate > 0 {
                info.bitrate = Int64(bitrate)
            }
            if let formats = try? await track.load(.formatDescriptions), let format = formats.first {
                info.codec = Self.fourCC(CMFormatDescriptionGetMediaSubType(format))
            }
        }

        if info.duration == nil && info.width == nil {
            return nil
        }
        return info
    }

    private static func fourCC(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "\(code)"
    }
}
