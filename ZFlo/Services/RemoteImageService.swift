import Foundation
import UIKit
import CryptoKit

/// 源视频封面加载：采集站封面普遍带 Referer 防盗链，统一走 HTTPClient（含代理设置），
/// 内存 + 磁盘双缓存，列表滚动不重复下载。
final class RemoteImageService {
    static let shared = RemoteImageService()

    private let memory = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var inflight: [String: Task<UIImage?, Never>] = [:]

    private init() {
        memory.countLimit = 300
        // 限制缓存总字节数（约 64MB），避免高分辨率海报撑爆内存导致系统杀进程
        memory.totalCostLimit = 64 * 1024 * 1024
    }

    private func key(for url: String) -> String {
        let digest = SHA256.hash(data: Data(url.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func diskPath(for url: String) -> URL {
        FileSystem.thumbsDir.appendingPathComponent("remote-\(key(for: url)).img")
    }

    /// 纯内存同步快路径（可在主线程首帧直接调用，绝不碰磁盘）
    func cachedMemoryImage(for url: String) -> UIImage? {
        guard !url.isEmpty else { return nil }
        return memory.object(forKey: url as NSString)
    }

    func cachedImage(for url: String) -> UIImage? {
        if let m = cachedMemoryImage(for: url) { return m }
        guard !url.isEmpty else { return nil }
        let path = diskPath(for: url)
        guard let image = Self.downsampleImage(at: path, maxPixel: 480) else { return nil }
        memory.setObject(image, forKey: url as NSString, cost: image.jpegCost)
        return image
    }

    /// 磁盘缓存异步读取 + 下采样解码，避免在主线程同步读几 MB 原图
    func cachedImageAsync(for url: String) async -> UIImage? {
        if let m = cachedMemoryImage(for: url) { return m }
        guard !url.isEmpty else { return nil }
        let path = diskPath(for: url)
        let image: UIImage? = await Task.detached(priority: .userInitiated) {
            Self.downsampleImage(at: path, maxPixel: 480)
        }.value
        if let image {
            memory.setObject(image, forKey: url as NSString, cost: image.jpegCost)
        }
        return image
    }

    static func downsampleImage(at url: URL, maxPixel: Int) -> UIImage? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            return UIImage(data: data)
        }
        let opts = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ] as CFDictionary
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cg)
    }

    func image(for url: String, referer: String? = nil) async -> UIImage? {
        let raw = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.hasPrefix("http://") || raw.hasPrefix("https://") else { return nil }
        if let cached = cachedMemoryImage(for: raw) { return cached }
        if let diskCached = await cachedImageAsync(for: raw) { return diskCached }

        // 原子 check-and-insert：消除先读后写之间的竞态导致同一 URL 并发下载两次
        let task: Task<UIImage?, Never> = lock.withLock {
            if let existing = inflight[raw] { return existing }
            let t = Task.detached(priority: .utility) { [weak self] () -> UIImage? in
                guard let self else { return nil }
                do {
                    let resp = try await HTTPClient.shared.request(
                        url: raw,
                        headers: ["Accept": "image/avif,image/webp,image/apng,image/*,*/*;q=0.8"],
                        timeout: 12,
                        referer: referer
                    )
                    guard (200..<300).contains(resp.status), let image = UIImage(data: resp.data) else { return nil }
                    self.memory.setObject(image, forKey: raw as NSString, cost: image.jpegCost)
                    try? resp.data.write(to: self.diskPath(for: raw), options: .atomic)
                    return image
                } catch {
                    return nil
                }
            }
            inflight[raw] = t
            return t
        }

        let image = await task.value
        lock.withLock { inflight.removeValue(forKey: raw) }
        return image
    }
}

private extension UIImage {
    var jpegCost: Int {
        Int(size.width * size.height * 4)
    }
}
