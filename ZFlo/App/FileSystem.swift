import Foundation

/// 沙盒目录布局
/// - Documents/Media/         导入的媒体文件（复制进来，security-scoped URL 重启失效）
/// - Documents/Thumbs/        缩略图缓存（VLC 截帧）
/// - Documents/Downloads/     下载任务输出
/// - Library/Application Support/zflo.db   GRDB 数据库
enum FileSystem {
    static func setup() {
        let fm = FileManager.default
        for dir in [mediaDir, thumbsDir, downloadsDir] {
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
        }
        // 旧版数据库路径兼容
        _ = dbDir
    }

    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var dbDir: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ZFlo", isDirectory: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    static var dbURL: URL { dbDir.appendingPathComponent("zflo.db") }

    static var mediaDir: URL {
        documents.appendingPathComponent("Media", isDirectory: true)
    }

    static var thumbsDir: URL {
        documents.appendingPathComponent("Thumbs", isDirectory: true)
    }

    static var downloadsDir: URL {
        documents.appendingPathComponent("Downloads", isDirectory: true)
    }

    static func thumbPath(for videoID: String) -> URL {
        thumbsDir.appendingPathComponent("\(videoID).jpg")
    }

    /// 导入文件：把外部 URL 复制进媒体库，返回新路径（失败返回 nil）
    static func importFile(from src: URL, originalName: String) -> URL? {
        let fm = FileManager.default
        // 同名冲突加序号
        var dest = mediaDir.appendingPathComponent(originalName)
        var counter = 1
        while fm.fileExists(atPath: dest.path) {
            let ext = dest.pathExtension
            let base = String(dest.deletingPathExtension().lastPathComponent)
            let newName = "\(base) (\(counter)).\(ext)"
            dest = mediaDir.appendingPathComponent(newName)
            counter += 1
        }
        do {
            try fm.copyItem(at: src, to: dest)
            return dest
        } catch {
            return nil
        }
    }
}
