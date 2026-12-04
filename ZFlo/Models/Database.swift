import Foundation
import GRDB

/// GRDB 数据库单例 + 迁移
final class Database {
    static let shared = Database()

    private(set) var dbQueue: DatabaseQueue!

    private init() {}

    func migrate() {
        let url = FileSystem.dbURL
        if let queue = try? DatabaseQueue(path: url.path) {
            dbQueue = queue
        } else {
            // 回退内存库（极端情况），保证 App 不崩；仍然要建表，否则所有写入都会失败
            dbQueue = try! DatabaseQueue()
        }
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
        try? dbQueue.write { db in
            // path 列带 UNIQUE：同一播放地址被多个源收录时，先让位给当前条目，
            // 否则 upsert 会因唯一约束失败（旧实现会静默丢整条记录）
            try db.execute(sql: "DELETE FROM videos WHERE path = ? AND id <> ?",
                           arguments: [v.path, v.id])
            try v.upsert(db)
        }
    }

    /// 批量写入（单事务）：源刷新一次几百上千条时避免逐条事务
    func upsertVideos(_ videos: [VideoFile]) {
        guard !videos.isEmpty else { return }
        try? dbQueue.write { db in
            for v in videos {
                try db.execute(sql: "DELETE FROM videos WHERE path = ? AND id <> ?",
                               arguments: [v.path, v.id])
                try v.upsert(db)
            }
        }
    }

    /// 原子替换某个源的全部条目：先删旧、再批量写入，避免刷新中途失败留下半套数据。
    /// 返回是否至少成功写入（调用方据此决定不要把源标成 active）。
    @discardableResult
    func replaceVideos(ofSource sourceId: String, with videos: [VideoFile]) -> Bool {
        var succeeded = false
        do {
            try dbQueue.write { db in
                try VideoFile.filter(Column("sourceId") == sourceId).deleteAll(db)
                for v in videos {
                    try db.execute(sql: "DELETE FROM videos WHERE path = ? AND id <> ?",
                                   arguments: [v.path, v.id])
                    try v.upsert(db)
                }
            }
            succeeded = true
        } catch {
            // 单条异常不应让整个源变 0 条：回退为逐条写入，跳过失败项
            #if DEBUG
            print("[Database] replaceVideos failed for \(sourceId): \(error)")
            #endif
            try? dbQueue.write { db in
                try VideoFile.filter(Column("sourceId") == sourceId).deleteAll(db)
                for v in videos {
                    try? db.execute(sql: "DELETE FROM videos WHERE path = ? AND id <> ?",
                                    arguments: [v.path, v.id])
                    try? v.insert(db)
                }
                succeeded = true
            }
        }
        return succeeded
    }

    func deleteVideo(path: String) {
        try? dbQueue.write { db in
            try VideoFile.filter(Column("path") == path).deleteAll(db)
        }
    }

    func allVideos() -> [VideoFile] {
        (try? dbQueue.read { db in try VideoFile.fetchAll(db) }) ?? []
    }

    func videos(folder: String) -> [VideoFile] {
        (try? dbQueue.read { db in
            try VideoFile.filter(Column("folderPath") == folder).fetchAll(db)
        }) ?? []
    }

    func sourceVideos(sourceId: String) -> [VideoFile] {
        (try? dbQueue.read { db in
            try VideoFile.filter(Column("sourceId") == sourceId).fetchAll(db)
        }) ?? []
    }

    func video(path: String) -> VideoFile? {
        try? dbQueue.read { db in
            try VideoFile.filter(Column("path") == path).fetchOne(db)
        }
    }

    /// 源条目按真实播放地址查找（path 是合成的 `源ID:URL`）
    func video(networkUrl: String) -> VideoFile? {
        try? dbQueue.read { db in
            try VideoFile.filter(Column("networkUrl") == networkUrl).fetchOne(db)
        }
    }

    func upsertSource(_ s: SourceItem) {
        try? dbQueue.write { db in
            try s.upsert(db)
        }
    }

    func allSources() -> [SourceItem] {
        (try? dbQueue.read { db in try SourceItem.fetchAll(db) }) ?? []
    }

    func source(id: String) -> SourceItem? {
        try? dbQueue.read { db in
            try SourceItem.filter(Column("id") == id).fetchOne(db)
        }
    }

    func source(url: String) -> SourceItem? {
        try? dbQueue.read { db in
            try SourceItem.filter(Column("url") == url).fetchOne(db)
        }
    }

    func sources(originSourceId: String) -> [SourceItem] {
        (try? dbQueue.read { db in
            try SourceItem.filter(Column("originSourceId") == originSourceId).fetchAll(db)
        }) ?? []
    }

    /// 删除源及其全部条目；订阅源会级联删除派生源
    func deleteSource(id: String) {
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
        try? dbQueue.write { db in
            try VideoFile.filter(Column("sourceId") == id).deleteAll(db)
        }
    }

    /// 删除某个本地目录下的全部视频（移除已授权文件夹时用）。
    /// 用 Swift 前缀判断而不是 SQL LIKE：路径里的 `_`/`%` 会被 LIKE 当通配符误删兄弟目录。
    func deleteLocalVideos(underPath path: String) {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        try? dbQueue.write { db in
            let rows = try VideoFile.filter(Column("sourceId") == nil).fetchAll(db)
            for video in rows where video.path == path || video.path.hasPrefix(prefix) {
                try video.delete(db)
            }
        }
    }

    func allPositions() -> [PlayPosition] {
        (try? dbQueue.read { db in try PlayPosition.fetchAll(db) }) ?? []
    }

    func position(key: String) -> PlayPosition? {
        try? dbQueue.read { db in
            try PlayPosition.filter(Column("videoKey") == key).fetchOne(db)
        }
    }

    func upsertPosition(_ p: PlayPosition) {
        try? dbQueue.write { db in
            try p.upsert(db)
        }
    }

    func upsertPlaylist(_ p: Playlist) {
        try? dbQueue.write { db in
            try p.upsert(db)
        }
    }

    func allPlaylists() -> [Playlist] {
        (try? dbQueue.read { db in try Playlist.fetchAll(db) }) ?? []
    }

    func playlistItems(id: String) -> [PlaylistItem] {
        (try? dbQueue.read { db in
            try PlaylistItem.filter(Column("playlistId") == id).fetchAll(db)
        }) ?? []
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
        try? dbQueue.write { db in
            try f.upsert(db)
        }
    }

    func deleteFavorite(path: String) {
        try? dbQueue.write { db in
            try Favorite.filter(Column("path") == path).deleteAll(db)
        }
    }

    func allFavorites() -> [Favorite] {
        (try? dbQueue.read { db in try Favorite.fetchAll(db) }) ?? []
    }

    func upsertTag(_ t: Tag) {
        try? dbQueue.write { db in
            try t.upsert(db)
        }
    }

    func allTags() -> [Tag] {
        (try? dbQueue.read { db in try Tag.fetchAll(db) }) ?? []
    }

    func downloadTask(id: String) -> DownloadTask? {
        try? dbQueue.read { db in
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
        (try? dbQueue.read { db in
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
        (try? dbQueue.read { db in
            try PlayStatsPayload.fetchOne(db, key: "play")
        }) ?? PlayStatsPayload()
    }

    func saveStats(_ s: PlayStatsPayload) {
        try? dbQueue.write { db in
            try s.upsert(db)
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
        (try? dbQueue.read { db in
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
