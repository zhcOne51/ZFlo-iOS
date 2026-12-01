import Foundation

/// 源内容解析：对齐 src/main/services/source/SourceFetcher.ts
/// 支持 m3u / txt / json（苹果 CMS 采集）/ xml（仅校验）
enum SourceParser {

    // MARK: - 协议识别（对齐 detectProtocol）

    static func detectProtocol(url: String, explicit: String?) -> String {
        if let explicit, !explicit.isEmpty { return explicit }
        let path = url.split(separator: "?")[0].lowercased()
        if path.hasSuffix(".m3u") || path.hasSuffix(".m3u8") { return "m3u" }
        if path.hasSuffix(".txt") { return "txt" }
        if path.hasSuffix(".xml") { return "xml" }
        return "json"
    }

    /// 是否为苹果 CMS 风格采集接口地址（可翻页）
    static func isCollectorUrl(_ rawUrl: String) -> Bool {
        let url = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if url.isEmpty { return false }
        return url.lowercased().contains("api.php") ||
            url.lowercased().contains("provide/vod") ||
            url.lowercased().contains("/inc/api") ||
            url.lowercased().contains("/api/vod")
    }

    // MARK: - M3U 解析（对齐 parseM3uList）

    /// 直播协议白名单
    static func isChannelUrl(_ url: String) -> Bool {
        let lower = url.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") ||
            lower.hasPrefix("rtmp://") || lower.hasPrefix("rtmps://") ||
            lower.hasPrefix("rtp://") || lower.hasPrefix("rtsp://") ||
            lower.hasPrefix("udp://")
    }

    static func normalizeUrl(base: String, maybeRelative: String) -> String {
        if maybeRelative.isEmpty { return "" }
        if isChannelUrl(maybeRelative) { return maybeRelative }
        if maybeRelative.hasPrefix("//") { return "https:" + maybeRelative }
        if let url = URL(string: maybeRelative, relativeTo: URL(string: base)),
           url.absoluteString.hasPrefix("http") {
            return url.absoluteString
        }
        return maybeRelative
    }

    static func parseM3uList(text: String, source: SourceItem) -> [VideoFile] {
        let lines = text.components(separatedBy: CharacterSet.newlines)
        var out: [VideoFile] = []
        var pendingName: String?
        var pendingLogo: String?
        var pendingGroup: String?
        var pendingHeaders: [String: String]?

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            if line.hasPrefix("#EXTINF") {
                let namePart = line.contains(",") ? String(line[line.lastIndex(of: ",")!...].dropFirst()) : ""
                let name = namePart.trimmingCharacters(in: .whitespaces).isEmpty
                    ? attr(key: "tvg-name", in: line) ?? "未命名频道"
                    : namePart.trimmingCharacters(in: .whitespaces)
                pendingName = name
                pendingLogo = attr(key: "tvg-logo", in: line)
                pendingGroup = attr(key: "group-title", in: line)
                pendingHeaders = nil
                continue
            }

            if line.hasPrefix("#EXTVLCOPT") {
                if let range = line.range(of: "#EXTVLCOPT:(http-referrer|http-user-agent)=(.+)", options: .regularExpression) {
                    let matched = String(line[range])
                    let isReferer = matched.contains("http-referrer")
                    let value = matched.split(separator: "=").dropFirst().joined(separator: "=").trimmingCharacters(in: .whitespaces)
                    if pendingHeaders == nil { pendingHeaders = [:] }
                    pendingHeaders?[isReferer ? "Referer" : "User-Agent"] = value
                }
                continue
            }

            if line.hasPrefix("#") { continue }

            let url = normalizeUrl(base: source.url, maybeRelative: line)
            guard isChannelUrl(url) else { continue }
            out.append(buildEntry(source, name: pendingName ?? "未命名频道", url: url,
                                  group: pendingGroup ?? source.group,
                                  thumbnail: pendingLogo, headers: pendingHeaders))
            pendingName = nil
        }
        return out
    }

    static func attr(key: String, in line: String) -> String? {
        let pattern = "\(key)=\"([^\"]*)\""
        guard let range = line.range(of: pattern, options: .regularExpression, range: line.startIndex..<line.endIndex) else { return nil }
        let matched = String(line[range])
        guard let innerStart = matched.firstIndex(of: "\""), let innerEnd = matched.lastIndex(of: "\"") else { return nil }
        return String(matched[matched.index(after: innerStart)..<innerEnd])
    }

    // MARK: - TXT 解析（对齐 parseTxtList，TVBox #genre# 支持）

    static func parseTxtList(text: String, source: SourceItem) -> [VideoFile] {
        var out: [VideoFile] = []
        var currentGroup = ""
        for rawLine in text.components(separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            // TVBox 组头：`分组名,#genre#`
            if line.range(of: #"^(.+?)\s*,\s*#genre#\s*$"#, options: .regularExpression) != nil {
                currentGroup = line.components(separatedBy: ",")[0].trimmingCharacters(in: .whitespaces)
                continue
            }
            if line.hasPrefix("#") { continue }
            // 从行内切出地址
            guard let urlMatch = line.range(of: #"((?:https?|rtmp|rtmps|rtp|rtsp|udp):\/\/\S+)"#, options: .regularExpression) else { continue }
            var url = String(line[urlMatch])
            url = url.replacingOccurrences(of: #"[),;|"'<>]+$"#, with: "", options: .regularExpression)
            guard isChannelUrl(url) else { continue }
            let namePart = String(line[..<urlMatch.lowerBound])
                .replacingOccurrences(of: #"[,|\t]\s*$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            let parts = namePart.components(separatedBy: CharacterSet(charactersIn: ",|\t")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if parts.isEmpty { continue }
            let name = parts[parts.count - 1]
            let group = (parts.count >= 2 ? parts[0] : "")
            let finalGroup = group.isEmpty ? currentGroup : group
            let resolvedGroup = finalGroup.isEmpty ? source.group : finalGroup
            out.append(buildEntry(source, name: name, url: url, group: resolvedGroup))
        }
        return out
    }

    // MARK: - JSON 采集解析（对齐 parseVodJsonObject）

    static func extractVodList(_ json: Any?) -> [[String: Any]] {
        guard let json else { return [] }
        if let arr = json as? [[String: Any]] { return arr }
        if let dict = json as? [String: Any] {
            for key in ["list", "data", "result", "items", "videos"] {
                if let arr = dict[key] as? [[String: Any]] { return arr }
            }
            if let data = dict["data"] as? [String: Any], let arr = data["list"] as? [[String: Any]] { return arr }
            if let result = dict["result"] as? [String: Any], let arr = result["list"] as? [[String: Any]] { return arr }
        }
        return []
    }

    static func parseVodJson(_ text: String, source: SourceItem) -> [VideoFile] {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        return parseVodJsonObject(json, source: source)
    }

    static func parseVodJsonObject(_ json: Any, source: SourceItem) -> [VideoFile] {
        let list = extractVodList(json)
        var out: [VideoFile] = []

        for item in list {
            let baseName = stringField(item, ["vod_name", "name", "title"], fallback: "未命名").trimmingCharacters(in: .whitespaces)
            let group = stringField(item, ["type_name", "group"], fallback: source.group).trimmingCharacters(in: .whitespaces)
            let thumb = stringField(item, ["vod_pic", "pic", "cover", "thumbnail"], fallback: "")
            let playUrlRaw = stringField(item, ["vod_play_url", "play_url", "url", "vod_url", "playUrl"], fallback: "")
            let remarks = stringField(item, ["vod_remarks", "remarks", "note"], fallback: "").trimmingCharacters(in: .whitespaces)
            let description = cleanDescription(stringField(item, ["vod_content", "vod_blurb", "vod_des", "vod_intro", "description", "desc", "intro", "content", "blurb"], fallback: ""))

            let plays = parsePlayUrlField(playUrlRaw)
            if plays.isEmpty {
                // 直接播放地址（含数组）
                var directCandidates: [String] = []
                if let arr = item["vod_play_url"] as? [Any] ?? item["play_url"] as? [Any] ?? item["url"] as? [Any] {
                    directCandidates = arr.map { String(describing: $0) }
                } else {
                    directCandidates = [playUrlRaw.trimmingCharacters(in: .whitespaces)]
                }
                if let direct = directCandidates.first(where: { $0.lowercased().hasPrefix("http://") || $0.lowercased().hasPrefix("https://") }) {
                    out.append(buildEntry(source, name: baseName, url: direct, group: group, thumbnail: thumb, remarks: remarks, overview: description))
                }
                continue
            }

            for play in plays {
                let displayName = plays.count > 1 ? "\(baseName) · \(play.name)" : baseName
                out.append(buildEntry(source, name: displayName, url: play.url, group: group,
                                      thumbnail: thumb, remarks: remarks, overview: description))
            }
        }
        return out
    }

    static func stringField(_ dict: [String: Any], _ keys: [String], fallback: String) -> String {
        for key in keys {
            if let value = dict[key] {
                if let s = value as? String { return s }
                if let n = value as? NSNumber { return n.stringValue }
            }
        }
        return fallback
    }

    /// 简介清洗：去标签、解实体、压空白（对齐 cleanVodDescription）
    static func cleanDescription(_ raw: String) -> String {
        var text = String(raw.prefix(20000))
        var replacements: [(String, String)] = [
            ("<br\\s*/?>", "\n"), ("</p\\s*>", "\n"),
            ("<[^>]*>", " "),
            ("&nbsp;|&#160;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;|&apos;", "'")
        ]
        for (pattern, replacement) in replacements {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        text = text.replacingOccurrences(of: "\r", with: "")
        text = text.replacingOccurrences(of: #"[ \t\f\v]+"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4000))
    }

    /// 解析 vod_play_url：`集名$地址#集名$地址`、`$$$` 多线路、JSON 数组、裸地址
    /// 优先选含 m3u8 直链的线路（避开网页中转页）
    static func parsePlayUrlField(_ field: String) -> [(name: String, url: String)] {
        let trimmed = field.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // JSON 数组形式
        if trimmed.hasPrefix("[") {
            if let data = trimmed.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                var result: [(String, String)] = []
                for (i, item) in arr.enumerated() {
                    let name: String
                    let url: String
                    if let s = item as? String {
                        name = "播放\(i + 1)"
                        url = s.trimmingCharacters(in: .whitespaces)
                    } else if let d = item as? [String: Any] {
                        name = (d["name"] as? String) ?? "播放\(i + 1)"
                        url = ((d["url"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                    } else { continue }
                    if url.lowercased().hasPrefix("http://") || url.lowercased().hasPrefix("https://") {
                        result.append((name, url))
                    }
                }
                return result
            }
        }

        // `$$$` 多线路 → `#` 集数 → `$` 名称地址
        let groups = trimmed.components(separatedBy: "$$$").compactMap { group -> [(String, String)]? in
            let segs = group.components(separatedBy: "#").compactMap { seg -> (String, String)? in
                let parts = seg.split(separator: "$", maxSplits: 1, omittingEmptySubsequences: true)
                let name: String
                let url: String
                if parts.count == 2 {
                    name = String(parts[0]).trimmingCharacters(in: .whitespaces)
                    url = String(parts[1]).trimmingCharacters(in: .whitespaces)
                } else {
                    name = "播放"
                    url = seg.trimmingCharacters(in: .whitespaces)
                }
                let lower = url.lowercased()
                guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return nil }
                return (name.isEmpty ? "播放" : name, url)
            }
            return segs.isEmpty ? nil : segs
        }
        guard !groups.isEmpty else { return [] }

        // 优先含 m3u8 的线路
        if let preferred = groups.first(where: { group in
            group.contains(where: { play in
                play.url.lowercased().contains(".m3u8") || play.url.lowercased().contains("m3u8?")
            })
        }) {
            return preferred
        }
        return groups[0]
    }

    /// 按协议分发解析
    static func parseSourceContent(text: String, source: SourceItem, protocolType: String) -> [VideoFile] {
        switch protocolType {
        case "m3u": return parseM3uList(text: text, source: source)
        case "txt": return parseTxtList(text: text, source: source)
        case "xml": return [] // XML(EPG) 暂不产出可播放条目
        default: return parseVodJson(text, source: source)
        }
    }

    /// 归一化为 VideoFile（对齐 buildEntry）
    static func buildEntry(_ source: SourceItem,
                           name: String,
                           url: String,
                           group: String,
                           thumbnail: String? = nil,
                           remarks: String? = nil,
                           overview: String? = nil,
                           headers: [String: String]? = nil) -> VideoFile {
        let kind = inferMediaUrlKind(url)
        let sourceHeaders = source.headers
        let mergedHeaders = headers ?? sourceHeaders
        let pathOnly = source.url.split(separator: "?")[0].lowercased()
        let isChannelListSource = source.protocolType == "m3u" || source.protocolType == "txt" ||
            pathOnly.hasSuffix(".m3u") || pathOnly.hasSuffix(".m3u8") || pathOnly.hasSuffix(".txt")

        let resolutionLabel = parseResolutionLabel(name: name, remarks: remarks ?? "", url: url)

        return VideoFile(
            id: "\(source.id):\(url)",
            name: name,
            path: url,
            size: 0,
            `extension`: kind.ext,
            folderPath: "源:\(source.name)",
            thumbnail: thumbnail,
            sourceId: source.id,
            sourceName: source.name,
            sourceType: isChannelListSource ? "live" : source.type,
            networkUrl: url,
            isHls: kind.isHls,
            isDash: kind.isDash,
            referer: mergedHeaders["Referer"],
            remarks: remarks,
            resolutionLabel: resolutionLabel,
            sourceItemId: nil,
            createdAt: source.lastUpdated > 0 ? source.lastUpdated : Date().timeIntervalSince1970,
            dedupeKey: normalizeTitle(name)
        )
    }

    /// 按 URL 推断媒体类型（对齐 inferMediaUrlKind）
    static func inferMediaUrlKind(_ url: String) -> (ext: String, isHls: Bool, isDash: Bool) {
        let lower = url.lowercased().split(separator: "?")[0]
        if lower.hasSuffix(".m3u8") { return (".m3u8", true, false) }
        if lower.hasSuffix(".mpd") || lower.contains("dash") { return (".mpd", false, true) }
        if lower.hasSuffix(".mp4") { return (".mp4", false, false) }
        if lower.hasSuffix(".mkv") { return (".mkv", false, false) }
        if lower.hasSuffix(".webm") { return (".webm", false, false) }
        if lower.hasSuffix(".ts") { return (".ts", false, false) }
        if lower.hasSuffix(".m3u") { return (".m3u", true, false) }
        return (".mp4", false, false)
    }

    /// 清晰度标签解析（对齐 shared/videoDedupe.ts parseResolutionLabel）
    static func parseResolutionLabel(name: String, remarks: String, url: String) -> String? {
        let source = [name, remarks, url].joined(separator: " ")
        // 常见清晰度标记
        let patterns = ["4K", "1080P", "1080", "720P", "720", "超清", "高清", "标清"]
        for p in patterns {
            if source.uppercased().contains(p.uppercased()) { return p.uppercased() }
        }
        return nil
    }

    /// 标题归一化（对齐 normalizeVideoTitle，跨源去重键）
    static func normalizeTitle(_ title: String) -> String {
        var t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // 去常见修饰：清晰度/集数/年份尾巴
        t = t.replacingOccurrences(of: #"(?:[\[\(【《].*?[\]\)】》])"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"第?\s*[0-9一二三四五六七八九十百]+\s*[集话期]"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\d{4}"#, with: "", options: .regularExpression)
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.lowercased()
    }
}
