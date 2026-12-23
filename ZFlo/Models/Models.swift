import Foundation
import GRDB

// MARK: - 本地视频（对标 shared/types.ts VideoFile）
// 属性顺序 = 各调用点统一顺序；全部带默认值，memberwise init 可按 label 任意省略

struct VideoFile: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    var id: String = ""
    var name: String = ""
    var path: String = ""
    var size: Int64 = 0
    var `extension`: String = ""
    var folderPath: String = ""
    var thumbnail: String? = nil
    var sourceId: String? = nil
    var sourceName: String? = nil
    var sourceType: String? = nil          // vod / live / subscription
    var networkUrl: String? = nil          // 源视频播放地址
    var isHls: Bool = false
    var isDash: Bool = false
    var referer: String? = nil
    var userAgent: String? = nil
    var remarks: String? = nil
    var resolutionLabel: String? = nil
    var sourceItemId: String? = nil
    var createdAt: Double? = nil
    var dedupeKey: String? = nil
    var lastPlayed: Double? = nil
    var lastPosition: Double? = nil
    var duration: Double? = nil
    var width: Int? = nil
    var height: Int? = nil
    var codec: String? = nil
    var bitrate: Int64? = nil
    var fps: Double? = nil
    var isFavorite: Bool = false
    var rating: Int? = nil
    var tags: [String] = []
    var sourceBatch: Int? = nil
    var sourceOrder: Int? = nil

    /// 本地视频 or 源视频
    var isSource: Bool { sourceId != nil }

    static let databaseTableName = "videos"

    enum Columns {
        static let id = Column("id")
        static let name = Column("name")
        static let path = Column("path")
        static let folderPath = Column("folderPath")
        static let lastPlayed = Column("lastPlayed")
        static let lastPosition = Column("lastPosition")
        static let isFavorite = Column("isFavorite")
    }
}

// MARK: - 源（对标 SourceItem）

struct SourceItem: Codable, FetchableRecord, PersistableRecord, Equatable {
    var id: String = ""
    var name: String = ""
    var type: String = "vod"               // vod / live / subscription
    var url: String = ""
    var group: String = ""
    var protocolType: String? = nil        // json / m3u / txt / xml
    var enabled: Bool = true
    var status: String = "idle"            // active / disabled / error / refreshing / idle
    var lastUpdated: Double = 0
    var itemCount: Int = 0
    var lastError: String? = nil
    var priority: Int = 0
    var parserOverride: String? = nil
    var headers: [String: String] = [:]
    var refreshInterval: Int = 0
    var remark: String? = nil
    var origin: String = "manual"          // manual / subscription
    var originSourceId: String? = nil
    var subscriptionKey: String? = nil
    var pageCursor: PageCursor? = nil
    var createdAt: Double = 0
    var updatedAt: Double = 0

    static let databaseTableName = "sources"

    /// 订阅型源：内容是一份「源清单」，刷新时同步派生源
    var isSubscription: Bool { type == "subscription" }

    private enum CodingKeys: String, CodingKey {
        case id, name, type, url, group, enabled, status, lastUpdated, itemCount
        case lastError, priority, parserOverride, headers, refreshInterval, remark
        case origin, originSourceId, subscriptionKey, pageCursor, createdAt, updatedAt
        case protocolType = "protocol"
    }
}

/// 翻页游标快照（对标 SourceItem.pageCursor）
struct PageCursor: Codable, Equatable {
    var nextPage: Int = 2
    var pageCount: Int? = nil
}

// MARK: - 播放列表

struct Playlist: Codable, FetchableRecord, PersistableRecord, Equatable {
    var id: String = ""
    var name: String = ""
    var descriptionText: String? = nil
    var cover: String? = nil
    var createdAt: Double = 0
    var updatedAt: Double = 0

    static let databaseTableName = "playlists"

    private enum CodingKeys: String, CodingKey {
        case id, name, cover, createdAt, updatedAt
        case descriptionText = "description"
    }
}

struct PlaylistItem: Codable, FetchableRecord, PersistableRecord, Equatable {
    var playlistId: String = ""
    var videoPath: String = ""
    var sortOrder: Int = 0
    var addedAt: Double = 0

    static let databaseTableName = "playlist_items"
    static let databasePrimaryKey: [String] = ["playlistId", "videoPath"]
}

// MARK: - 收藏

struct Favorite: Codable, FetchableRecord, PersistableRecord, Equatable {
    var path: String = ""
    var name: String = ""
    var addedAt: Double = 0
    var thumbnail: String? = nil
    var duration: Double? = nil

    static let databaseTableName = "favorites"
}

// MARK: - 标签

struct Tag: Codable, FetchableRecord, PersistableRecord, Equatable {
    var id: String = ""
    var name: String = ""
    var color: String = "#5AC8FA"
    var createdAt: Double = 0

    static let databaseTableName = "tags"
}

// MARK: - 播放进度（对标 recentPlayed / positions）

struct PlayPosition: Codable, FetchableRecord, PersistableRecord, Equatable {
    /// 本地视频 = path；源视频 = url
    var videoKey: String = ""
    var name: String = ""
    var position: Double = 0
    var duration: Double? = nil
    var updatedAt: Double = 0
    var isSource: Bool = false
    var networkUrl: String? = nil
    var referer: String? = nil
    var thumbnail: String? = nil

    static let databaseTableName = "positions"
}

// MARK: - 下载任务

struct DownloadTask: Codable, FetchableRecord, PersistableRecord, Equatable {
    var id: String = ""
    var name: String = ""
    var url: String = ""
    var kind: String = "direct"            // direct / hls
    var destPath: String = ""
    var totalSize: Int64 = 0
    var downloadedSize: Int64 = 0
    var status: String = "queued"          // queued / running / paused / done / error / cancelled
    var referer: String? = nil
    var headers: [String: String] = [:]
    var segmentBitmap: String = ""         // 分片完成位图（断点续传）
    var errorText: String? = nil
    var createdAt: Double = 0
    var updatedAt: Double = 0

    static let databaseTableName = "download_tasks"

    var percent: Double {
        totalSize > 0 ? Double(downloadedSize) / Double(totalSize) : 0
    }
}

// MARK: - 书签

struct Bookmark: Codable, FetchableRecord, PersistableRecord, Equatable {
    var id: String = ""
    var videoKey: String = ""
    var time: Double = 0
    var label: String = ""
    var createdAt: Double = 0
    var color: String? = nil

    static let databaseTableName = "bookmarks"
}

// MARK: - 观看统计（单行 JSON，对标 PlayStats）

struct PlayStatsPayload: Codable, FetchableRecord, PersistableRecord, Equatable {
    var key: String = "play"               // 固定单行
    var totalWatchTime: Double = 0
    var videoWatchCount: [String: Int] = [:]
    var videoWatchDuration: [String: Double] = [:]
    var dailyStats: [String: Double] = [:]
    var monthlyVideoWatch: [String: Double] = [:]
    var lastUpdated: Double = 0

    static let databaseTableName = "stats"
}

// MARK: - 搜索历史

struct SearchHistory: Codable, FetchableRecord, MutablePersistableRecord, Equatable {
    var id: Int64?
    var query: String = ""
    var timestamp: Double = 0

    static let databaseTableName = "search_history"
    static let databasePrimaryKey: [String] = ["id"]
}

// MARK: - 已授权的媒体文件夹（安全作用域书签，重启后仍可访问）

struct LibraryFolder: Codable, Identifiable, Equatable {
    var id: String = ""
    var name: String = ""
    /// 展示/匹配用路径（书签解析后的真实路径）
    var path: String = ""
    var bookmark: Data = Data()
    var addedAt: Double = 0

    static func == (lhs: LibraryFolder, rhs: LibraryFolder) -> Bool {
        lhs.id == rhs.id && lhs.path == rhs.path && lhs.bookmark == rhs.bookmark
    }
}

// MARK: - 便捷协议

extension VideoFile: Identifiable {}
extension SourceItem: Identifiable {}
extension Playlist: Identifiable {}
extension LibraryFolder: Hashable {
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}
