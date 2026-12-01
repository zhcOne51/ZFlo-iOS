import Foundation
import GRDB

/// GRDB 数据库单例 + 迁移
final class Database {
    static let shared = Database()

    private(set) var dbQueue: DatabaseQueue!

    private init() {}

    func migrate() {
        let url = FileSystem.dbURL
        dbQueue = try? DatabaseQueue(path: url.path)
        guard dbQueue != nil else {
            // 回退内存库（极端情况），保证 App 不崩
            dbQueue = try! DatabaseQueue()
            return
        }
        do {
        try dbQueue.write { db in
            if !(try? db.tableExists("videos")) ?? false {
                try db.create(table: "videos") { t in
                    t.column("id", .text).primaryKey()
                    t.column("name", .text).notNull().indexed()
                    t.column("path", .text).notNull().unique(indexed: true)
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
                    t.column("remarks", .text)
                    t.column("resolutionLabel", .text)
                    t.column("sourceItemId", .text)
                    t.column("sourceBatch", .integer)
                    t.column("sourceOrder", .integer)
                    t.column("dedupeKey", .text).indexed()
                }
            }
            if !(try? db.tableExists("sources")) ?? false {
                try db.create(table: "sources") { t in
                    t.column("id", .text).primaryKey()
                    t.column("name", .text).notNull()
                    t.column("type", .text).notNull().defaults(to: "vod")
                    t.column("url", .text).notNull().unique(indexed: true)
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
            if !(try? db.tableExists("playlists")) ?? false {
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
            if !(try? db.tableExists("favorites")) ?? false {
                try db.create(table: "favorites") { t in
                    t.column("path", .text).primaryKey()
                    t.column("name", .text).notNull()
                    t.column("addedAt", .double).notNull()
                    t.column("thumbnail", .text)
                    t.column("duration", .double)
                }
            }
            if !(try? db.tableExists("tags")) ?? false {
                try db.create(table: "tags") { t in
                    t.column("id", .text).primaryKey()
                    t.column("name", .text).notNull().unique(indexed: true)
                    t.column("color", .text).notNull().defaults(to: "#5AC8FA")
                    t.column("createdAt", .double).notNull()
                }
            }
            if !(try? db.tableExists("positions")) ?? false {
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
            if !(try? db.tableExists("download_tasks")) ?? false {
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
            if !(try? db.tableExists("bookmarks")) ?? false {
                try db.create(table: "bookmarks") { t in
                    t.column("id", .text).primaryKey()
                    t.column("videoKey", .text).notNull().indexed()
                    t.column("time", .double).notNull()
                    t.column("label", .text).notNull().defaults(to: "")
                    t.column("createdAt", .double).notNull()
                    t.column("color", .text)
                }
            }
            if !(try? db.tableExists("stats")) ?? false {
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
            if !(try? db.tableExists("search_history")) ?? false {
                try db.create(table: "search_history") { t in
                    t.column("id", .integer).primaryKey(autoincrement: true)
                    t.column("query", .text).notNull()
                    t.column("timestamp", .double).notNull()
                }
            }
        }
        } catch {
            // 迁移失败：保持内存库可用
        }
    }

    // MARK: - 便捷写入

    func upsertVideo(_ v: VideoFile) {
        try? dbQueue.write { db in
            try v.upsert(db)
        }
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

    func deleteSource(id: String) {
        try? dbQueue.write { db in
            try SourceItem.filter(Column("id") == id).deleteAll(db)
            try VideoFile.filter(Column("sourceId") == id).deleteAll(db)
        }
    }

    func deleteVideos(ofSource id: String) {
        try? dbQueue.write { db in
            try VideoFile.filter(Column("sourceId") == id).deleteAll(db)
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
}
