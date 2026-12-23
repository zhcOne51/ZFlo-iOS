import Foundation
import GRDB

/// GRDB 数据库单例 + 迁移
final class Database {
    static let shared = Database()

    // 用 DatabasePool（WAL 模式）替代单连接 DatabaseQueue：
    // 后台源刷新大批写事务执行时，UI 主线程的 dbQueue.read 走独立只读快照连接，
    // 不再需要排在写事务后面干等（这是片源刷新/翻页时 App 频繁卡死的主因之一）。
    // 所有读统一走 unsafeReentrantRead：当调用链已在 read/write 闭包内时自动复用当前连接，
    // 避免 GRDB 默认 read 的 "Database methods are not reentrant" 崩溃。
    // 注意：禁止在 write 闭包内调用 Database.shared 的写方法（write 不可重入）。
    private(set) var dbQueue: DatabasePool!

    // 全表快照缓存：videos 与 sources 分开失效（刷新源只动 videos/少量 sources 字段），
    // 并加 0.8s 短 TTL 吸收高频写入风暴；代次校验防止慢读回填覆盖新缓存。
    private let snapshotLock = NSLock()
    private var videosGeneration = 0
    private var sourcesGeneration = 0
    private var cachedAllVideos: (gen: Int, at: TimeInterval, value: [VideoFile])?
    private var cachedAllSources: (gen: Int, at: TimeInterval, value: [SourceItem])?
    private let snapshotTTL: TimeInterval = 0.8

    private func invalidateVideosSnapshot() {
        snapshotLock.lock()
        videosGeneration &+= 1
        cachedAllVideos = nil
        snapshotLock.unlock()
    }

    private func invalidateSourcesSnapshot() {
        snapshotLock.lock()
        sourcesGeneration &+= 1
        cachedAllSources = nil
        snapshotLock.unlock()
    }

    private static func makeConfiguration() -> Configuration {
        var config = Configuration()
        config.journalMode = .wal
        // busy timeout 缩短到 0.6s，避免协作池/调用线程在写冲突时原地干等 2 秒以上
        config.busyMode = .timeout(0.6)
        return config
    }

    /// 全局唯一后台写队列：所有非主线程的批量源写库都汇入此串行队列，避免多源并发写锁互相抢
    static let serialWriteQueue = DispatchQueue(label: "zflo.db.serial.write", qos: .utility)

    /// 把源解析或批量写操作放到专用 GCD 队列执行（不占用 Swift cooperative 线程池！）
    static func runOffCooperative<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            serialWriteQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private static func openPool() -> DatabasePool {
        if let pool = try? DatabasePool(path: FileSystem.dbURL.path, configuration: makeConfiguration()) {
            return pool
        }
        // DatabasePool 强制 WAL 且要求多连接共享同一磁盘文件，不能用 ":memory:"：
        // 磁盘原库打不开时回退临时目录磁盘库。
        let fallback = FileManager.default.temporaryDirectory.appendingPathComponent("zflo-fallback.sqlite")
        do {
            return try DatabasePool(path: fallback.path, configuration: makeConfiguration())
        } catch {
            fatalError("ZFlo 无法打开任何数据库文件: \(error)")
        }
    }

    private init() {
        dbQueue = Self.openPool()
    }

    func migrate() {
        if dbQueue == nil { dbQueue = Self.openPool() }
        do {
        try dbQueue.write { db in
            if (try? db.tableExists("videos")) != true {
                try db.create(table: "videos") { t in
                    t.column("id", .text).primaryKey()
                    t.column("name", .text).notNull().indexed()
                    t.column("path", .text).notNull().unique()
                    t.column("size", .integer).notNull().defaults(to: 0)
                    t.column("extension", .text).notNull()
                    t.column("folderPath", .text).notNull().indexed()
                    t.column("duration", .double)
                    t.column("width", .integer)
                    t.column("height", .integer)
                    t.column("codec", .text)
                    t.column("bitrate", .integer)
                    t.column("fps", .double)
                    t.column("createdAt", .double)
                    t.column("lastPlayed", .double).indexed()
                    t.column("lastPosition", .double)
                    t.column("isFavorite", .boolean).notNull().defaults(to: false)
                    t.column("rating", .integer)
                    t.column("tags", .text)          // JSON 数组
                    t.column("thumbnail", .text)
                    t.column("sourceId", .text).indexed()
                    t.column("sourceName", .text)
                    t.column("sourceType", .text)
                    t.column("networkUrl", .text)
                    t.column("isHls", .boolean).notNull().defaults(to: false)
                    t.column("isDash", .boolean).notNull().defaults(to: false)
                    t.column("referer", .text)
                    t.column("userAgent", .text)
                    t.column("remarks", .text)
                    t.column("resolutionLabel", .text)
                    t.column("sourceItemId", .text)
                    t.column("sourceBatch", .integer)
                    t.column("sourceOrder", .integer)
                    t.column("dedupeKey", .text).indexed()
                }
            }
            if (try? db.tableExists("sources")) != true {
                try db.create(table: "sources") { t in
                    t.column("id", .text).primaryKey()
                    t.column("name", .text).notNull()
                    t.column("type", .text).notNull().defaults(to: "vod")
                    t.column("url", .text).notNull().unique()
                    t.column("group", .text).notNull().defaults(to: "")
                    t.column("protocol", .text)
                    t.column("enabled", .boolean).notNull().defaults(to: true)
                    t.column("status", .text).notNull().defaults(to: "idle")
                    t.column("lastUpdated", .double).notNull().defaults(to: 0)
                    t.column("itemCount", .integer).notNull().defaults(to: 0)
                    t.column("lastError", .text)
                    t.column("priority", .integer).notNull().defaults(to: 0)
                    t.column("parserOverride", .text)
                    t.column("headers", .text)       // JSON dict
                    t.column("refreshInterval", .integer).notNull().defaults(to: 0)
                    t.column("remark", .text)
                    t.column("origin", .text).notNull().defaults(to: "manual")
                    t.column("originSourceId", .text)
                    t.column("subscriptionKey", .text)
                    t.column("pageCursor", .text)    // JSON
                    t.column("createdAt", .double).notNull().defaults(to: 0)
                    t.column("updatedAt", .double).notNull().defaults(to: 0)
                }
            }
            if (try? db.tableExists("playlists")) != true {
                try db.create(table: "playlists") { t in
                    t.column("id", .text).primaryKey()
                    t.column("name", .text).notNull()
                    t.column("description", .text)
                    t.column("cover", .text)
                    t.column("createdAt", .double).notNull()
                    t.column("updatedAt", .double).notNull()
                }
                try db.create(table: "playlist_items") { t in
                    t.column("playlistId", .text).notNull().indexed()
                    t.column("videoPath", .text).notNull()
                    t.column("sortOrder", .integer).notNull().defaults(to: 0)
                    t.column("addedAt", .double).notNull()
                    t.primaryKey(["playlistId", "videoPath"])
                }
            }
            if (try? db.tableExists("favorites")) != true {
                try db.create(table: "favorites") { t in
                    t.column("path", .text).primaryKey()
                    t.column("name", .text).notNull()
                    t.column("addedAt", .double).notNull()
                    t.column("thumbnail", .text)
                    t.column("duration", .double)
                }
            }
            if (try? db.tableExists("tags")) != true {
                try db.create(table: "tags") { t in
                    t.column("id", .text).primaryKey()
                    t.column("name", .text).notNull().unique()
                    t.column("color", .text).notNull().defaults(to: "#5AC8FA")
                    t.column("createdAt", .double).notNull()
                }
            }
            if (try? db.tableExists("positions")) != true {
                try db.create(table: "positions") { t in
                    t.column("videoKey", .text).primaryKey()
                    t.column("name", .text).notNull()
                    t.column("position", .double).notNull().defaults(to: 0)
                    t.column("duration", .double)
                    t.column("updatedAt", .double).notNull().indexed()
                    t.column("isSource", .boolean).notNull().defaults(to: false)
                    t.column("networkUrl", .text)
                    t.column("referer", .text)
                    t.column("thumbnail", .text)
                }
            }
            if (try? db.tableExists("download_tasks")) != true {
                try db.create(table: "download_tasks") { t in
                    t.column("id", .text).primaryKey()
                    t.column("name", .text).notNull()
                    t.column("url", .text).notNull()
                    t.column("kind", .text).notNull()
                    t.column("destPath", .text).notNull()
                    t.column("totalSize", .integer).notNull().defaults(to: 0)
                    t.column("downloadedSize", .integer).notNull().defaults(to: 0)
                    t.column("status", .text).notNull().defaults(to: "queued")
                    t.column("referer", .text)
                    t.column("headers", .text)
                    t.column("segmentBitmap", .text).notNull().defaults(to: "")
                    t.column("errorText", .text)
                    t.column("createdAt", .double).notNull()
                    t.column("updatedAt", .double).notNull()
                }
            }
            if (try? db.tableExists("bookmarks")) != true {
                try db.create(table: "bookmarks") { t in
                    t.column("id", .text).primaryKey()
                    t.column("videoKey", .text).notNull().indexed()
                    t.column("time", .double).notNull()
                    t.column("label", .text).notNull().defaults(to: "")
                    t.column("createdAt", .double).notNull()
                    t.column("color", .text)
                }
            }
            if (try? db.tableExists("stats")) != true {
                try db.create(table: "stats") { t in
                    t.column("key", .text).primaryKey()
                    t.column("totalWatchTime", .double).notNull().defaults(to: 0)
                    t.column("videoWatchCount", .text).notNull().defaults(to: "{}")
                    t.column("videoWatchDuration", .text).notNull().defaults(to: "{}")
                    t.column("dailyStats", .text).notNull().defaults(to: "{}")
                    t.column("monthlyVideoWatch", .text).notNull().defaults(to: "{}")
                    t.column("lastUpdated", .double).notNull().defaults(to: 0)
                }
            }
            if (try? db.tableExists("search_history")) != true {
                try db.create(table: "search_history") { t in
                    t.column("id", .integer).primaryKey(autoincrement: true)
                    t.column("query", .text).notNull()
                    t.column("timestamp", .double).notNull()
                }
            }

            // 增量迁移：老版本数据库补列（CREATE TABLE IF NOT EXISTS 不会改已有表）
            try? Self.ensureColumn(db, table: "videos", column: "userAgent", type: "TEXT")
            try? Self.ensureColumn(db, table: "videos", column: "sourceBatch", type: "INTEGER")
            try? Self.ensureColumn(db, table: "videos", column: "sourceOrder", type: "INTEGER")
            try? Self.ensureColumn(db, table: "sources", column: "origin", type: "TEXT NOT NULL DEFAULT 'manual'")
            try? Self.ensureColumn(db, table: "sources", column: "originSourceId", type: "TEXT")
            try? Self.ensureColumn(db, table: "sources", column: "subscriptionKey", type: "TEXT")
            try? Self.ensureColumn(db, table: "sources", column: "pageCursor", type: "TEXT")
        }
        } catch {
            // 迁移失败：保持内存库可用；DEBUG 下打印方便定位
            #if DEBUG
            print("[Database] migrate failed: \(error)")
            #endif
        }
    }

    /// 给已有表补列（SQLite 不支持 IF NOT EXISTS ADD COLUMN）
    private static func ensureColumn(_ db: GRDB.Database, table: String, column: String, type: String) throws {
        let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(\(table))")
        let exists = columns.contains { row in
            (row["name"] as? String)?.caseInsensitiveCompare(column) == .orderedSame
        }
        guard !exists else { return }
        try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
    }

    // MARK: - 便捷写入

    func upsertVideo(_ v: VideoFile) {
        defer { invalidateVideosSnapshot() }
        try? dbQueue.write { db in
            // path 列带 UNIQUE：同一播放地址被多个源收录时，先让位给当前条目，
            // 否则 upsert 会因唯一约束失败（旧实现会静默丢整条记录）
            try db.execute(sql: "DELETE FROM videos WHERE path = ? AND id <> ?",
                           arguments: [v.path, v.id])
            try v.upsert(db)
        }
    }

    /// 批量写入（单事务）：先一次性查出冲突 path 的 id 批量删除，再逐条 upsert，避免上千次逐条 DELETE
    func upsertVideos(_ videos: [VideoFile]) {
        guard !videos.isEmpty else { return }
        defer { invalidateVideosSnapshot() }
        try? dbQueue.write { db in
            try Self.deleteConflictingPaths(db, videos: videos)
            for v in videos {
                try v.upsert(db)
            }
        }
    }

    /// 原子替换某个源的全部条目：先删旧、批量清理跨源同 path 冲突、再批量写入。
    @discardableResult
    func replaceVideos(ofSource sourceId: String, with videos: [VideoFile]) -> Bool {
        defer { invalidateVideosSnapshot() }
        var succeeded = false
        do {
            try dbQueue.write { db in
                try VideoFile.filter(Column("sourceId") == sourceId).deleteAll(db)
                try Self.deleteConflictingPaths(db, videos: videos)
                for v in videos {
                    try v.upsert(db)
                }
            }
            succeeded = true
        } catch {
            // 单条异常不应让整个源变 0 条：回退为逐条写入，跳过失败项
            #if DEBUG
            print("[Database] replaceVideos failed for \(sourceId): \(error)")
            #endif
            // 回退：分批事务 upsert，单批失败跳过而不是全表反复扫描；成功标志按真实事务结果统计
            for chunkStart in stride(from: 0, to: videos.count, by: 100) {
                let end = min(chunkStart + 100, videos.count)
                let chunk = Array(videos[chunkStart..<end])
                if let ok = try? dbQueue.write({ db -> Bool in
                    for v in chunk { try v.upsert(db) }
                    return true
                }), ok == true {
                    succeeded = true
                }
            }
        }
        return succeeded
    }

    private static func deleteConflictingPaths(_ db: GRDB.Database, videos: [VideoFile]) throws {
        guard !videos.isEmpty else { return }
        // 一次拉取全部 (id, path) 在内存比对，比逐条 SQL 查冲突快得多
        let rows = try Row.fetchAll(db, sql: "SELECT id, path FROM videos")
        var pathToExistingID: [String: String] = [:]
        for row in rows {
            if let p = row["path"] as? String, let i = row["id"] as? String {
                pathToExistingID[p] = i
            }
        }
        var conflictingIDs = Set<String>()
        for v in videos {
            if let existingID = pathToExistingID[v.path], existingID != v.id {
                conflictingIDs.insert(existingID)
            }
        }
        guard !conflictingIDs.isEmpty else { return }
        let ids = Array(conflictingIDs)
        // SQLite 单条语句变量上限保护：按 400 个一批删除
        var index = 0
        while index < ids.count {
            let end = min(index + 400, ids.count)
            let batch = Array(ids[index..<end])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            try db.execute(sql: "DELETE FROM videos WHERE id IN (\(placeholders))",
                           arguments: StatementArguments(batch))
            index = end
        }
    }

    /// 清除误入库的缓存/缩略图/临时分片记录（如 HLS 预取缓存目录下的小 .ts 分片）
    func purgeCacheVideoRecords() {
        let docs = FileSystem.documents.path
        let stalePrefixes = [
            docs + "/HLSCache/",
            docs + "/Thumbs/",
            docs + "/Downloads/"
        ]
        invalidateVideosSnapshot()
        try? dbQueue.write { db in
            // 1) 删除 path 位于旧缓存目录下的记录
            for prefix in stalePrefixes where prefix != (docs + "/Downloads/") {
                try VideoFile.filter(Column("path").like(prefix + "%")).deleteAll(db)
            }
            // 2) 删除 Downloads 下 *-segs/ 子目录里的临时分片记录
            let allLocal = try VideoFile.filter(Column("sourceId") == nil).fetchAll(db)
            for v in allLocal {
                let p = v.path
                if p.hasSuffix(".tmp") { try v.delete(db); continue }
                if p.contains("-segs/") || p.contains("/HLSCache/") || p.contains("/Thumbs/") {
                    try v.delete(db)
                    continue
                }
                // 已不存在的本地缓存残留路径也顺手清掉
            }
            try db.execute(sql: "DELETE FROM videos WHERE sourceId IS NULL AND (folderPath LIKE '%/HLSCache%' OR folderPath LIKE '%-segs%')")
        }
    }

    func deleteVideo(path: String) {
        invalidateVideosSnapshot()
        try? dbQueue.write { db in
            try VideoFile.filter(Column("path") == path).deleteAll(db)
        }
    }

    func allVideos() -> [VideoFile] {
        let now = Date().timeIntervalSince1970
        snapshotLock.lock()
        let cached = cachedAllVideos
        let gen = videosGeneration
        snapshotLock.unlock()
        if let cached, cached.gen == gen, now - cached.at < snapshotTTL { return cached.value }
        let result = (try? dbQueue.unsafeReentrantRead { db in try VideoFile.fetchAll(db) }) ?? []
        snapshotLock.lock()
        if videosGeneration == gen {
            cachedAllVideos = (gen: gen, at: now, value: result)
        } else if let newer = cachedAllVideos, newer.at > now {
            let newerVal = newer.value
            snapshotLock.unlock()
            return newerVal
        }
        snapshotLock.unlock()
        return result
    }

    func videos(folder: String) -> [VideoFile] {
        (try? dbQueue.unsafeReentrantRead { db in
            try VideoFile.filter(Column("folderPath") == folder).fetchAll(db)
        }) ?? []
    }

    func sourceVideos(sourceId: String) -> [VideoFile] {
        (try? dbQueue.unsafeReentrantRead { db in
            try VideoFile.filter(Column("sourceId") == sourceId).fetchAll(db)
        }) ?? []
    }

    /// 只取某源的 id 集合与条数（不反序列化整条视频与 JSON 字段），翻页去重时极轻量
    func sourceVideoIDs(sourceId: String) -> Set<String> {
        let rows = (try? dbQueue.unsafeReentrantRead { db in
            try Row.fetchAll(db, sql: "SELECT id FROM videos WHERE sourceId = ?", arguments: [sourceId])
        }) ?? []
        return Set(rows.compactMap { $0["id"] as? String })
    }

    func sourceVideoCount(sourceId: String) -> Int {
        (try? dbQueue.unsafeReentrantRead { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM videos WHERE sourceId = ?", arguments: [sourceId])
        }) ?? 0
    }

    func video(path: String) -> VideoFile? {
        try? dbQueue.unsafeReentrantRead { db in
            try VideoFile.filter(Column("path") == path).fetchOne(db)
        }
    }

    /// 源条目按真实播放地址查找（path 是合成的 `源ID:URL`）
    func video(networkUrl: String) -> VideoFile? {
        try? dbQueue.unsafeReentrantRead { db in
            try VideoFile.filter(Column("networkUrl") == networkUrl).fetchOne(db)
        }
    }

    func upsertSource(_ s: SourceItem) {
        invalidateSourcesSnapshot()
        try? dbQueue.write { db in
            try s.upsert(db)
        }
    }

    func allSources() -> [SourceItem] {
        let now = Date().timeIntervalSince1970
        snapshotLock.lock()
        let cached = cachedAllSources
        let gen = sourcesGeneration
        snapshotLock.unlock()
        if let cached, cached.gen == gen, now - cached.at < snapshotTTL { return cached.value }
        let result = (try? dbQueue.unsafeReentrantRead { db in try SourceItem.fetchAll(db) }) ?? []
        snapshotLock.lock()
        if sourcesGeneration == gen {
            cachedAllSources = (gen: gen, at: now, value: result)
        }
        snapshotLock.unlock()
        return result
    }

    func source(id: String) -> SourceItem? {
        try? dbQueue.unsafeReentrantRead { db in
            try SourceItem.filter(Column("id") == id).fetchOne(db)
        }
    }

    func source(url: String) -> SourceItem? {
        try? dbQueue.unsafeReentrantRead { db in
            try SourceItem.filter(Column("url") == url).fetchOne(db)
        }
    }

    func sources(originSourceId: String) -> [SourceItem] {
        (try? dbQueue.unsafeReentrantRead { db in
            try SourceItem.filter(Column("originSourceId") == originSourceId).fetchAll(db)
        }) ?? []
    }

    /// 删除源及其全部条目；订阅源会级联删除派生源
    func deleteSource(id: String) {
        invalidateVideosSnapshot()
        try? dbQueue.write { db in
            let children = try SourceItem.filter(Column("originSourceId") == id).fetchAll(db)
            for child in children {
                try VideoFile.filter(Column("sourceId") == child.id).deleteAll(db)
                try SourceItem.filter(Column("id") == child.id).deleteAll(db)
            }
            try SourceItem.filter(Column("id") == id).deleteAll(db)
            try VideoFile.filter(Column("sourceId") == id).deleteAll(db)
        }
    }

    func deleteVideos(ofSource id: String) {
        invalidateVideosSnapshot()
        try? dbQueue.write { db in
            try VideoFile.filter(Column("sourceId") == id).deleteAll(db)
        }
    }

    /// 删除某个本地目录下的全部视频（移除已授权文件夹时用）。
    /// 用 Swift 前缀判断而不是 SQL LIKE：路径里的 `_`/`%` 会被 LIKE 当通配符误删兄弟目录。
    func deleteLocalVideos(underPath path: String) {
        invalidateVideosSnapshot()
        let prefix = path.hasSuffix("/") ? path : path + "/"
        try? dbQueue.write { db in
            let rows = try VideoFile.filter(Column("sourceId") == nil).fetchAll(db)
            for video in rows where video.path == path || video.path.hasPrefix(prefix) {
                try video.delete(db)
            }
        }
    }

    func allPositions() -> [PlayPosition] {
        (try? dbQueue.unsafeReentrantRead { db in try PlayPosition.fetchAll(db) }) ?? []
    }

    func position(key: String) -> PlayPosition? {
        try? dbQueue.unsafeReentrantRead { db in
            try PlayPosition.filter(Column("videoKey") == key).fetchOne(db)
        }
    }

    func upsertPosition(_ p: PlayPosition) {
        Self.serialWriteQueue.async { [self] in
            try? self.dbQueue.write { db in try p.upsert(db) }
        }
    }

    func upsertPlaylist(_ p: Playlist) {
        try? dbQueue.write { db in
            try p.upsert(db)
        }
    }

    func allPlaylists() -> [Playlist] {
        (try? dbQueue.unsafeReentrantRead { db in try Playlist.fetchAll(db) }) ?? []
    }

    func playlistItems(id: String) -> [PlaylistItem] {
        (try? dbQueue.unsafeReentrantRead { db in
            try PlaylistItem.filter(Column("playlistId") == id).fetchAll(db)
        }) ?? []
    }

    /// 一次 SQL GROUP BY 返回所有播放列表的条目数，避免列表/弹窗逐行查询
    func playlistItemCounts() -> [String: Int] {
        let rows = (try? dbQueue.unsafeReentrantRead { db in
            try Row.fetchAll(db, sql: "SELECT playlistId, COUNT(*) AS c FROM playlist_items GROUP BY playlistId")
        }) ?? []
        var result: [String: Int] = [:]
        for row in rows {
            if let pid = row["playlistId"] as? String {
                result[pid] = (row["c"] as? Int64).map { Int($0) } ?? (row["c"] as? Int ?? 0)
            }
        }
        return result
    }

    func deletePlaylist(playlistId: String) {
        try? dbQueue.write { db in
            try Playlist.filter(Column("id") == playlistId).deleteAll(db)
            try PlaylistItem.filter(Column("playlistId") == playlistId).deleteAll(db)
        }
    }

    func deletePlaylistItem(playlistId: String, videoPath: String) {
        try? dbQueue.write { db in
            try PlaylistItem
                .filter(Column("playlistId") == playlistId)
                .filter(Column("videoPath") == videoPath)
                .deleteAll(db)
        }
    }

    func addPlaylistItem(playlistId: String, videoPath: String) {
        guard var playlist = allPlaylists().first(where: { $0.id == playlistId }) else { return }
        let now = Date().timeIntervalSince1970
        let order = playlistItems(id: playlistId).count
        let item = PlaylistItem(playlistId: playlistId, videoPath: videoPath,
                                sortOrder: order, addedAt: now)
        try? dbQueue.write { db in
            try item.upsert(db)
        }
        playlist.updatedAt = now
        upsertPlaylist(playlist)
    }

    func upsertFavorite(_ f: Favorite) {
        Self.serialWriteQueue.async { [self] in
            try? self.dbQueue.write { db in try f.upsert(db) }
        }
    }

    func deleteFavorite(path: String) {
        try? dbQueue.write { db in
            try Favorite.filter(Column("path") == path).deleteAll(db)
        }
    }

    func allFavorites() -> [Favorite] {
        (try? dbQueue.unsafeReentrantRead { db in try Favorite.fetchAll(db) }) ?? []
    }

    func upsertTag(_ t: Tag) {
        try? dbQueue.write { db in
            try t.upsert(db)
        }
    }

    func allTags() -> [Tag] {
        (try? dbQueue.unsafeReentrantRead { db in try Tag.fetchAll(db) }) ?? []
    }

    func downloadTask(id: String) -> DownloadTask? {
        try? dbQueue.unsafeReentrantRead { db in
            try DownloadTask.filter(Column("id") == id).fetchOne(db)
        }
    }

    func upsertDownloadTask(_ t: DownloadTask) {
        try? dbQueue.write { db in
            try t.upsert(db)
        }
    }

    func upsertBookmark(_ b: Bookmark) {
        try? dbQueue.write { db in
            try b.upsert(db)
        }
    }

    func bookmarks(key: String) -> [Bookmark] {
        (try? dbQueue.unsafeReentrantRead { db in
            try Bookmark.filter(Column("videoKey") == key).fetchAll(db)
        }) ?? []
    }

    func deleteBookmark(id: String) {
        try? dbQueue.write { db in
            try Bookmark.filter(Column("id") == id).deleteAll(db)
        }
    }

    // MARK: - 统计

    func loadStats() -> PlayStatsPayload {
        (try? dbQueue.unsafeReentrantRead { db in
            try PlayStatsPayload.fetchOne(db, key: "play")
        }) ?? PlayStatsPayload()
    }

    func saveStats(_ s: PlayStatsPayload) {
        Self.serialWriteQueue.async { [self] in
            try? self.dbQueue.write { db in try s.upsert(db) }
        }
    }

    // MARK: - 搜索历史

    func addSearchHistory(_ q: String) {
        guard !q.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        try? dbQueue.write { db in
            // 同一关键词只保留最新一条（与桌面端一致：重复搜索不产生重复历史）
            try db.execute(sql: "DELETE FROM search_history WHERE query = ?", arguments: [q])
            var h = SearchHistory(query: q, timestamp: Date().timeIntervalSince1970)
            try h.insert(db)
            // 保留最近 50 条
            try db.execute(sql: """
                DELETE FROM search_history
                WHERE id NOT IN (SELECT id FROM search_history ORDER BY timestamp DESC LIMIT 50)
            """)
        }
    }

    func searchHistory() -> [String] {
        (try? dbQueue.unsafeReentrantRead { db in
            try Row.fetchAll(db, sql: "SELECT query FROM search_history ORDER BY timestamp DESC LIMIT 50")
                .compactMap { $0["query"] as? String }
        }) ?? []
    }

    func deleteSearchHistory(_ query: String) {
        try? dbQueue.write { db in
            try db.execute(sql: "DELETE FROM search_history WHERE query = ?", arguments: [query])
        }
    }

    func clearSearchHistory() {
        try? dbQueue.write { db in
            try db.execute(sql: "DELETE FROM search_history")
        }
    }
}
