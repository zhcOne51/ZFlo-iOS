import Foundation
#if canImport(MobileVLCKit)
import MobileVLCKit
#elseif canImport(VLCKit)
import VLCKit
#endif

/// 缩略图服务：VLC MediaThumbnailer 后台截帧，缓存到 Thumbs 目录
/// 对标桌面 ThumbnailService（ffmpeg 截帧 → 缓存）
final class ThumbnailService: NSObject, MediaThumbnailing {
    static let shared = ThumbnailService()

    private var thumbnailers: [String: MediaThumbnailer] = [:]
    private var pending: [(video: VideoFile, completion: (URL?) -> Void)] = []
    private var isRunning = false
    private let queue = DispatchQueue(label: "zflo.thumbnail", qos: .userInitiated)

    private override init() {
        super.init()
    }

    func thumbURL(for video: VideoFile) -> URL? {
        let path = FileSystem.thumbPath(for: video.id.replacingOccurrences(of: "/", with: "_"))
        return FileManager.default.fileExists(atPath: path.path) ? path : nil
    }

    /// 取已有缩略图；没有则排队异步生成（立即回调 nil，生成后通过 completion 通知）
    func thumbnail(for video: VideoFile, completion: @escaping (URL?) -> Void) -> URL? {
        if let cached = thumbURL(for: video) { return cached }
        enqueue(video, completion: completion)
        return nil
    }

    private func enqueue(_ video: VideoFile, completion: @escaping (URL?) -> Void) {
        pending.append((video, completion))
        pump()
    }

    private func pump() {
        guard !isRunning, !pending.isEmpty else { return }
        let job = pending.removeFirst()
        isRunning = true
        let video = job.video
        queue.async {
            let url = self.generateSync(video: video)
            DispatchQueue.main.async {
                job.completion(url)
                self.isRunning = false
                self.pump()
            }
        }
    }

    /// 同步截帧（在 queue 后台线程执行）。返回缓存文件 URL 或 nil
    private func generateSync(video: VideoFile) -> URL? {
        let dest = FileSystem.thumbPath(for: video.id.replacingOccurrences(of: "/", with: "_"))
        let fileURL: URL
        if video.isSource {
            if let networkUrl = video.networkUrl, let u = URL(string: networkUrl) {
                fileURL = u
            } else {
                fileURL = URL(fileURLWithPath: video.path)
            }
        } else {
            fileURL = URL(fileURLWithPath: video.path)
        }
        // 仅本地文件可截帧（网络流走远程封面，不在这里）
        guard fileURL.isFileURL, FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }

        let media = VLCMedia(url: fileURL)
        let thumbnailer = MediaThumbnailer(media: media, delegate: self)
        thumbnailers[video.id] = thumbnailer
        thumbnailer.snapshotPosition = 0.1
        thumbnailer.thumbnailWidth = 480
        thumbnailer.thumbnailHeight = 0
        thumbnailer.thumbnailFormat = .jpg

        // 同步生成（阻塞当前后台线程，可接受）
        guard let image = thumbnailer.thumbnail() else {
            thumbnailers[video.id] = nil
            return nil
        }
        thumbnailers[video.id] = nil
        guard let data = image.jpegData(compressionQuality: 0.8) else { return nil }
        do {
            try data.write(to: dest)
            return dest
        } catch {
            return nil
        }
    }

    // MARK: - MediaThumbnailing 协议（本实现走同步 thumbnail()，delegate 仅占位）

    func mediaThumbnailerDidFinish(_ thumbnailer: MediaThumbnailer, thumbnail: UIImage) {}
    func mediaThumbnailerDidFail(_ thumbnailer: MediaThumbnailer, error: Error) {}
}

extension VideoFile {
    var fileURL: URL { URL(fileURLWithPath: path) }
}
