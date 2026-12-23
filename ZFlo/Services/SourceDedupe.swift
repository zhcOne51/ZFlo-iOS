import Foundation

// 源视频跨源去重：移植 shared/videoDedupe.ts（规则保持一致）
// 同名影片只保留一个代表条目，其它源的副本挂到 variants 上。

/// 选源弹窗里的一条线路（不落库，由去重时生成）
struct SourceVariant: Equatable {
    var id: String = ""
    var sourceId: String = ""
    var sourceName: String = ""
    var url: String = ""
    var thumbnail: String? = nil
    var isHls: Bool = false
    var isDash: Bool = false
    var `extension`: String = ""
    var referer: String? = nil
    var resolutionLabel: String? = nil
    var remarks: String? = nil
}

// struct 无法挂关联对象，改为并行查找表：代表条目 id → variants，卡片按 id 读取。
private var variantsStore: [String: [SourceVariant]] = [:]
private let variantsLock = NSLock()

extension VideoFile {
    /// 跨源合并后的可用线路；未参与合并的条目为 nil
    var variants: [SourceVariant]? {
        variantsLock.lock()
        defer { variantsLock.unlock() }
        return variantsStore[id]
    }

    static func registerVariants(_ map: [String: [SourceVariant]]) {
        variantsLock.lock()
        // 多个列表（片源页 / 搜索结果）会各自调用 dedupe；整体替换会清掉别的视图的线路，
        // 导致「N 源」角标/选源弹窗消失，这里合并而不是覆盖。
        if variantsStore.count > 4000 { variantsStore.removeAll() }
        for (key, value) in map {
            variantsStore[key] = value
        }
        variantsLock.unlock()
    }
}

enum SourceDedupe {

    // MARK: - 标题规范化（对齐 normalizeVideoTitle）

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: options)
    }

    private static let noisePattern = regex([
        "\\b(?:hd|fhd|sd)?\\s*(2160p|1080p|1080i|720p|480p|360p|4k|8k)\\b",
        "\\b(uhd|hdr|hdr10|dolby|vision|dv)\\b",
        "\\b(web[- ]?dl|webrip|bluray|blu-ray|bdrip|brrip|dvdrip|hdtv|remux)\\b",
        "\\b(x264|x265|h264|h265|hevc|avc|av1|aac|ac3|eac3|dts|truehd|atmos|flac)\\b",
        "\\b(10bit|8bit|hq|hd|sd|proper|repack|extended|uncut|remastered|imax|internal|complete)\\b",
        "(国语|粤语|双语|中字|中英字幕|中文字幕|高清|蓝光|超清|抢先版|枪版|完整版|未删减|无删减|TS版)",
        "\\b(tc|ts)\\b"
    ].joined(separator: "|"), .caseInsensitive)

    private static let lineSuffix = regex("[·・|｜]\\s*(线路|播放|line)?\\s*\\d+\\s*$", .caseInsensitive)
    private static let extPattern = regex("\\.[a-z0-9]{2,5}$", .caseInsensitive)
    private static let bracketPattern = regex("\\[[^\\]]*\\]|【[^】]*】|\\{[^}]*\\}")
    private static let yearBracketPattern = regex("[(（]\\s*(19|20)\\d{2}\\s*[)）]")
    private static let yearInlinePattern = regex("(^|[\\s._-])(19|20)\\d{2}(?=$|[\\s._-])")
    private static let nonAlphaNumPattern = regex("[^\\p{L}\\p{N}]+")
    private static let epChinesePattern = regex("第\\s*0*(\\d{1,4})\\s*[集话話期]")
    private static let epPattern = regex("\\bep?\\.?\\s*0*(\\d{1,4})\\b", .caseInsensitive)
    private static let sePattern = regex("\\bs(\\d{1,2})e0*(\\d{1,3})\\b", .caseInsensitive)
    private static let epZeroPattern = regex("ep0+(\\d)")
    private static let sZeroPattern = regex("s0+(\\d)")
    private static let eZeroPattern = regex("e0+(\\d)")
    private static let hlsPattern = regex("\\.m3u8(\\?|#|$)", .caseInsensitive)
    private static let resPattern = regex("(2160p|1080p|1080i|720p|480p|360p|4k|8k)", .caseInsensitive)

    private static var titleCache: [String: String] = [:]
    private static let cacheLock = NSLock()

    private static func replace(_ pattern: NSRegularExpression?, in text: String, with template: String) -> String {
        guard let pattern else { return text }
        let mutable = NSMutableString(string: text)
        pattern.replaceMatches(in: mutable, range: NSRange(location: 0, length: mutable.length), withTemplate: template)
        return mutable as String
    }

    /// 集数归一：第01集/第1集/EP01/E01 → ep1；S03E07 → s3e7
    private static func normalizeEpisode(_ input: String) -> String {
        var text = input
        text = replace(epChinesePattern, in: text, with: "ep$1")
        text = replace(epPattern, in: text, with: "ep$1")
        text = replace(sePattern, in: text, with: "s$1e$2")
        text = replace(epZeroPattern, in: text, with: "ep$1")
        text = replace(sZeroPattern, in: text, with: "s$1")
        text = replace(eZeroPattern, in: text, with: "e$1")
        return text
    }

    static func normalizeTitle(_ name: String) -> String {
        guard !name.isEmpty else { return "" }
        cacheLock.lock()
        if let cached = titleCache[name] { cacheLock.unlock(); return cached }
        cacheLock.unlock()

        var text = name
        text = replace(extPattern, in: text, with: "")
        text = replace(bracketPattern, in: text, with: " ")
        text = replace(lineSuffix, in: text, with: " ")
        text = normalizeEpisode(text)
        text = replace(noisePattern, in: text, with: " ")
        text = replace(yearBracketPattern, in: text, with: " ")
        text = replace(yearInlinePattern, in: text, with: " ")
        text = replace(nonAlphaNumPattern, in: text, with: "")
        let normalized = text.lowercased()

        cacheLock.lock()
        if titleCache.count > 20000 { titleCache.removeAll() }
        titleCache[name] = normalized
        cacheLock.unlock()
        return normalized
    }

    // MARK: - 清晰度（对齐 resolveVideoResolution / resolutionRank）

    static func resolutionLabel(of video: VideoFile) -> String {
        if let label = video.resolutionLabel?.trimmingCharacters(in: .whitespaces), !label.isEmpty {
            return label.uppercased()
        }
        let h = video.height ?? 0, w = video.width ?? 0
        if h >= 2000 || w >= 3500 { return "4K" }
        if h >= 1000 || w >= 1800 { return "1080P" }
        if h >= 700 || w >= 1200 { return "720P" }
        if h >= 400 || w >= 700 { return "480P" }
        if h >= 300 || w >= 500 { return "360P" }
        let joined = [video.name, video.remarks ?? "", video.networkUrl ?? video.path].joined(separator: " ")
        if let match = resPattern?.firstMatch(in: joined, range: NSRange(joined.startIndex..., in: joined)),
           match.numberOfRanges > 1,
           let range = Range(match.range(at: 1), in: joined) {
            let token = String(joined[range]).uppercased()
            return token == "2160P" ? "4K" : token
        }
        return ""
    }

    static func resolutionRank(_ label: String?) -> Int {
        switch (label ?? "").uppercased() {
        case "8K": return 6
        case "4K", "2160P": return 5
        case "1080P": return 4
        case "1080I": return 3
        case "720P": return 3
        case "480P": return 2
        case "360P": return 1
        default: return 0
        }
    }

    // MARK: - 跨源去重（对齐 dedupeSourceVideos）

    /// 同名不同源只留一张卡；代表条目携带全部线路（写入 variantsStore 供卡片读取）。
    static func dedupe(_ videos: [VideoFile]) -> [VideoFile] {
        guard !videos.isEmpty else { return videos }

        var keyByIndex: [Int: String] = [:]
        var groups: [String: [Int]] = [:]
        var groupOrder: [String] = []

        for (index, video) in videos.enumerated() {
            guard video.isSource, !video.name.isEmpty else { continue }
            let normalized = normalizeTitle(video.name)
            guard normalized.count >= 2 else { continue }
            let kind = video.sourceType == "live" ? "live" : "vod"
            let key = "\(kind):\(normalized)"
            keyByIndex[index] = key
            if groups[key] != nil {
                groups[key]!.append(index)
            } else {
                groups[key] = [index]
                groupOrder.append(key)
            }
        }

        var mergedByKey: [String: VideoFile] = [:]
        var newVariants: [String: [SourceVariant]] = [:]

        for key in groupOrder {
            guard let indices = groups[key], indices.count >= 2 else { continue }
            // 每个源只保留清晰度最高的一条
            var bestBySource: [String: VideoFile] = [:]
            for index in indices {
                let item = videos[index]
                let sourceId = item.sourceId ?? ""
                if let prev = bestBySource[sourceId] {
                    if resolutionRank(resolutionLabel(of: item)) > resolutionRank(resolutionLabel(of: prev)) {
                        bestBySource[sourceId] = item
                    }
                } else {
                    bestBySource[sourceId] = item
                }
            }
            guard bestBySource.count >= 2 else { continue }

            let candidates = bestBySource.values.map { item -> VideoFile in
                var copy = item
                copy.resolutionLabel = resolutionLabel(of: item)
                return copy
            }
            let scored = candidates.enumerated().map { index, item -> (item: VideoFile, score: Int, index: Int) in
                var score = 0
                if let label = item.resolutionLabel, !label.isEmpty { score += 10 }
                if let label = item.resolutionLabel, label == "1080P" || label == "4K" { score += 5 }
                if item.thumbnail?.isEmpty == false { score += 3 }
                if item.sourceType != "live" { score += 2 }
                return (item, score, index)
            }
            let representative = scored.sorted { a, b in
                a.score != b.score ? a.score > b.score : a.index < b.index
            }.first!.item

            let variants = candidates.map { item in
                SourceVariant(
                    id: item.id,
                    sourceId: item.sourceId ?? "",
                    sourceName: item.sourceName ?? "未知源",
                    url: item.networkUrl ?? item.path,
                    thumbnail: item.thumbnail,
                    isHls: item.isHls,
                    isDash: item.isDash,
                    extension: item.extension,
                    referer: item.referer,
                    resolutionLabel: item.resolutionLabel,
                    remarks: item.remarks
                )
            }.sorted { a, b in
                let ra = resolutionRank(a.resolutionLabel), rb = resolutionRank(b.resolutionLabel)
                if ra != rb { return ra > rb }
                return a.sourceName.localizedStandardCompare(b.sourceName) == .orderedAscending
            }

            mergedByKey[key] = representative
            newVariants[representative.id] = variants
        }

        VideoFile.registerVariants(newVariants)
        guard !mergedByKey.isEmpty else { return videos }

        var out: [VideoFile] = []
        var emitted = Set<String>()
        for (index, video) in videos.enumerated() {
            guard let key = keyByIndex[index], let merged = mergedByKey[key] else {
                out.append(video)
                continue
            }
            if emitted.contains(key) { continue }
            emitted.insert(key)
            out.append(merged)
        }
        return out
    }

    /// 把选中的线路换成可播放的条目（对齐 buildPlayableFromVariant）
    static func playable(from video: VideoFile, variant: SourceVariant) -> VideoFile {
        var copy = video
        copy.id = variant.id.isEmpty ? "\(variant.sourceId):\(variant.url)" : variant.id
        copy.sourceId = variant.sourceId
        copy.sourceName = variant.sourceName
        // 保持与数据库一致的合成 path（源ID:URL），否则 saveProgress 查不到 videos 行，
        // 卡片进度/继续观看不会更新；真实播放地址仍在 networkUrl。
        copy.path = variant.sourceId.isEmpty ? variant.url : "\(variant.sourceId):\(variant.url)"
        copy.networkUrl = variant.url
        copy.referer = variant.referer
        copy.thumbnail = variant.thumbnail ?? video.thumbnail
        let urlRange = NSRange(variant.url.startIndex..., in: variant.url)
        let isHlsUrl = hlsPattern?.firstMatch(in: variant.url, range: urlRange) != nil
        copy.isHls = variant.isHls || isHlsUrl
        copy.isDash = variant.isDash
        copy.extension = variant.extension.isEmpty ? video.extension : variant.extension
        copy.resolutionLabel = variant.resolutionLabel ?? video.resolutionLabel
        return copy
    }
}
