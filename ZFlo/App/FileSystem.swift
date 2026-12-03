import Foundation

/// 沙盒目录布局
/// - Documents/Media/         导入的媒体文件（复制进来，security-scoped URL 重启失效）
/// - Documents/Thumbs/        缩略图缓存（VLC 截帧）
/// - Documents/Downloads/     下载任务输出
/// - Library/Application Support/zflo.db   GRDB 数据库
/// - Library/Application Support/folders.json  已授权的媒体文件夹书签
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

    static var foldersFileURL: URL {
        dbDir.appendingPathComponent("folders.json")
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

    // MARK: - 已授权文件夹（安全作用域书签）

    static func loadFolders() -> [LibraryFolder] {
        guard let data = try? Data(contentsOf: foldersFileURL),
              let list = try? JSONDecoder().decode([LibraryFolder].self, from: data) else {
            return []
        }
        return list
    }

    static func saveFolders(_ folders: [LibraryFolder]) {
        guard let data = try? JSONEncoder().encode(folders) else { return }
        try? data.write(to: foldersFileURL, options: .atomic)
    }

    static func resolveBookmark(_ data: Data) -> URL? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data,
                                 options: [],
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else { return nil }
        return url
    }

    /// 添加一个外部媒体文件夹：保存书签，重启后仍可扫描/播放。
    /// 书签创建失败时返回 nil，由调用方决定是否退化为复制。
    @discardableResult
    static func addFolder(from url: URL) -> LibraryFolder? {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        guard let bookmark = try? url.bookmarkData(options: [],
                                                   includingResourceValuesForKeys: nil,
                                                   relativeTo: nil) else {
            return nil
        }
        let resolved = resolveBookmark(bookmark) ?? url
        var folders = loadFolders()
        if let existing = folders.first(where: { $0.path == resolved.path }) {
            return existing
        }
        let folder = LibraryFolder(
            id: UUID().uuidString,
            name: resolved.lastPathComponent.isEmpty ? "媒体文件夹" : resolved.lastPathComponent,
            path: resolved.path,
            bookmark: bookmark,
            addedAt: Date().timeIntervalSince1970
        )
        folders.append(folder)
        saveFolders(folders)
        return folder
    }

    static func removeFolder(id: String) {
        var folders = loadFolders()
        folders.removeAll { $0.id == id }
        saveFolders(folders)
    }

    static func folder(id: String) -> LibraryFolder? {
        loadFolders().first { $0.id == id }
    }

    /// 文件是否位于应用沙盒内（Media/Downloads/Thumbs），不需要安全作用域
    static func isInsideSandbox(_ path: String) -> Bool {
        path.hasPrefix(documents.path)
    }

    /// 播放/扫描前获取文件访问权限。外部文件夹通过书签开启 security scope。
    static func beginAccess(for path: String) -> PlaybackAccess {
        let fileURL = URL(fileURLWithPath: path)
        guard !isInsideSandbox(path) else {
            return PlaybackAccess(url: fileURL, scopedURL: nil, didStart: false, requiresScope: false)
        }
        for folder in loadFolders() {
            guard path == folder.path || path.hasPrefix(folder.path + "/") else { continue }
            if let scoped = resolveBookmark(folder.bookmark) {
                let started = scoped.startAccessingSecurityScopedResource()
                return PlaybackAccess(url: fileURL, scopedURL: scoped, didStart: started, requiresScope: true)
            }
        }
        // 外部路径但找不到书签：明确标记授权失败，播放器给出可操作的错误
        return PlaybackAccess(url: fileURL, scopedURL: nil, didStart: false, requiresScope: true)
    }

    /// 把外部文件夹完整复制进 Media（书签不可用时的兜底），保留相对目录结构
    @discardableResult
    static func copyFolderContents(from src: URL, folderName: String) -> Int {
        let fm = FileManager.default
        var destRoot = mediaDir.appendingPathComponent(folderName, isDirectory: true)
        var counter = 1
        while fm.fileExists(atPath: destRoot.path) {
            destRoot = mediaDir.appendingPathComponent("\(folderName) (\(counter))", isDirectory: true)
            counter += 1
        }
        guard let enumerator = fm.enumerator(at: src,
                                             includingPropertiesForKeys: [.isRegularFileKey],
                                             options: [.skipsHiddenFiles]) else { return 0 }
        var copied = 0
        for case let fileURL as URL in enumerator {
            guard (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let rel = fileURL.path.replacingOccurrences(of: src.path + "/", with: "")
            let dest = destRoot.appendingPathComponent(rel)
            do {
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: fileURL, to: dest)
                copied += 1
            } catch {
                continue
            }
        }
        return copied
    }

    /// 递归计算目录占用
    static func directorySize(_ url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: url,
                                                              includingPropertiesForKeys: keys,
                                                              options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }
}

/// 一次文件访问令牌：外部文件夹需要 stopAccessingSecurityScopedResource
struct PlaybackAccess {
    let url: URL
    let scopedURL: URL?
    let didStart: Bool
    let requiresScope: Bool

    var authorized: Bool { !requiresScope || didStart }

    func stop() {
        guard didStart, let scopedURL else { return }
        scopedURL.stopAccessingSecurityScopedResource()
    }
}
