import Foundation
import AVFoundation
import UIKit
import CryptoKit

/// 缩略图服务：AVAssetImageGenerator 截帧，缓存到 Thumbs 目录
/// （MobileVLCKit 无 MediaThumbnailer；AVFoundation 对 mp4/mov/m4v 有效，
///  mkv/avi 等容器不支持时返回 nil，UI 显示占位图）
final class ThumbnailService {
    static let shared = ThumbnailService()

    private var pending: [(video: VideoFile, completion: (URL?) -> Void)] = []
    private var isRunning = false
    private let queue = DispatchQueue(label: "zflo.thumbnail", qos: .userInitiated)

    private init() {}

    /// 用 SHA256 做缓存文件名，避免 URL/路径里的特殊字符与超长文件名
    private func cacheKey(for video: VideoFile) -> String {
        let digest = SHA256.hash(data: Data(video.id.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func thumbURL(for video: VideoFile) -> URL? {
        let path = FileSystem.thumbPath(for: cacheKey(for: video))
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
        let dest = FileSystem.thumbPath(for: cacheKey(for: video))
        // 仅本地文件可截帧（网络流走远程封面，不在这里）
        guard !video.isSource else { return nil }
        let access = FileSystem.beginAccess(for: video.path)
        defer { access.stop() }
        let fileURL = access.url
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }

        let asset = AVAsset(url: fileURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 0)
        let time = CMTime(seconds: 1.0, preferredTimescale: 600)
        do {
            let cgImage = try generator.copyCGImage(at: time, actualTime: nil)
            let image = UIImage(cgImage: cgImage)
            guard let data = image.jpegData(compressionQuality: 0.8) else { return nil }
            try data.write(to: dest)
            return dest
        } catch {
            return nil
        }
    }
}

extension VideoFile {
    var fileURL: URL { URL(fileURLWithPath: path) }
}
