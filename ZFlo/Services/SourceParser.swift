import Foundation

/// 源内容解析：对齐 src/main/services/source/SourceFetcher.ts
/// 支持 m3u / txt / json（苹果 CMS 采集）/ 订阅清单（TVBox sites/lives）
enum SourceParser {

    // MARK: - 文本与 JSON 基础

    /// 去掉 BOM / 首尾空白；采集站与订阅文件经常带 UTF-8 BOM
    static func normalizeText(_ text: String) -> String {
        var t = text
        if t.hasPrefix("\u{FEFF}") { t.removeFirst() }
        t = t.replacingOccurrences(of: "\u{FEFF}", with: "")
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 网络响应解码：UTF-8 → GB18030 → Big5 → Latin1
    static func decodeText(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8) { return normalizeText(s) }
        // kCFStringEncodingGB_18030_2000 转 NSStringEncoding 后的稳定值
        let gb18030 = String.Encoding(rawValue: 0x80000632)
        if let s = String(data: data, encoding: gb18030) { return normalizeText(s) }
        let big5 = String.Encoding(rawValue: 0x80000A03)
        if let s = String(data: data, encoding: big5) { return normalizeText(s) }
        return normalizeText(String(data: data, encoding: .isoLatin1) ?? "")
    }

    /// 宽容 JSON 解析：去 BOM、剥离 JSONP 外壳、去尾随逗号
    static func jsonObject(from text: String) -> Any? {
        let t = normalizeText(text)
        guard !t.isEmpty else { return nil }

        // JSONP: callback({...}); / jsonp123([...]);
        if let first = t.firstIndex(where: { $0 == "{" || $0 == "[" }),
           let last = t.lastIndex(where: { $0 == "}" || $0 == "]" }),
           first <= last {
            let candidate = String(t[first...last])
            if let obj = parseJSON(candidate) { return obj }
        }
        return parseJSON(t)
    }

    private static let trailingCommaRegex: NSRegularExpression? =
        try? NSRegularExpression(pattern: #",\s*([}\]])"#)

    private static func parseJSON(_ text: String) -> Any? {
        // 快路径：先直接解析原始 UTF-8 数据（99% 采集接口返回标准 JSON，耗时 30~50ms 而不是几百 ms）
        if let rawData = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: rawData, options: [.fragmentsAllowed]) {
            return obj
        }
        // 兜底：字节级剥离 // 与 /* */ 注释（绝不用 Character 逐字 append，慢 10 倍以上）
        let cleaned = stripJSONCommentsBytes(text)
        if let data = cleaned.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            return obj
        }
        // 尾随逗号：{"a":1,}（用预编译 NSRegularExpression）
        if let regex = trailingCommaRegex {
            let ns = NSMutableString(string: cleaned)
            regex.replaceMatches(in: ns, range: NSRange(location: 0, length: ns.length), withTemplate: "$1")
            if let d = (ns as String).data(using: .utf8) {
                return try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed])
            }
        }
        return nil
    }

    /// 字节级剥离 JSON 注释：O(n) 纯 [UInt8] 扫描，中文/emoji 多时也不会因 Character 步进退化
    private static func stripJSONCommentsBytes(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count)
        var i = 0
        let n = bytes.count
        var inString = false
        var escaped = false
        while i < n {
            let b = bytes[i]
            if escaped {
                out.append(b); escaped = false; i += 1; continue
            }
            if b == 92 && inString { // '\'
                out.append(b); escaped = true; i += 1; continue
            }
            if b == 34 { // '"'
                inString.toggle(); out.append(b); i += 1; continue
            }
            if !inString, b == 47, i + 1 < n { // '/'
                let next = bytes[i + 1]
                if next == 47 { // '//'
                    i += 2
                    while i < n && bytes[i] != 10 { i += 1 }
                    continue
                }
                if next == 42 { // '/*'
                    i += 2
                    while i + 1 < n {
                        if bytes[i] == 42 && bytes[i + 1] == 47 {
                            i += 2
                            break
                        }
                        i += 1
                    }
                    continue
                }
            }
            out.append(b)
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func asString(_ value: Any?) -> String? {
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    private static func asInt(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func asBool(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        if let s = value as? String {
            switch s.trimmingCharacters(in: .whitespaces).lowercased() {
            case "1", "true", "yes", "on", "active", "enabled", "enable", "ok": return true
            case "0", "false", "no", "off", "disabled", "disable", "inactive": return false
            default: return nil
            }
        }
        return nil
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    // MARK: - 协议识别（对齐 detectProtocol / sniffSubscriptionFormat）

    static func detectProtocol(url: String, explicit: String?) -> String {
        if let explicit, !explicit.isEmpty { return explicit }
        let path = url.split(separator: "?")[0].lowercased()
        if path.hasSuffix(".m3u") || path.hasSuffix(".m3u8") { return "m3u" }
        if path.hasSuffix(".txt") { return "txt" }
        if path.hasSuffix(".xml") { return "xml" }
        return "json"
    }

    /// 按正文嗅探格式，不只看 URL 后缀（订阅地址经常没有扩展名）
    static func sniffProtocol(text: String, urlHint: String? = nil) -> String {
        let t = normalizeText(text)
        guard !t.isEmpty else { return detectProtocol(url: urlHint ?? "", explicit: nil) }
        let head = String(t.prefix(4096))
        if head.hasPrefix("#EXTM3U") || head.contains("#EXTINF") { return "m3u" }
        if head.hasPrefix("{") || head.hasPrefix("[") {
            if jsonObject(from: t) != nil { return "json" }
        }
        if head.hasPrefix("<?xml") || head.hasPrefix("<rss") || head.hasPrefix("<tv") || head.hasPrefix("<epg") {
            return "xml"
        }
        if head.range(of: #"(?m)^\s*\S.*,\s*https?://"#, options: .regularExpression) != nil ||
            head.range(of: #"(?m)^https?://"#, options: .regularExpression) != nil {
            return "txt"
        }
        if let urlHint {
            return detectProtocol(url: urlHint, explicit: nil)
        }
        return "txt"
    }

    /// 是否为苹果 CMS 风格采集接口地址（可翻页）
    static func isCollectorUrl(_ rawUrl: String) -> Bool {
        let url = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if url.isEmpty { return false }
        return url.contains("api.php") ||
            url.contains("provide/vod") ||
            url.contains("/inc/api") ||
            url.contains("/api/vod")
    }

    // MARK: - 地址工具

    static func isHTTP(_ url: String) -> Bool {
        let lower = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    /// 直播协议白名单
    static func isChannelUrl(_ url: String) -> Bool {
        let lower = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") ||
            lower.hasPrefix("rtmp://") || lower.hasPrefix("rtmps://") ||
            lower.hasPrefix("rtp://") || lower.hasPrefix("rtsp://") ||
            lower.hasPrefix("udp://")
    }

    static func normalizeUrl(base: String, maybeRelative: String) -> String {
        let raw = normalizeEmbeddedURL(maybeRelative)
        if raw.isEmpty { return "" }
        if isChannelUrl(raw) { return raw }
        if raw.hasPrefix("//") { return "https:" + raw }
        if let url = URL(string: raw, relativeTo: URL(string: base)),
           url.absoluteString.hasPrefix("http") {
            return url.absoluteString
        }
        return raw
    }

    /// 网页/JSON 里常见的转义地址还原：`https:\/\/a.com`、`/`
    static func normalizeEmbeddedURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: "\\/", with: "/")
        s = s.replacingOccurrences(of: "\\u002F", with: "/")
        s = s.replacingOccurrences(of: "\\u002f", with: "/")
        s = s.replacingOccurrences(of: "&amp;", with: "&")
        s = s.replacingOccurrences(of: "&#38;", with: "&")
        s = s.replacingOccurrences(of: "&quot;", with: "\"")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func hostname(_ url: String) -> String {
        URL(string: url)?.host ?? url
    }

    // MARK: - M3U 解析（对齐 parseM3uList）

    static func parseM3uList(text: String, source: SourceItem) -> [VideoFile] {
        let body = normalizeText(text)
        guard !body.isEmpty else { return [] }

        // 单条 m3u8 流（不是频道清单）：直接作为一条直播/点播地址。
        // HLS 媒体清单本身也带 #EXTINF（每个分片一行），不能按频道拆分。
        let isMediaPlaylist = body.contains("#EXT-X-TARGETDURATION") ||
            body.contains("#EXT-X-STREAM-INF") ||
            body.contains("#EXT-X-MEDIA-SEQUENCE")
        if isMediaPlaylist {
            return [buildEntry(source,
                               name: source.name.isEmpty ? "直播流" : source.name,
                               url: source.url,
                               group: source.group)]
        }

        let lines = body.components(separatedBy: CharacterSet.newlines)
        var out: [VideoFile] = []
        var pendingName: String?
        var pendingLogo: String?
        var pendingGroup: String?
        var pendingHeaders: [String: String]?
        var currentGroup: String?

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

            if line.hasPrefix("#EXTGRP") {
                currentGroup = line.split(separator: ":", maxSplits: 1).dropFirst().first.map {
                    String($0).trimmingCharacters(in: .whitespaces)
                }
                continue
            }

            if line.hasPrefix("#EXTVLCOPT") {
                if let range = line.range(of: "#EXTVLCOPT:(http-referrer|http-user-agent)=(.+)", options: .regularExpression) {
                    let matched = String(line[range])
                    let isReferer = matched.lowercased().contains("http-referrer")
                    let value = matched.split(separator: "=").dropFirst().joined(separator: "=").trimmingCharacters(in: .whitespaces)
                    if pendingHeaders == nil { pendingHeaders = [:] }
                    pendingHeaders?[isReferer ? "Referer" : "User-Agent"] = value
                }
                continue
            }

            if line.hasPrefix("#") { continue }

            let url = normalizeUrl(base: source.url, maybeRelative: line)
            guard isChannelUrl(url) else {
                pendingName = nil
                pendingLogo = nil
                pendingGroup = nil
                pendingHeaders = nil
                continue
            }
            out.append(buildEntry(source,
                                  name: pendingName ?? "未命名频道",
                                  url: url,
                                  group: pendingGroup ?? currentGroup ?? source.group,
                                  thumbnail: pendingLogo,
                                  headers: pendingHeaders))
            pendingName = nil
            pendingLogo = nil
            pendingGroup = nil
            pendingHeaders = nil
        }
        return out
    }

    static func attr(key: String, in line: String) -> String? {
        // 纯字符串查找替代正则编译（M3U 每行 EXTINF 会调 3~4 次，正则编译在万级频道上要耗数秒）
        let needle = key + "=\""
        guard let startRange = line.range(of: needle) else { return nil }
        let rest = line[startRange.upperBound...]
        guard let endQuote = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<endQuote])
    }

    // MARK: - TXT 解析（对齐 parseTxtList，TVBox #genre# 支持）

    static func parseTxtList(text: String, source: SourceItem) -> [VideoFile] {
        let body = normalizeText(text)
        var out: [VideoFile] = []
        var currentGroup = ""
        for rawLine in body.components(separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            // TVBox 组头：`分组名,#genre#`
            if line.range(of: #"^(.+?)\s*,\s*#genre#\s*$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                currentGroup = line.components(separatedBy: ",")[0].trimmingCharacters(in: .whitespaces)
                continue
            }
            if line.hasPrefix("#") { continue }
            // 从行内切出地址
            guard let urlMatch = line.range(of: #"((?:https?|rtmp|rtmps|rtp|rtsp|udp):\/\/[^\s|,;"'<>]+)"#, options: [.regularExpression, .caseInsensitive]) else { continue }
            var url = normalizeEmbeddedURL(String(line[urlMatch]))
            url = url.replacingOccurrences(of: #"[),;|"'<>]+$"#, with: "", options: .regularExpression)
            guard isChannelUrl(url) else { continue }
            let namePart = String(line[..<urlMatch.lowerBound])
                .replacingOccurrences(of: #"[,|\t]\s*$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            let parts = namePart.components(separatedBy: CharacterSet(charactersIn: ",|\t"))
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if parts.isEmpty { continue }
            let name = parts[parts.count - 1]
            let group = (parts.count >= 2 ? parts[0] : "")
            let finalGroup = group.isEmpty ? (currentGroup.isEmpty ? source.group : currentGroup) : group
            out.append(buildEntry(source, name: name, url: url, group: finalGroup))
        }
        return out
    }

    // MARK: - JSON 采集解析（对齐 parseVodJsonObject）

    static func extractVodList(_ json: Any?) -> [[String: Any]] {
        guard let json else { return [] }
        if let arr = json as? [[String: Any]] { return arr }
        // 顶层数组里混有裸 URL 字符串：按直接播放地址处理
        if let arr = json as? [Any] {
            let mapped = arr.compactMap { item -> [String: Any]? in
                if let s = item as? String { return ["url": s] }
                if let d = item as? [String: Any] { return d }
                return nil
            }
            if !mapped.isEmpty { return mapped }
        }
        if let dict = json as? [String: Any] {
            for key in ["list", "data", "result", "items", "videos", "rows"] {
                if let arr = dict[key] as? [[String: Any]] { return arr }
            }
            if let data = dict["data"] as? [String: Any] {
                for key in ["list", "items", "videos", "rows"] {
                    if let arr = data[key] as? [[String: Any]] { return arr }
                }
            }
            if let result = dict["result"] as? [String: Any] {
                for key in ["list", "items", "videos"] {
                    if let arr = result[key] as? [[String: Any]] { return arr }
                }
            }
            // 单个媒体条目（不是列表包裹）
            let keys = Set(dict.keys.map { $0.lowercased() })
            if !keys.isDisjoint(with: ["vod_name", "vod_play_url", "play_url", "vod_id"]) {
                return [dict]
            }
            // { "名称": "http://..." } 映射
            let mapped = dict.compactMap { key, value -> [String: Any]? in
                guard let s = value as? String, isHTTP(s) else { return nil }
                return ["name": key, "url": s]
            }
            if !mapped.isEmpty { return mapped }
        }
        return []
    }

    static func parseVodJson(_ text: String, source: SourceItem) -> [VideoFile] {
        guard let json = jsonObject(from: text) else { return [] }
        return parseVodJsonObject(json, source: source)
    }

    static func parseVodJsonObject(_ json: Any, source: SourceItem) -> [VideoFile] {
        let list = extractVodList(json)
        var out: [VideoFile] = []

        for item in list {
            let baseName = stringField(item, ["vod_name", "name", "title"], fallback: "未命名")
                .trimmingCharacters(in: .whitespaces)
            let group = stringField(item, ["type_name", "group"], fallback: source.group)
                .trimmingCharacters(in: .whitespaces)
            let thumb = stringField(item, ["vod_pic", "pic", "cover", "thumbnail"], fallback: "")
            let remarks = stringField(item, ["vod_remarks", "remarks", "note"], fallback: "")
                .trimmingCharacters(in: .whitespaces)
            let description = cleanDescription(stringField(item,
                                                           ["vod_content", "vod_blurb", "vod_des", "vod_intro",
                                                            "description", "desc", "intro", "content", "blurb"],
                                                           fallback: ""))
            let playValue: Any? = item["vod_play_url"] ?? item["play_url"] ?? item["url"] ??
                item["vod_url"] ?? item["playUrl"]

            var plays: [(name: String, url: String)] = []
            if let s = playValue as? String {
                plays = parsePlayUrlField(s)
            } else if let arr = playValue as? [Any] {
                plays = parsePlayArray(arr)
            }

            if plays.isEmpty {
                // 直接播放地址（字符串或数组）
                var directCandidates: [String] = []
                if let arr = playValue as? [Any] {
                    directCandidates = arr.compactMap { value in
                        if let s = value as? String { return s }
                        if let d = value as? [String: Any] {
                            return (d["url"] as? String) ?? (d["file"] as? String) ?? (d["src"] as? String)
                        }
                        return nil
                    }
                } else if let s = playValue as? String {
                    directCandidates = [s]
                }
                if let direct = directCandidates
                    .map({ normalizeEmbeddedURL($0).trimmingCharacters(in: .whitespaces) })
                    .first(where: { isChannelUrl($0) && !isSourceEndpoint($0) }) {
                    out.append(buildEntry(source, name: baseName, url: direct, group: group,
                                          thumbnail: thumb, remarks: remarks, overview: description))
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
        // 预编译标签替换（限制标签内长度防止 < < < 大量未闭合尖括号造成回溯）
        if let regex = htmlTagRegex {
            let ns = NSMutableString(string: text)
            regex.replaceMatches(in: ns, range: NSRange(location: 0, length: ns.length), withTemplate: " ")
            text = ns as String
        }
        // 简单实体/空白全部走原生字符串替换（不走正则编译！3 万条简介每条编译 8 次正则曾耗时数秒）
        let literalReplacements: [(String, String)] = [
            ("<br>", "\n"), ("<br/>", "\n"), ("<br />", "\n"), ("</p>", "\n"),
            ("&nbsp;", " "), ("&#160;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("\r", "")
        ]
        for (pattern, replacement) in literalReplacements {
            if text.contains(pattern) { text = text.replacingOccurrences(of: pattern, with: replacement) }
        }
        // 压空白：纯字符串折叠连续空格/换行，O(n) 无正则
        var out = ""
        out.reserveCapacity(min(text.count, 4096))
        var lastSpace = false
        var lastNewline = false
        for ch in text {
            if ch == "\n" {
                if lastNewline && out.last == "\n" {
                    // 最多保留两个换行
                    if out.count >= 2, out.dropLast().last == "\n" { continue }
                    continue
                }
                out.append(ch)
                lastNewline = true
                lastSpace = false
            } else if ch == " " || ch == "\t" {
                if !lastSpace { out.append(" ") }
                lastSpace = true
                lastNewline = false
            } else {
                out.append(ch)
                lastSpace = false
                lastNewline = false
            }
            if out.count >= 4000 { break }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parsePlayArray(_ arr: [Any]) -> [(name: String, url: String)] {
        var result: [(name: String, url: String)] = []
        for (i, item) in arr.enumerated() {
            let name: String
            let url: String
            if let s = item as? String {
                name = "播放\(i + 1)"
                url = normalizeEmbeddedURL(s)
            } else if let d = item as? [String: Any] {
                name = (d["name"] as? String) ?? (d["title"] as? String) ?? "播放\(i + 1)"
                url = normalizeEmbeddedURL((d["url"] as? String) ?? (d["file"] as? String) ?? (d["src"] as? String) ?? "")
            } else {
                continue
            }
            if isChannelUrl(url), !isSourceEndpoint(url) {
                result.append((name, url))
            }
        }
        return result
    }

    /// 解析 vod_play_url：`集名$地址#集名$地址`、`$$$` 多线路、JSON 数组、裸地址
    /// 优先选含 m3u8/mpd 直链的线路（避开网页中转页）
    static func parsePlayUrlField(_ field: String) -> [(name: String, url: String)] {
        let trimmed = normalizeEmbeddedURL(field)
        guard !trimmed.isEmpty else { return [] }

        // JSON 数组形式
        if trimmed.hasPrefix("["), let json = jsonObject(from: trimmed), let arr = json as? [Any] {
            let result = parsePlayArray(arr)
            if !result.isEmpty { return result }
        }

        // `$$$` 多线路 → `#` 集数 → `$` 名称地址
        var groups: [[(name: String, url: String)]] = []
        for group in trimmed.components(separatedBy: "$$$") {
            var segs: [(name: String, url: String)] = []
            for seg in group.components(separatedBy: "#") {
                let name: String
                let url: String
                if let dollar = seg.firstIndex(of: "$") {
                    name = String(seg[..<dollar]).trimmingCharacters(in: .whitespaces)
                    url = normalizeEmbeddedURL(String(seg[seg.index(after: dollar)...]))
                } else {
                    name = "播放"
                    url = normalizeEmbeddedURL(seg)
                }
                guard isChannelUrl(url), !isSourceEndpoint(url) else { continue }
                segs.append((name.isEmpty ? "播放" : name, url))
            }
            if !segs.isEmpty { groups.append(segs) }
        }
        guard !groups.isEmpty else { return [] }

        // 优先含 m3u8/mpd 的线路
        for group in groups {
            if group.contains(where: { play in
                let lower = play.url.lowercased()
                return lower.contains(".m3u8") || lower.contains("m3u8?") ||
                    lower.contains(".mpd") || lower.contains("mpd?")
            }) {
                return group
            }
        }
        return groups[0]
    }

    /// 按协议分发解析
    static func parseSourceContent(text: String, source: SourceItem, protocolType: String) -> [VideoFile] {
        let body = normalizeText(text)
        guard !body.isEmpty else { return [] }
        // 频道列表源拿到 HTML 防护页时不能把页面里的脚本/链接当成频道
        let lower = body.lowercased()
        if (protocolType == "m3u" || protocolType == "txt"),
           lower.contains("<html") || lower.contains("<!doctype") {
            return []
        }
        // 快路径：JSON 协议且正文以 { 或 [ 开头时直接解析一次 JSON，绝不先 sniff（sniff 会把 JSON 完整解析一遍再解析第二遍）
        let effective: String
        if protocolType == "json", body.first == "{" || body.first == "[" {
            effective = "json"
        } else {
            let sniffed = sniffProtocol(text: body, urlHint: source.url)
            // 显式协议与正文明显不符时以正文为准（常见：源地址无后缀但返回 m3u）
            effective = (protocolType == "json" && sniffed == "m3u") ||
                (protocolType == "m3u" && sniffed == "json") ? sniffed : protocolType
        }

        switch effective {
        case "m3u": return parseM3uList(text: body, source: source)
        case "txt": return parseTxtList(text: body, source: source)
        case "xml": return [] // XML(EPG) 暂不产出可播放条目
        default: return parseVodJson(body, source: source)
        }
    }

    // MARK: - 订阅清单解析（对齐 parseSubscriptionToVodSources / TVBox）

    struct SourceCandidate: Equatable {
        var name: String
        var url: String
        var type: String            // vod / live
        var protocolType: String?   // json / m3u / txt
        var group: String
        var headers: [String: String] = [:]
        var enabled: Bool = true
        var remark: String? = nil
    }

    /// 解析订阅正文为「源清单」。支持：
    /// - TVBox `{sites:[{api,name,type}], lives:[{url,name}]}`
    /// - JSON 数组 / {list|data|sources|sites|apis|items} / {名称:地址}
    /// - M3U：EXTINF 名称 + 下一行接口地址
    /// - TXT：`分组,名称,地址` / `名称,地址` / 裸地址
    /// - 正文本身是采集接口媒体库时，把订阅自身当作一个点播源
    static func parseSubscriptionSources(text: String, source: SourceItem) -> [SourceCandidate] {
        let body = normalizeText(text)
        let fallbackGroup = source.group.isEmpty ? "订阅导入" : source.group
        guard !body.isEmpty else { return [] }

        if let json = jsonObject(from: body) {
            if let dict = json as? [String: Any],
               dict["sites"] is [Any] || dict["lives"] is [Any] {
                // TVBox 配置只走专用解析：解析结果为空也不要把 sites 当通用候选再导入一遍
                return parseTvbox(dict, fallbackGroup: fallbackGroup)
            }

            // 先按「源清单」解析。{sources}/{list}/{apis}/{items}/{data.list} 里
            // 的 {name,url} 很容易被 looksLikeMediaLibrary 误判成媒体库，所以顺序不能反。
            var out: [SourceCandidate] = []
            for raw in extractSubscriptionList(json) {
                if let text = raw as? String {
                    let url = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard isHTTP(url), isSourceEndpoint(url) else { continue }
                    let type = inferSourceType(url: url, explicit: nil)
                    out.append(SourceCandidate(
                        name: hostname(url),
                        url: url,
                        type: type,
                        protocolType: inferProtocol(url: url, type: type),
                        group: fallbackGroup
                    ))
                    continue
                }
                guard let dict = raw as? [String: Any],
                      let candidate = normalizeCandidate(dict, fallbackGroup: fallbackGroup) else { continue }
                out.append(candidate)
            }
            if !out.isEmpty { return dedupeCandidates(out) }

            // 没有源候选，且正文像媒体库：订阅自身就是一个点播源
            if extractVodList(json).isEmpty == false || looksLikeMediaLibrary(json) {
                return [SourceCandidate(
                    name: source.name.isEmpty ? "订阅媒体库" : source.name,
                    url: source.url,
                    type: "vod",
                    protocolType: "json",
                    group: fallbackGroup,
                    headers: source.headers,
                    remark: "由订阅内容识别为单个采集接口"
                )]
            }
            return []
        }

        // 声称 JSON 但解析失败：不要降级成 TXT，否则会把 JSON 标点当成 URL
        if body.hasPrefix("{") || body.hasPrefix("[") {
            return []
        }

        // HTML 防护页/错误页/XML 不能当订阅清单解析（否则页面里的 URL 会被导成源）
        let lower = body.lowercased()
        if lower.contains("<html") || lower.contains("<!doctype") ||
            lower.contains("<?xml") || lower.hasPrefix("<rss") ||
            lower.hasPrefix("<tv") || lower.hasPrefix("<epg") {
            return []
        }
        // JSONP 外壳解析失败同样不要降级成 TXT
        if lower.contains("jsonp") || lower.contains("callback(") {
            return []
        }

        if body.hasPrefix("#EXTM3U") || body.contains("#EXTINF") {
            return dedupeCandidates(parseSubscriptionM3U(body, source: source, fallbackGroup: fallbackGroup))
        }
        return dedupeCandidates(parseSubscriptionText(body, fallbackGroup: fallbackGroup))
    }

    private static func parseTvbox(_ json: [String: Any], fallbackGroup: String) -> [SourceCandidate] {
        var out: [SourceCandidate] = []

        if let sites = json["sites"] as? [Any] {
            for raw in sites {
                guard let site = raw as? [String: Any] else { continue }
                let rawAPI = (asString(site["api"]) ?? asString(site["url"]) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                // 对齐桌面：TVBox 站点地址去掉末尾斜杠，避免与手加源/其它订阅重复
                let api = rawAPI.replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression)
                guard isHTTP(api) else { continue }
                // XML 接口本应用无法解析，导入后只会是死源
                if api.lowercased().contains("/at/xml") || api.lowercased().contains("at/xml") { continue }
                let type = asInt(site["type"]) ?? -1
                if type == 3 { continue }
                if isSpider(api) { continue }
                let importable = type == 1 || (type < 0 && isCMSAPI(api))
                guard importable else { continue }
                out.append(SourceCandidate(
                    name: trimmedNonEmpty(asString(site["name"])) ?? hostname(api),
                    url: api,
                    type: "vod",
                    protocolType: "json",
                    group: fallbackGroup,
                    headers: parseHeaders(site["headers"]),
                    enabled: asBool(site["enabled"]) ?? true,
                    remark: trimmedNonEmpty(asString(site["ext"]))
                ))
            }
        }

        if let lives = json["lives"] as? [Any] {
            for raw in lives {
                guard let live = raw as? [String: Any] else { continue }
                let url = (asString(live["url"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard isHTTP(url) else { continue }
                let type = asInt(live["type"]) ?? 0
                if type != 0 { continue }
                let lower = url.lowercased()
                guard lower.contains(".m3u") || lower.contains(".m3u8") || lower.contains(".txt") else { continue }
                out.append(SourceCandidate(
                    name: trimmedNonEmpty(asString(live["name"])) ?? hostname(url),
                    url: url,
                    type: "live",
                    protocolType: lower.contains(".txt") ? "txt" : "m3u",
                    group: fallbackGroup,
                    headers: parseHeaders(live["headers"]),
                    enabled: true
                ))
            }
        }
        return dedupeCandidates(out)
    }

    private static func extractSubscriptionList(_ json: Any) -> [Any] {
        if let arr = json as? [Any] { return arr }
        guard let dict = json as? [String: Any] else { return [] }
        let keys = ["list", "data", "sources", "sites", "apis", "items", "videos", "rows"]
        for key in keys {
            if let arr = dict[key] as? [Any] { return arr }
        }
        if let data = dict["data"] as? [String: Any] {
            for key in keys {
                if let arr = data[key] as? [Any] { return arr }
            }
        }
        // { "名称": "地址" } 映射
        var mapped: [[String: Any]] = []
        for (key, value) in dict {
            if let s = value as? String, isHTTP(s) {
                mapped.append(["name": key, "url": s])
            }
        }
        return mapped
    }

    private static func normalizeCandidate(_ raw: [String: Any], fallbackGroup: String) -> SourceCandidate? {
        let url = (pickField(raw, ["url", "api", "apiurl", "api_url", "link", "address",
                                   "endpoint", "site_url", "host", "base"]) as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard isHTTP(url) else { return nil }

        // 通用 JSON 里 {name,url} 既可能是源清单，也可能是媒体列表。
        // 只有显式 API 字段或 URL 本身像采集接口/订阅文件时才当源；
        // 直链视频留给「媒体库」分支处理。
        let explicitSourceKeys = ["api", "apiurl", "api_url", "endpoint", "site_url", "host", "base"]
        let hasExplicitSourceKey = explicitSourceKeys.contains { raw[$0] is String }
        guard hasExplicitSourceKey || isSourceEndpoint(url) else { return nil }

        let kind = pickField(raw, ["kind", "type", "source_type", "sourcetype", "media_type"])
        let kindNum = asInt(kind)
        if kindNum == 3 { return nil }
        let explicitType: String?
        if let kindNum {
            explicitType = kindNum == 0 ? "live" : "vod"
        } else {
            explicitType = kind as? String
        }
        let type = inferSourceType(url: url, explicit: explicitType)
        let protocolRaw = pickField(raw, ["protocol", "format", "type_format"])
        let protocolType = normalizeProtocol(protocolRaw) ?? inferProtocol(url: url, type: type)

        return SourceCandidate(
            name: trimmedNonEmpty(pickField(raw, ["name", "title", "vod_name", "label", "api_name",
                                                 "site_name", "sitename"]) as? String) ?? hostname(url),
            url: url,
            type: type,
            protocolType: protocolType,
            group: trimmedNonEmpty(pickField(raw, ["group", "group_name", "groupname",
                                                   "category", "cate", "tag", "class"]) as? String) ?? fallbackGroup,
            headers: parseHeaders(pickField(raw, ["headers", "header"])),
            enabled: asBool(pickField(raw, ["enabled", "enable", "active", "status"])) ?? true,
            remark: trimmedNonEmpty(pickField(raw, ["remark", "desc", "description", "note", "comment"]) as? String)
        )
    }

    private static func parseSubscriptionM3U(_ text: String, source: SourceItem, fallbackGroup: String) -> [SourceCandidate] {
        // 单路 HLS 媒体/主清单：整份内容就是一个直播源，不能把每个 .ts 分片拆成源
        let isMediaPlaylist = text.contains("#EXT-X-TARGETDURATION") ||
            text.contains("#EXT-X-STREAM-INF") ||
            text.contains("#EXT-X-MEDIA-SEQUENCE")
        if isMediaPlaylist {
            return [SourceCandidate(
                name: source.name.isEmpty ? "直播源" : source.name,
                url: source.url,
                type: "live",
                protocolType: "m3u",
                group: fallbackGroup,
                headers: source.headers
            )]
        }

        var out: [SourceCandidate] = []
        var pendingName: String?
        var pendingGroup: String?
        var pendingHeaders: [String: String]?

        for rawLine in text.components(separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXTINF") {
                let namePart = line.contains(",") ? String(line[line.lastIndex(of: ",")!...].dropFirst()) : ""
                pendingName = trimmedNonEmpty(namePart) ?? attr(key: "tvg-name", in: line)
                pendingGroup = attr(key: "group-title", in: line)
                pendingHeaders = nil
                continue
            }
            if line.hasPrefix("#EXTVLCOPT") {
                if let range = line.range(of: "#EXTVLCOPT:(http-referrer|http-user-agent)=(.+)", options: .regularExpression) {
                    let matched = String(line[range])
                    let isReferer = matched.lowercased().contains("http-referrer")
                    let value = matched.split(separator: "=").dropFirst().joined(separator: "=")
                        .trimmingCharacters(in: .whitespaces)
                    if pendingHeaders == nil { pendingHeaders = [:] }
                    pendingHeaders?[isReferer ? "Referer" : "User-Agent"] = value
                }
                continue
            }
            if line.hasPrefix("#") { continue }

            let url = normalizeUrl(base: source.url, maybeRelative: line)
            guard isHTTP(url) else { continue }
            out.append(SourceCandidate(
                name: pendingName ?? hostname(url),
                url: url,
                type: inferSourceType(url: url, explicit: nil),
                protocolType: inferProtocol(url: url, type: inferSourceType(url: url, explicit: nil)),
                group: pendingGroup ?? fallbackGroup,
                headers: pendingHeaders ?? [:]
            ))
            pendingName = nil
            pendingGroup = nil
            pendingHeaders = nil
        }
        return out
    }

    private static func parseSubscriptionText(_ text: String, fallbackGroup: String) -> [SourceCandidate] {
        var out: [SourceCandidate] = []
        for rawLine in text.components(separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.components(separatedBy: CharacterSet(charactersIn: ",|\t"))
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let rawURL = parts.last?.trimmingCharacters(in: CharacterSet(charactersIn: "),;|\"'<>"))
            guard let url = rawURL, isHTTP(url) else {
                // 单 token URL
                if let range = line.range(of: #"https?://\S+"#, options: .regularExpression) {
                    let u = String(line[range]).trimmingCharacters(in: CharacterSet(charactersIn: "),;|\"'<>"))
                    if isHTTP(u) {
                        out.append(SourceCandidate(name: hostname(u), url: u,
                                                   type: inferSourceType(url: u, explicit: nil),
                                                   protocolType: inferProtocol(url: u, type: inferSourceType(url: u, explicit: nil)),
                                                   group: fallbackGroup))
                    }
                }
                continue
            }
            let name = parts.count >= 2 ? parts[parts.count - 2] : hostname(url)
            let group = parts.count >= 3 ? parts[0] : fallbackGroup
            out.append(SourceCandidate(
                name: name,
                url: url,
                type: inferSourceType(url: url, explicit: nil),
                protocolType: inferProtocol(url: url, type: inferSourceType(url: url, explicit: nil)),
                group: group
            ))
        }
        return out
    }

    private static func dedupeCandidates(_ list: [SourceCandidate]) -> [SourceCandidate] {
        var seen = Set<String>()
        var out: [SourceCandidate] = []
        for candidate in list {
            let key = candidate.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            out.append(candidate)
        }
        return out
    }

    private static func pickField(_ dict: [String: Any], _ aliases: [String]) -> Any? {
        var lower: [String: Any] = [:]
        for (k, v) in dict { lower[k.lowercased()] = v }
        for alias in aliases {
            if let v = lower[alias], !(v is NSNull) {
                if let s = v as? String, s.isEmpty { continue }
                return v
            }
        }
        return nil
    }

    private static func parseHeaders(_ raw: Any?) -> [String: String] {
        if let dict = raw as? [String: Any] {
            var out: [String: String] = [:]
            for (k, v) in dict {
                if let s = asString(v), !s.isEmpty { out[k] = s }
            }
            return out
        }
        if let s = raw as? String {
            var out: [String: String] = [:]
            for line in s.components(separatedBy: CharacterSet.newlines) {
                guard let idx = line.firstIndex(of: ":") else { continue }
                let k = String(line[..<idx]).trimmingCharacters(in: .whitespaces)
                let v = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
                if !k.isEmpty && !v.isEmpty { out[k] = v }
            }
            return out
        }
        return [:]
    }

    /// 采集接口/订阅文件地址：不能当作视频播放地址
    private static func isSourceEndpoint(_ url: String) -> Bool {
        let lower = url.lowercased()
        let path = lower.split(separator: "?").first.map(String.init) ?? lower
        return isCollectorUrl(url) || path.hasSuffix(".json") ||
            lower.contains("provide/vod") || lower.contains("/api.php") ||
            lower.contains("/api/vod") || lower.contains("/inc/api")
    }

    private static func isCMSAPI(_ url: String) -> Bool {
        let lower = url.lowercased()
        return lower.contains("/api.php/provide/vod") ||
            lower.contains("provide/vod") ||
            lower.contains("/inc/api") ||
            lower.contains("/api/vod")
    }

    private static func isSpider(_ url: String) -> Bool {
        let lower = url.lowercased()
        let path = lower.split(separator: "?").first.map(String.init) ?? lower
        return path.hasPrefix("csp_") || path.hasSuffix(".jar") || path.hasSuffix(".js") || path.hasSuffix(".py")
    }

    static func inferSourceType(url: String, explicit: Any?) -> String {
        let raw = (asString(explicit) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        if !raw.isEmpty {
            if ["live", "iptv", "stream", "m3u", "channel", "tv", "0"].contains(raw) { return "live" }
            if ["vod", "movie", "video", "api", "collect", "1"].contains(raw) { return "vod" }
            if raw.contains("直播") || raw.contains("频道") { return "live" }
            if raw.contains("点播") || raw.contains("影视") { return "vod" }
        }
        let lower = url.lowercased()
        let path = lower.split(separator: "?").first.map(String.init) ?? lower
        if path.hasSuffix(".m3u") || path.hasSuffix(".m3u8") || path.hasSuffix(".txt") { return "live" }
        if path.contains("/live/") || path.contains("/iptv/") || path.contains("/channel") { return "live" }
        if lower.contains("iptv") || lower.contains("live") || lower.contains("channel") { return "live" }
        return "vod"
    }

    private static func normalizeProtocol(_ raw: Any?) -> String? {
        guard let s = asString(raw)?.lowercased(), !s.isEmpty else { return nil }
        if s.contains("m3u") { return "m3u" }
        if s.contains("txt") || s.contains("text") { return "txt" }
        if s.contains("xml") || s.contains("epg") { return "xml" }
        return "json"
    }

    private static func inferProtocol(url: String, type: String) -> String {
        let lower = url.lowercased()
        let path = lower.split(separator: "?").first.map(String.init) ?? lower
        if path.hasSuffix(".m3u") || path.hasSuffix(".m3u8") { return "m3u" }
        if path.hasSuffix(".txt") { return "txt" }
        if path.hasSuffix(".xml") { return "xml" }
        if isCollectorUrl(url) { return "json" }
        return type == "live" ? "m3u" : "json"
    }

    /// 判断 JSON 是否明显是「源清单」（而不是媒体库）。用于把误加为点播的
    /// TVBox / JSON 源列表自动转成订阅，避免 parseVodJsonObject 把源地址当播放地址。
    static func isSubscriptionPayload(_ json: Any) -> Bool {
        if let dict = json as? [String: Any] {
            if dict["sites"] is [Any] || dict["lives"] is [Any] { return true }
            let keys = ["sources", "apis", "list", "data", "items", "videos", "rows"]
            for key in keys {
                if let arr = dict[key] as? [[String: Any]], isSourceDescriptorList(arr) { return true }
            }
            if let data = dict["data"] as? [String: Any] {
                for key in keys {
                    if let arr = data[key] as? [[String: Any]], isSourceDescriptorList(arr) { return true }
                }
            }
        }
        if let arr = json as? [[String: Any]], isSourceDescriptorList(arr) { return true }
        return false
    }

    private static func isSourceDescriptorList(_ arr: [[String: Any]]) -> Bool {
        guard !arr.isEmpty else { return false }
        return arr.allSatisfy { item in
            let keys = Set(item.keys.map { $0.lowercased() })
            let mediaKeys: Set<String> = ["vod_play_url", "play_url", "vod_name", "vod_id", "vod_pic"]
            if !keys.isDisjoint(with: mediaKeys) { return false }
            let urlKeys = ["url", "api", "apiurl", "api_url", "link", "endpoint", "site_url", "host", "base"]
            guard let url = urlKeys.compactMap({ item[$0] as? String }).first else { return false }
            // 源清单里的地址通常是采集接口/订阅文件，不是视频直链
            let lower = url.lowercased()
            let path = lower.split(separator: "?").first.map(String.init) ?? lower
            return isCollectorUrl(url) || lower.contains("api.php") ||
                lower.contains("/api/") || path.hasSuffix(".json")
        }
    }

    private static func looksLikeMediaLibrary(_ json: Any, depth: Int = 0) -> Bool {
        if depth > 3 { return false }
        if let arr = json as? [Any] {
            return arr.contains { looksLikeMediaLibrary($0, depth: depth + 1) }
        }
        if let dict = json as? [String: Any] {
            let keys = Set(dict.keys.map { $0.lowercased() })
            if !keys.isDisjoint(with: ["vod_name", "vod_id", "vod_play_url", "play_url", "vod_pic"]) {
                return true
            }
            if keys.contains("name") &&
                !keys.isDisjoint(with: ["play_url", "url", "vod_play_url", "pic", "cover"]) &&
                keys.isDisjoint(with: ["api", "apiurl", "api_url", "endpoint"]) {
                return true
            }
            return dict.values.contains { looksLikeMediaLibrary($0, depth: depth + 1) }
        }
        return false
    }

    // MARK: - 归一化为 VideoFile（对齐 buildEntry）

    static func buildEntry(_ source: SourceItem,
                           name: String,
                           url: String,
                           group: String,
                           thumbnail: String? = nil,
                           remarks: String? = nil,
                           overview: String? = nil,
                           headers: [String: String]? = nil) -> VideoFile {
        let kind = inferMediaUrlKind(url)
        let mergedHeaders = headers ?? source.headers
        let pathOnly = source.url.split(separator: "?")[0].lowercased()
        let isChannelListSource = source.protocolType == "m3u" || source.protocolType == "txt" ||
            source.type == "live" ||
            pathOnly.hasSuffix(".m3u") || pathOnly.hasSuffix(".m3u8") || pathOnly.hasSuffix(".txt")

        let resolutionLabel = parseResolutionLabel(name: name, remarks: remarks ?? "", url: url)
        let cover = thumbnail.flatMap { raw -> String? in
            let value = normalizeEmbeddedURL(raw)
            guard !value.isEmpty else { return nil }
            return normalizeUrl(base: source.url, maybeRelative: value)
        }

        // path 列有 UNIQUE 约束；源条目用 `源ID:URL` 作为合成 path，
        // 真实播放地址放 networkUrl。这样不同源收录同一地址时不会互相覆盖。
        let syntheticPath = "\(source.id):\(url)"
        return VideoFile(
            id: syntheticPath,
            name: name,
            path: syntheticPath,
            size: 0,
            `extension`: kind.ext,
            folderPath: "源:\(source.name)",
            thumbnail: cover,
            sourceId: source.id,
            sourceName: source.name,
            sourceType: isChannelListSource ? "live" : source.type,
            networkUrl: url,
            isHls: kind.isHls,
            isDash: kind.isDash,
            referer: mergedHeaders["Referer"],
            userAgent: mergedHeaders["User-Agent"],
            remarks: remarks,
            resolutionLabel: resolutionLabel,
            sourceItemId: nil,
            createdAt: source.lastUpdated > 0 ? source.lastUpdated : Date().timeIntervalSince1970,
            dedupeKey: normalizeTitle(name)
        )
    }

    /// 按 URL 推断媒体类型（对齐 inferMediaUrlKind）
    static func inferMediaUrlKind(_ url: String) -> (ext: String, isHls: Bool, isDash: Bool) {
        let raw = url.trimmingCharacters(in: .whitespacesAndNewlines)
        // 纯字符串切片取 path（比逐条 URL(string:) 快百倍，消除 Foundation URL 初始化开销）
        var pathSlice = raw[...]
        if let qIdx = pathSlice.firstIndex(of: "?") {
            pathSlice = pathSlice[..<qIdx]
        }
        if let hashIdx = pathSlice.firstIndex(of: "#") {
            pathSlice = pathSlice[..<hashIdx]
        }
        if let slash = pathSlice.lastIndex(of: "/") {
            pathSlice = pathSlice[pathSlice.index(after: slash)...]
        }
        let path = pathSlice.lowercased()
        if path.hasSuffix(".m3u8") { return (".m3u8", true, false) }
        if path.hasSuffix(".m3u") { return (".m3u", true, false) }
        if path.hasSuffix(".mpd") { return (".mpd", false, true) }
        if path.hasSuffix(".mp4") { return (".mp4", false, false) }
        if path.hasSuffix(".mkv") { return (".mkv", false, false) }
        if path.hasSuffix(".webm") { return (".webm", false, false) }
        if path.hasSuffix(".ts") { return (".ts", false, false) }
        if path.hasSuffix(".flv") { return (".flv", false, false) }
        if path.hasSuffix(".mov") { return (".mov", false, false) }
        if path.hasSuffix(".avi") { return (".avi", false, false) }
        if path.hasSuffix(".wmv") { return (".wmv", false, false) }
        if path.hasSuffix(".m4v") { return (".m4v", false, false) }
        if path.hasSuffix(".mpg") || path.hasSuffix(".mpeg") { return (".mpg", false, false) }
        if path.hasSuffix(".3gp") { return (".3gp", false, false) }
        if path.hasSuffix(".rmvb") { return (".rmvb", false, false) }
        if path.hasSuffix(".rm") { return (".rm", false, false) }
        if path.hasSuffix(".ogg") { return (".ogg", false, false) }
        if path.hasSuffix(".ogv") { return (".ogv", false, false) }
        // 伪后缀/无后缀：在完整 URL（含查询串）里再嗅探一次
        let lower = raw.lowercased()
        if lower.contains(".m3u8") { return (".m3u8", true, false) }
        if lower.contains(".mpd") { return (".mpd", false, true) }
        return ("http", false, false)
    }

    /// 清晰度标签解析（对齐 shared/videoDedupe.ts parseResolutionLabel）
    static func parseResolutionLabel(name: String, remarks: String, url: String) -> String? {
        let source = [name, remarks, url].joined(separator: " ")
        let patterns = ["4K", "1080P", "1080", "720P", "720", "超清", "高清", "标清"]
        for p in patterns {
            if source.uppercased().contains(p.uppercased()) { return p.uppercased() }
        }
        return nil
    }

    /// 标题归一化（对齐 normalizeVideoTitle，跨源去重键）
    private static let titleBracketRegex = try? NSRegularExpression(pattern: #"(?:\[[^\[\]]{0,80}\]|\([^\(\)]{0,80}\)|【[^【】]{0,80}】|《[^《》]{0,80}》)"#)
    private static let titleEpRegex = try? NSRegularExpression(pattern: #"第?\s*[0-9一二三四五六七八九十百]+\s*[集话期]"#)
    private static let titleYearRegex = try? NSRegularExpression(pattern: #"\d{4}"#)
    private static let htmlTagRegex = try? NSRegularExpression(pattern: #"<[^<>]{0,300}>"#)

    static func normalizeTitle(_ title: String) -> String {
        var t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        for regex in [titleBracketRegex, titleEpRegex, titleYearRegex] {
            guard let regex else { continue }
            let ns = NSMutableString(string: t)
            regex.replaceMatches(in: ns, range: NSRange(location: 0, length: ns.length), withTemplate: "")
            t = ns as String
        }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.lowercased()
    }
}
