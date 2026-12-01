import Foundation

/// 视频库服务：目录扫描、增量索引、搜索、分类（对标 VideoScanner + shared/search）
final class VideoLibraryService {
    static let shared = VideoLibraryService()

    static let videoExtensions: Set<String> = [".mp4", ".avi", ".mkv", ".mov", ".ts", ".wmv", ".flv", ".webm", ".m4v", ".mpg", ".mpeg"]
    static let subtitleExtensions: Set<String> = [".srt", ".ass", ".ssa", ".vtt", ".sub"]

    private init() {}

    // MARK: - 扫描

    /// 递归扫描媒体库目录，返回发现的视频文件元数据
    func scanLibrary(folder: URL? = nil) -> [VideoFile] {
        let root = folder ?? FileSystem.mediaDir
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: root,
                                             includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey],
                                             options: [.skipsHiddenFiles]) else { return [] }

        var results: [VideoFile] = []
        let now = Date().timeIntervalSince1970

        for case let url as URL in enumerator {
            let ext = url.pathExtension.lowercased()
            guard Self.videoExtensions.contains("." + ext) else { continue }

            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            let modDate = (values?.contentModificationDate?.timeIntervalSince1970) ?? now
            let createDate = (values?.creationDate?.timeIntervalSince1970) ?? modDate
            let folderPath = url.deletingLastPathComponent().path

            let video = VideoFile(
                id: url.path,
                name: url.deletingPathExtension().lastPathComponent,
                path: url.path,
                size: size,
                `extension`: "." + ext,
                folderPath: folderPath,
                createdAt: createDate,
                lastPlayed: nil,
                lastPosition: nil
            )
            results.append(video)
        }
        return results
    }

    /// 增量同步：新文件入库、消失的文件移除（按 path 比对）
    func syncLibrary() {
        let scanned = scanLibrary()
        let existing = Database.shared.allVideos().filter { !$0.isSource }
        let scannedPaths = Set(scanned.map(\.path))
        let existingPaths = Set(existing.map(\.path))

        // 删除已不存在的
        let gone = existingPaths.subtracting(scannedPaths)
        for p in gone { Database.shared.deleteVideo(path: p) }

        // 新增/更新（缺时长/尺寸的新文件后台探测一次）
        for v in scanned where !existingPaths.contains(v.path) {
            var merged = v
            if let old = existing.first(where: { $0.path == v.path }) {
                merged.lastPosition = old.lastPosition
                merged.lastPlayed = old.lastPlayed
                merged.isFavorite = old.isFavorite
            }
            Database.shared.upsertVideo(merged)
            // 异步补齐媒体信息
            Task.detached(priority: .utility) {
                if let info = MediaInfoService.shared.probe(url: URL(fileURLWithPath: v.path)) {
                    var updated = Database.shared.video(path: v.path)
                    if var updated {
                        updated.duration = info.duration
                        updated.width = info.width
                        updated.height = info.height
                        updated.codec = info.codec
                        updated.bitrate = info.bitrate
                        Database.shared.upsertVideo(updated)
                    }
                }
            }
        }
    }

    // MARK: - 分类树（对标 scanCategories）

    struct CategoryNode {
        let id: String
        let name: String
        let path: String
        var children: [CategoryNode]
        var count: Int
    }

    func buildCategoryTree(videos: [VideoFile]) -> [CategoryNode] {
        // 按 folderPath 聚合成树
        var folderCounts: [String: Int] = [:]
        for v in videos where !v.isSource {
            folderCounts[v.folderPath, default: 0] += 1
        }
        let folders = folderCounts.keys.sorted()

        // 组装目录树（前缀分组）
        var roots: [CategoryNode] = []
        var nodes: [String: CategoryNode] = [:]
        for folder in folders {
            let name = (folder as NSString).lastPathComponent.isEmpty ? folder : (folder as NSString).lastPathComponent
            nodes[folder] = CategoryNode(id: folder, name: name, path: folder, children: [], count: folderCounts[folder] ?? 0)
        }
        for folder in folders {
            guard let node = nodes[folder] else { continue }
            let parent = (folder as NSString).deletingLastPathComponent
            if let parentNode = nodes[parent] {
                // 父目录已存在则挂上去
                nodes[parent]?.children.append(node)
            } else {
                roots.append(node)
            }
        }
        return roots
    }

    // MARK: - 搜索（对齐 shared/search.ts searchVideosInLibrary）

    func search(query: String, videos: [VideoFile], tags: [Tag]) -> [VideoFile] {
        guard !query.isEmpty else { return videos }
        let q = query.trimmingCharacters(in: .whitespaces)

        struct Match {
            let video: VideoFile
            let score: Int
        }

        let matchedTag = tags.first { tag in
            tag.name.lowercased() == q.lowercased() || Pinyin.fuzzyMatch(text: tag.name, query: q)
        }

        var matches: [Match] = []
        for v in videos {
            var score = 0
            if let tag = matchedTag, v.tags.contains(tag.id) {
                score = Pinyin.calculateFuzzyScore(text: tag.name, query: q) * 2
            }
            if Pinyin.fuzzyMatch(text: v.name, query: q) {
                let nameScore = Pinyin.calculateFuzzyScore(text: v.name, query: q)
                if nameScore > score { score = nameScore }
            }
            if Pinyin.fuzzyMatch(text: (v.folderPath as NSString).lastPathComponent, query: q) {
                let folderScore = Pinyin.calculateFuzzyScore(text: (v.folderPath as NSString).lastPathComponent, query: q) * 11 / 10
                if folderScore > score { score = folderScore }
            }
            if let sourceName = v.sourceName, Pinyin.fuzzyMatch(text: sourceName, query: q) {
                let sourceScore = Pinyin.calculateFuzzyScore(text: sourceName, query: q) * 9 / 10
                if sourceScore > score { score = sourceScore }
            }
            if score > 0 { matches.append(Match(video: v, score: score)) }
        }

        return matches.sorted { $0.score > $1.score }.map(\.video)
    }

    // MARK: - 播放队列（对齐 videoQueue.ts buildQueueForVideo）

    func queueFor(video: VideoFile, in videos: [VideoFile]) -> [VideoFile] {
        let folder = video.folderPath
        guard !folder.isEmpty else { return [] }
        let same = videos.filter { !$0.isSource && $0.folderPath == folder }
        return same.sorted { NaturalCompare.compare($0.name, $1.name) < 0 }
    }
}
