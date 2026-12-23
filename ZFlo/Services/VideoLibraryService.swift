import Foundation

/// 视频库服务：目录扫描、增量索引、搜索、分类（对标 VideoScanner + shared/search）
final class VideoLibraryService {
    static let shared = VideoLibraryService()

    static let videoExtensions: Set<String> = [".mp4", ".avi", ".mkv", ".mov", ".ts", ".m2ts", ".mts", ".vob", ".wmv", ".flv", ".webm", ".m4v", ".mpg", ".mpeg", ".3gp", ".3g2", ".rmvb", ".rm", ".asf", ".ogv", ".divx"]
    static let subtitleExtensions: Set<String> = [".srt", ".ass", ".ssa", ".vtt", ".sub"]

    private init() {}

    // MARK: - 扫描

    /// 递归扫描媒体库目录，返回发现的视频文件元数据
    func scanLibrary(folder: URL? = nil) -> [VideoFile] {
        scanLibraryResult(folder: folder).videos
    }

    /// 扫描并区分「目录为空」与「枚举失败」。失败时调用方不应删除旧条目。
    func scanLibraryResult(folder: URL? = nil) -> (videos: [VideoFile], success: Bool) {
        let root = folder ?? FileSystem.mediaDir
        let fm = FileManager.default
        var hadError = false
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in
                hadError = true
                return true
            }
        ) else {
            return ([], false)
        }

        var results: [VideoFile] = []
        let now = Date().timeIntervalSince1970

        for case let url as URL in enumerator {
            // 跳过所有缓存/缩略图/下载临时分片目录（防止 .ts 缓存分片被当成独立视频）
            let relPath = url.path.replacingOccurrences(of: root.path + "/", with: "")
            let components = relPath.split(separator: "/")
            let dirName = (relPath as NSString).deletingLastPathComponent
            let dirParts = dirName.isEmpty ? [] : dirName.split(separator: "/")
            if dirParts.contains(where: { comp in
                comp == "HLSCache" || comp == "Thumbs" || comp.hasSuffix("-segs") || comp.hasPrefix(".")
            }) {
                continue
            }
            // 若当前项本身就是缓存目录，跳过其子树
            let lastComp = components.last.map(String.init) ?? ""
            if lastComp == "HLSCache" || lastComp.hasSuffix("-segs") || lastComp == "Thumbs" {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                    enumerator.skipDescendants()
                }
                continue
            }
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
        return (results, !hadError)
    }

    /// 增量同步：扫描 Media + 已授权文件夹；新文件入库、消失的文件移除。
    /// 无法访问的文件夹（书签失效/未挂载）不会误删已有条目。
    func syncLibrary() {
        Database.shared.purgeCacheVideoRecords()
        let fm = FileManager.default
        let existing = Database.shared.allVideos().filter { !$0.isSource }
        let existingByPath = Dictionary(uniqueKeysWithValues: existing.map { ($0.path, $0) })

        var scannedByPath: [String: VideoFile] = [:]
        var accessibleRoots: [String] = []

        // 1) Documents 根目录：Files/Finder 直接拖入的文件、Downloads、Media 都在这里。
        //    不能只扫 Media，否则用户从 Files 拖进 ZFlo 根目录的视频永远不会出现在库里。
        let documentsScan = scanLibraryResult(folder: FileSystem.documents)
        if documentsScan.success {
            accessibleRoots.append(FileSystem.documents.path)
        }
        for video in documentsScan.videos {
            scannedByPath[video.path] = video
        }

        // 2) 外部已授权文件夹（逐个开启 security scope 扫描）
        var folders = FileSystem.loadFolders()
        var foldersChanged = false
        for index in folders.indices {
            let folder = folders[index]
            guard let url = FileSystem.resolveBookmark(folder.bookmark) else { continue }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            // 书签失效/文件提供器未挂载时不要扫描，更不能把该目录下的库条目删掉
            guard accessing else { continue }
            guard fm.fileExists(atPath: url.path) else { continue }

            // 文件夹被移动：更新书签路径并清掉旧路径下的库条目
            if url.path != folder.path {
                Database.shared.deleteLocalVideos(underPath: folder.path)
                folders[index].path = url.path
                folders[index].name = url.lastPathComponent.isEmpty ? folder.name : url.lastPathComponent
                if let newBookmark = try? url.bookmarkData(options: [],
                                                           includingResourceValuesForKeys: nil,
                                                           relativeTo: nil) {
                    folders[index].bookmark = newBookmark
                }
                foldersChanged = true
            }

            let result = scanLibraryResult(folder: url)
            if result.success {
                accessibleRoots.append(url.path)
            }
            for video in result.videos {
                scannedByPath[video.path] = video
            }
        }
        if foldersChanged { FileSystem.saveFolders(folders) }

        // 3) 删除确实不存在的本地文件（只限本次成功扫描的根目录）
        for old in existing where scannedByPath[old.path] == nil {
            let underAccessibleRoot = accessibleRoots.contains { root in
                old.path == root || old.path.hasPrefix(root + "/")
            }
            if underAccessibleRoot {
                Database.shared.deleteVideo(path: old.path)
            }
        }

        // 4) 新增 / 更新
        for video in scannedByPath.values {
            if let old = existingByPath[video.path] {
                var merged = video
                merged.lastPosition = old.lastPosition
                merged.lastPlayed = old.lastPlayed
                merged.isFavorite = old.isFavorite
                merged.duration = old.duration
                merged.width = old.width
                merged.height = old.height
                merged.codec = old.codec
                merged.bitrate = old.bitrate
                merged.thumbnail = old.thumbnail
                merged.rating = old.rating
                merged.tags = old.tags
                Database.shared.upsertVideo(merged)
            } else {
                Database.shared.upsertVideo(video)
                // 新文件后台补媒体信息
                Task.detached(priority: .utility) {
                    if let info = await MediaInfoService.shared.probe(url: URL(fileURLWithPath: video.path)) {
                        if var updated = Database.shared.video(path: video.path) {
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
    }

    /// 移除已授权文件夹：删书签 + 删该目录下的库条目（不碰真实文件）
    func removeFolder(id: String) {
        guard let folder = FileSystem.folder(id: id) else { return }
        FileSystem.removeFolder(id: id)
        Database.shared.deleteLocalVideos(underPath: folder.path)
    }

    // MARK: - 分类树（对标 scanCategories）

    struct CategoryNode {
        let id: String
        let name: String
        let path: String
        var children: [CategoryNode]
        var count: Int
    }

    /// 按文件夹聚合为树。roots 为媒体库根目录（Media + 已授权文件夹），
    /// 中间目录即使没有直接视频也会出现在树里，count 为包含子目录的总数。
    func buildCategoryTree(videos: [VideoFile], roots: [String] = []) -> [CategoryNode] {
        var directCounts: [String: Int] = [:]
        var allFolders = Set<String>(roots)

        for v in videos where !v.isSource {
            let folder = v.folderPath
            guard !folder.isEmpty else { continue }
            directCounts[folder, default: 0] += 1
            allFolders.insert(folder)

            // 向上补中间目录，但不要越过已知根目录
            var current = folder
            while true {
                let parent = (current as NSString).deletingLastPathComponent
                guard !parent.isEmpty, parent != current else { break }
                if roots.contains(current) { break }
                allFolders.insert(parent)
                current = parent
                if roots.contains(current) { break }
            }
        }

        var nodes: [String: CategoryNode] = [:]
        for folder in allFolders {
            let name = (folder as NSString).lastPathComponent
            nodes[folder] = CategoryNode(
                id: folder,
                name: name.isEmpty ? folder : name,
                path: folder,
                children: [],
                count: directCounts[folder] ?? 0
            )
        }

        // 先建立 parent → children 关系，再从根递归组装。
        // 不能边遍历边把 node 副本塞进 rootNodes：父目录先处理时子目录还没挂上，
        // 之后对字典的修改不会反映到已经拷贝出去的 node 上。
        var childrenMap: [String: [String]] = [:]
        var rootPaths: [String] = []
        for folder in allFolders {
            let parent = (folder as NSString).deletingLastPathComponent
            if allFolders.contains(parent), !roots.contains(folder) {
                childrenMap[parent, default: []].append(folder)
            } else {
                rootPaths.append(folder)
            }
        }

        func buildNode(_ path: String) -> CategoryNode {
            guard var node = nodes[path] else {
                return CategoryNode(id: path, name: (path as NSString).lastPathComponent,
                                    path: path, children: [], count: 0)
            }
            let childPaths = (childrenMap[path] ?? [])
                .sorted { NaturalCompare.compare(($0 as NSString).lastPathComponent,
                                                 ($1 as NSString).lastPathComponent) < 0 }
            node.children = childPaths.map { buildNode($0) }
            node.count = (directCounts[path] ?? 0) + node.children.reduce(0) { $0 + $1.count }
            return node
        }

        return rootPaths
            .map { buildNode($0) }
            .sorted { NaturalCompare.compare($0.name, $1.name) < 0 }
    }

    func videos(inFolder path: String, all videos: [VideoFile], recursive: Bool = true) -> [VideoFile] {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        return videos.filter { video in
            guard !video.isSource else { return false }
            return video.folderPath == path || (recursive && video.folderPath.hasPrefix(prefix))
        }.sorted { NaturalCompare.compare($0.name, $1.name) < 0 }
    }

    func subfolders(of path: String, videos: [VideoFile], roots: [String]) -> [CategoryNode] {
        let tree = buildCategoryTree(videos: videos, roots: roots)
        func find(_ nodes: [CategoryNode]) -> CategoryNode? {
            for node in nodes {
                if node.path == path { return node }
                if let child = find(node.children) { return child }
            }
            return nil
        }
        return find(tree)?.children ?? []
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
        if video.isSource {
            // 源视频：同源条目按批次/序号排序，作为自动连播队列
            let same = videos.filter { $0.isSource && $0.sourceId == video.sourceId }
            if same.count > 1 {
                return same.sorted {
                    let b1 = $0.sourceBatch ?? 0, b2 = $1.sourceBatch ?? 0
                    if b1 != b2 { return b1 < b2 }
                    let o1 = $0.sourceOrder ?? 0, o2 = $1.sourceOrder ?? 0
                    if o1 != o2 { return o1 < o2 }
                    return NaturalCompare.compare($0.name, $1.name) < 0
                }
            }
            return [video]
        }
        let folder = video.folderPath
        guard !folder.isEmpty else { return [video] }
        let same = videos.filter { !$0.isSource && $0.folderPath == folder }
        return same.sorted { NaturalCompare.compare($0.name, $1.name) < 0 }
    }
}
