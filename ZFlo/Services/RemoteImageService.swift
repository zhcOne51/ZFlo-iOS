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
    }

    private func key(for url: String) -> String {
        let digest = SHA256.hash(data: Data(url.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func diskPath(for url: String) -> URL {
        FileSystem.thumbsDir.appendingPathComponent("remote-\(key(for: url)).img")
    }

    func cachedImage(for url: String) -> UIImage? {
        guard !url.isEmpty else { return nil }
        if let image = memory.object(forKey: url as NSString) { return image }
        let path = diskPath(for: url)
        if let data = try? Data(contentsOf: path), let image = UIImage(data: data) {
            memory.setObject(image, forKey: url as NSString)
            return image
        }
        return nil
    }

    func image(for url: String, referer: String? = nil) async -> UIImage? {
        let raw = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.hasPrefix("http://") || raw.hasPrefix("https://") else { return nil }
        if let cached = cachedImage(for: raw) { return cached }

        lock.lock()
        if let task = inflight[raw] {
            lock.unlock()
            return await task.value
        }
        let task = Task<UIImage?, Never> { [weak self] in
            guard let self else { return nil }
            do {
                let resp = try await HTTPClient.shared.request(
                    url: raw,
                    headers: ["Accept": "image/avif,image/webp,image/apng,image/*,*/*;q=0.8"],
                    timeout: 12,
                    referer: referer
                )
                guard (200..<300).contains(resp.status), let image = UIImage(data: resp.data) else { return nil }
                self.memory.setObject(image, forKey: raw as NSString)
                try? resp.data.write(to: self.diskPath(for: raw), options: .atomic)
                return image
            } catch {
                return nil
            }
        }
        inflight[raw] = task
        lock.unlock()

        let image = await task.value
        lock.lock()
        inflight.removeValue(forKey: raw)
        lock.unlock()
        return image
    }
}
