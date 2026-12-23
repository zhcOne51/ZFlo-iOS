import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 联网解析：从视频页 URL 提取可播地址
/// 对标 VideoExtractor.ts 的 builtin 路径（非 yt-dlp）
final class VideoExtractorService {
    static let shared = VideoExtractorService()

    static let userAgent = HTTPClient.desktopUserAgent
    static let maxRedirects = 10

    struct ExtractedVideo {
        var url: String
        var type: String        // hls / dash / mp4 / webm / direct / unknown
        var quality: String?
        var resolution: String?
        var headers: [String: String]
        var isEncrypted: Bool = false
        var encryptionMethod: String?
    }

    struct WebpageVideoInfo {
        var title: String?
        var description: String?
        var thumbnail: String?
        var duration: Double?
        var videos: [ExtractedVideo]
        var source: String
    }

    private init() {}

    // MARK: - HTTP 工具

    private func fetch(url: String, headers: [String: String], timeout: TimeInterval = 20) async -> String? {
        do {
            var merged = headers
            if merged["Referer"] == nil { merged["Referer"] = url }
            return try await HTTPClient.shared.text(url: url, headers: merged, timeout: timeout)
        } catch {
            return nil
        }
    }

    /// Range 探测 Content-Type（对齐 fetchContentType）
    private func fetchContentType(url: String, timeout: TimeInterval = 10) async -> String? {
        // 先 HEAD；部分站点不支持 HEAD 再退回 Range
        if let response = try? await HTTPClient.shared.request(
            url: url,
            headers: ["Accept": "*/*", "Range": "bytes=0-0"],
            timeout: timeout,
            method: "HEAD"
        ), let ct = response.headers.first(where: { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame })?.value {
            return ct.lowercased()
        }
        if let response = try? await HTTPClient.shared.request(
            url: url,
            headers: ["Accept": "*/*", "Range": "bytes=0-0"],
            timeout: timeout
        ), let ct = response.headers.first(where: { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame })?.value {
            return ct.lowercased()
        }
        return nil
    }

    // MARK: - 判断（对齐 isDirectVideoUrl / isVideoUrl / detectVideoType）

    private let videoExts: [String] = [".m3u8", ".mpd", ".mp4", ".webm", ".mkv", ".avi", ".mov",
                                       ".flv", ".ts", ".m4v", ".mpg", ".mpeg", ".ogg", ".ogv"]

    private func isDirectVideoUrl(_ url: String) -> Bool {
        let raw = SourceParser.normalizeEmbeddedURL(url)
        guard let u = URL(string: raw) else { return false }
        let path = u.path.lowercased()
        return videoExts.contains { path.hasSuffix($0) }
    }

    func isVideoUrl(_ url: String) -> Bool {
        let lower = SourceParser.normalizeEmbeddedURL(url).lowercased()
        if videoExts.contains(where: { lower.contains($0) }) { return true }
        return lower.contains("video") || lower.contains("stream") || lower.contains("play") || lower.contains("media")
    }

    /// JSON 递归提取时用的严格判定：必须是 http(s) 且带媒体扩展名/流关键字，
    /// 避免把 `"mediaType":"video"` 这类普通字段当成播放地址。
    private func isLikelyMediaURL(_ raw: String) -> Bool {
        let lower = SourceParser.normalizeEmbeddedURL(raw).lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return false }
        if videoExts.contains(where: { lower.contains($0) }) { return true }
        return lower.contains("m3u8") || lower.contains("stream") || lower.contains("playurl") || lower.contains("play_url")
    }

    private func detectVideoType(_ url: String, defaultType: String) -> String {
        let lower = SourceParser.normalizeEmbeddedURL(url).lowercased()
        if lower.contains(".m3u8") || lower.contains("m3u8?") { return "hls" }
        if lower.contains(".mpd") || lower.contains("mpd?") { return "dash" }
        if lower.contains(".mp4") { return "mp4" }
        if lower.contains(".webm") { return "webm" }
        if lower.contains(".mkv") { return "direct" }
        if lower.contains(".flv") { return "direct" }
        if lower.contains(".ts") { return "direct" }
        return defaultType
    }

    private func isVideoContentType(_ ct: String?) -> Bool {
        guard let ct else { return false }
        let lower = ct.lowercased()
        return lower.hasPrefix("video/") ||
            lower.contains("mpegurl") || lower.contains("x-mpegurl") || lower.contains("vnd.apple.mpegurl") ||
            lower.contains("dash+xml") || lower.contains("mp2t") || lower.contains("octet-stream")
    }

    // MARK: - 提取入口（对齐 extractFromUrl 的 builtin 路径）

    func extractFromUrl(_ url: String) async -> WebpageVideoInfo {
        var target = SourceParser.normalizeEmbeddedURL(url)
        // b23.tv 等 B 站短链先跟随重定向，否则 extractIds 拿不到 BV 号
        if target.contains("b23.tv") {
            if let resolved = await resolveShortUrl(target) { target = resolved }
        }
        var result = WebpageVideoInfo(videos: [], source: target)

        // 1) 直链快速路径
        if isDirectVideoUrl(target) {
            let type = detectVideoType(target, defaultType: "direct")
            let referer = getRefererFromHost(target)
            var headers: [String: String] = ["User-Agent": Self.userAgent]
            if let referer { headers["Referer"] = referer }
            result.videos.append(ExtractedVideo(url: target, type: type, headers: headers))
            result.title = extractFilenameFromUrl(target)
            return result
        }

        // 1.5) Content-Type 探测
        if let ct = await fetchContentType(url: target), isVideoContentType(ct) {
            let type = detectTypeFromContentType(ct, url: target)
            let referer = getRefererFromHost(target)
            var headers: [String: String] = ["User-Agent": Self.userAgent]
            if let referer { headers["Referer"] = referer }
            result.videos.append(ExtractedVideo(url: target, type: type, headers: headers))
            result.title = extractFilenameFromUrl(target)
            return result
        }

        // 1.8) B 站优先（需要 view API 的 cid + playurl fnval=1）
        if target.contains("bilibili.com") || target.contains("b23.tv") {
            let html = await fetch(url: target, headers: [:])
            let biliVideos = await BilibiliExtractor.extract(url: target, html: html ?? "")
            if !biliVideos.isEmpty {
                result.videos = biliVideos
                result.title = extractTitle(html ?? "") ?? extractFilenameFromUrl(target)
                return result
            }
        }

        // 2) 平台特判（腾讯 / abyss / youtube / vimeo / 短链）
        if let platformVideos = await extractPlatformVideos(url: target) {
            result.videos = platformVideos
            return result
        }

        // 3) 通用提取：抓 HTML → 正则扫
        guard let html = await fetch(url: target, headers: [:]) else {
            return result
        }
        result.title = extractTitle(html) ?? extractFilenameFromUrl(target)
        result.description = extractDescription(html)
        result.thumbnail = extractThumbnail(html, baseUrl: target)

        result.videos = extractGeneric(html: html, baseUrl: target)

        // iframe/embed 本身就是播放器页面，不能当作可播视频；递归抓取其 HTML。
        // 即使主页面已匹配到地址也继续尝试，影视站常常只在 iframe 里放真实 m3u8。
        let iframes = extractIframeEmbeds(html, baseUrl: target).filter { SourceParser.isHTTP($0) }
        var seenIframes = Set<String>()
        for iframeUrl in iframes.prefix(8) where seenIframes.insert(iframeUrl).inserted {
            if let iframeHtml = await fetch(url: iframeUrl, headers: ["Referer": target]) {
                result.videos.append(contentsOf: extractGeneric(html: iframeHtml, baseUrl: iframeUrl))
            }
        }

        result.videos = deduplicateVideos(result.videos)
        return result
    }

    private func extractPlatformVideos(url: String) async -> [ExtractedVideo]? {
        // 腾讯 / abyss / youtube / vimeo
        if url.contains("v.qq.com") || url.contains("qq.com") {
            if let html = await fetch(url: url, headers: [:]) {
                let videos = await TencentExtractor.extract(html: html, url: url)
                if !videos.isEmpty { return videos }
            }
        }
        if url.contains("abyss.to") || url.contains("abyss.zone") || url.contains("abyss.site") ||
            url.contains("abyss7.") || url.contains("abyssfamily.") || url.contains("abysship.") {
            if let html = await fetch(url: url, headers: [:]) {
                let videos = await AbyssExtractor.extract(html: html, url: url)
                if !videos.isEmpty { return videos }
            }
        }
        if url.contains("youtube.com") || url.contains("youtu.be") {
            if let html = await fetch(url: url, headers: [:]) {
                let videos = extractYouTube(html)
                if !videos.isEmpty { return videos }
            }
        }
        if url.contains("vimeo.com") {
            if let html = await fetch(url: url, headers: [:]) {
                let videos = extractVimeo(html)
                if !videos.isEmpty { return videos }
            }
        }
        // 短链
        if url.contains("short.icu") || url.contains("bit.ly") || url.contains("goo.gl") ||
            url.contains("tinyurl.com") || url.contains("t.co") {
            if let resolved = await resolveShortUrl(url) {
                if let html = await fetch(url: resolved, headers: [:]) {
                    let videos = extractGeneric(html: html, baseUrl: resolved)
                    if !videos.isEmpty { return videos }
                }
            }
        }
        return nil
    }

    private func detectTypeFromContentType(_ ct: String, url: String) -> String {
        if ct.contains("mpegurl") || ct.contains("vnd.apple.mpegurl") || ct.contains("x-mpegurl") { return "hls" }
        if ct.contains("dash+xml") { return "dash" }
        if ct.contains("mp4") { return "mp4" }
        if ct.contains("webm") { return "webm" }
        return detectVideoType(url, defaultType: "direct")
    }

    // MARK: - 通用正则提取（对齐 extractGeneric）

    func extractGeneric(html: String, baseUrl: String) -> [ExtractedVideo] {
        var videos: [ExtractedVideo] = []
        var seen = Set<String>()
        let defaultHeaders: [String: String] = ["Referer": baseUrl, "User-Agent": Self.userAgent]

        let nonMediaExt = [".jpg", ".jpeg", ".png", ".gif", ".webp", ".svg", ".ico", ".bmp",
                           ".js", ".css", ".json", ".xml", ".html", ".htm", ".txt", ".woff", ".woff2", ".ttf"]
        func add(_ rawUrl: String, type: String, headers: [String: String] = defaultHeaders) {
            let normalized = SourceParser.normalizeEmbeddedURL(rawUrl)
            let url = resolveUrl(normalized, baseUrl: baseUrl)
            guard url.hasPrefix("http"), !seen.contains(url) else { return }
            let lowerPath = (URL(string: url)?.path ?? "").lowercased()
            if nonMediaExt.contains(where: { lowerPath.hasSuffix($0) }) { return }
            seen.insert(url)
            videos.append(ExtractedVideo(url: url, type: detectVideoType(url, defaultType: type), headers: headers))
        }

        let patterns: [(String, String)] = [
            (#"url\s*:\s*["']([^"']+\.(?:m3u8)[^"']*)["']"#, "hls"),
            (#"url\s*:\s*["']([^"']+\.(?:mpd)[^"']*)["']"#, "dash"),
            (#"["']([^"']+\.(?:m3u8)(?:\?[^"']*)?)["']"#, "hls"),
            (#"["']([^"']+\.(?:mpd)(?:\?[^"']*)?)["']"#, "dash"),
            (#"src\s*=\s*["']([^"']+\.(?:mp4|webm|mkv|avi|flv|ts)(?:\?[^"']*)?)["']"#, "mp4"),
            (#"<source[^>]+src\s*=\s*["']([^"']+)["']"#, "direct"),
            (#"<video[^>]+src\s*=\s*["']([^"']+)["']"#, "direct"),
            (#"["']([^"']+\.(?:mp4|webm|mkv|flv)(?:\?[^"']*)?)["']"#, "mp4"),
            (#"videoUrl\s*[=:]\s*["']([^"']+)["']"#, "direct"),
            (#"video_url\s*[=:]\s*["']([^"']+)["']"#, "direct"),
            (#"playUrl\s*[=:]\s*["']([^"']+)["']"#, "direct"),
            (#"play_url\s*[=:]\s*["']([^"']+)["']"#, "direct"),
            (#"playurl\s*[=:]\s*["']([^"']+)["']"#, "direct"),
            (#"streamUrl\s*[=:]\s*["']([^"']+)["']"#, "direct"),
            (#"stream_url\s*[=:]\s*["']([^"']+)["']"#, "direct"),
            (#"file\s*:\s*["']([^"']+)["']"#, "direct"),
            (#"data-src\s*=\s*["']([^"']+)["']"#, "direct"),
            (#"data-video\s*=\s*["']([^"']+)["']"#, "direct"),
            (#""video"\s*:\s*\{[^}]*"url"\s*:\s*"([^"]+)""#, "direct"),
            (#""playurl"\s*:\s*"([^"]+)""#, "direct")
        ]

        for (pattern, type) in patterns {
            for match in regexMatches(pattern, in: html) {
                add(match, type: type)
            }
        }

        // JSON 内嵌提取：大括号计数，避免嵌套 JSON 被正则截断
        let jsonKeys = ["window.__INITIAL_STATE__", "window.__playinfo__", "window.videoData", "var videoData", "var videoConfig", "window.playerConfig"]
        for key in jsonKeys {
            guard let range = html.range(of: key) else { continue }
            guard let jsonText = Self.extractJSONObject(after: range.upperBound, in: html),
                  let json = SourceParser.jsonObject(from: jsonText) else { continue }
            for video in extractVideosFromJson(json, baseUrl: baseUrl, headers: defaultHeaders, depth: 0) {
                let normalized = SourceParser.normalizeEmbeddedURL(video.url)
                if !seen.contains(normalized) {
                    seen.insert(normalized)
                    videos.append(video)
                }
            }
        }

        return deduplicateVideos(videos)
    }

    /// JSON 递归提取视频地址（对齐 extractVideosFromJson）
    func extractVideosFromJson(_ data: Any, baseUrl: String, headers: [String: String], depth: Int) -> [ExtractedVideo] {
        if depth > 10 { return [] }
        var videos: [ExtractedVideo] = []
        let videoKeys = ["url", "src", "source", "playUrl", "play_url", "videoUrl", "video_url",
                         "streamUrl", "stream_url", "m3u8", "mpd", "file"]

        if let s = data as? String {
            let normalized = SourceParser.normalizeEmbeddedURL(s)
            if isLikelyMediaURL(normalized) {
                videos.append(ExtractedVideo(url: resolveUrl(normalized, baseUrl: baseUrl),
                                             type: detectVideoType(normalized, defaultType: "direct"),
                                             headers: headers))
            }
            return videos
        }

        if let arr = data as? [Any] {
            for item in arr {
                videos.append(contentsOf: extractVideosFromJson(item, baseUrl: baseUrl, headers: headers, depth: depth + 1))
            }
            return videos
        }

        if let dict = data as? [String: Any] {
            for key in videoKeys {
                if let value = dict[key] as? String {
                    let normalized = SourceParser.normalizeEmbeddedURL(value)
                    if isLikelyMediaURL(normalized) {
                        var video = ExtractedVideo(url: resolveUrl(normalized, baseUrl: baseUrl),
                                                   type: detectVideoType(normalized, defaultType: "direct"),
                                                   headers: headers)
                        if let q = dict["quality"] as? String { video.quality = q }
                        if let w = dict["width"] as? Int, let h = dict["height"] as? Int {
                            video.resolution = "\(w)x\(h)"
                        } else if let r = dict["resolution"] as? String {
                            video.resolution = r
                        }
                        videos.append(video)
                    }
                }
            }
            for (_, value) in dict {
                videos.append(contentsOf: extractVideosFromJson(value, baseUrl: baseUrl, headers: headers, depth: depth + 1))
            }
        }
        return videos
    }

    func deduplicateVideos(_ videos: [ExtractedVideo]) -> [ExtractedVideo] {
        var seen = Set<String>()
        var out: [ExtractedVideo] = []
        for v in videos {
            let key = normalizeUrl(v.url)
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            out.append(v)
        }
        return out
    }

    private func normalizeUrl(_ url: String) -> String {
        guard var components = URLComponents(string: url) else { return url }
        components.queryItems?.sort { $0.name < $1.name }
        return components.string ?? url
    }

    // MARK: - 工具函数

    func resolveUrl(_ url: String, baseUrl: String) -> String {
        let raw = SourceParser.normalizeEmbeddedURL(url)
        if raw.hasPrefix("//") {
            guard let base = URL(string: baseUrl) else { return raw }
            return "\(base.scheme ?? "https"):\(raw)"
        }
        if raw.hasPrefix("/") {
            guard let base = URL(string: baseUrl), let scheme = base.scheme else { return raw }
            var authority = base.host ?? ""
            if let port = base.port { authority += ":\(port)" }
            return "\(scheme)://\(authority)\(raw)"
        }
        guard let resolved = URL(string: raw, relativeTo: URL(string: baseUrl))?.absoluteString else { return raw }
        // 合并路径多余斜杠
        var out = resolved.replacingOccurrences(of: #"^(https?:\/\/)\/+"#, with: "$1", options: .regularExpression)
        out = out.replacingOccurrences(of: #"([^:])\/\/+"#, with: "$1/", options: .regularExpression)
        return out
    }

    func getRefererFromHost(_ url: String) -> String? {
        guard let u = URL(string: url) else { return nil }
        return "\(u.scheme ?? "https")://\(u.host ?? "")"
    }

    func extractFilenameFromUrl(_ url: String) -> String {
        guard let u = URL(string: url) else { return "network-video" }
        let filename = u.path.split(separator: "/").last.map(String.init) ?? "network-video"
        let decoded = filename.removingPercentEncoding ?? filename
        return decoded.contains(".") ? decoded : "\(decoded).mp4"
    }

    func extractTitle(_ html: String) -> String? {
        let patterns = [
            #"<title[^>]*>([^<]+)</title>"#,
            #"<meta\s+property=["']og:title["']\s+content=["']([^"']+)["']"#
        ]
        for p in patterns {
            if let match = regexMatches(p, in: html).first {
                let t = decodeHtmlEntities(match).trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return String(t.prefix(200)) }
            }
        }
        return nil
    }

    func extractDescription(_ html: String) -> String? {
        let patterns = [
            #"<meta\s+name=["']description["']\s+content=["']([^"']+)["']"#,
            #"<meta\s+property=["']og:description["']\s+content=["']([^"']+)["']"#
        ]
        for p in patterns {
            if let match = regexMatches(p, in: html).first {
                let t = decodeHtmlEntities(match).trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return String(t.prefix(500)) }
            }
        }
        return nil
    }

    func extractThumbnail(_ html: String, baseUrl: String) -> String? {
        let patterns = [
            #"<meta\s+property=["']og:image["']\s+content=["']([^"']+)["']"#,
            #"<meta\s+name=["']twitter:image["']\s+content=["']([^"']+)["']"#
        ]
        for p in patterns {
            if let match = regexMatches(p, in: html).first {
                return resolveUrl(match, baseUrl: baseUrl)
            }
        }
        return nil
    }

    func extractIframeEmbeds(_ html: String, baseUrl: String) -> [String] {
        let pattern = #"<(?:iframe|embed)[^>]+src\s*=\s*["']([^"']+)["']"#
        return regexMatches(pattern, in: html).map { resolveUrl($0, baseUrl: baseUrl) }
    }

    private func decodeHtmlEntities(_ text: String) -> String {
        var t = text
        let replacements: [(String, String)] = [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " ")
        ]
        for (k, v) in replacements { t = t.replacingOccurrences(of: k, with: v) }
        return t
    }

    /// 短链解析：URLSession/HTTPClient 自动跟随 3xx，最终地址在 response.url 上
    private func resolveShortUrl(_ url: String) async -> String? {
        if let response = try? await HTTPClient.shared.request(url: url, timeout: 10, method: "HEAD"),
           let final = response.finalURL?.absoluteString, final != url {
            return final
        }
        if let response = try? await HTTPClient.shared.request(url: url, timeout: 10),
           let final = response.finalURL?.absoluteString {
            return final
        }
        return nil
    }

    // MARK: - YouTube / Vimeo 提取

    func extractYouTube(_ html: String) -> [ExtractedVideo] {
        guard let range = html.range(of: "ytInitialPlayerResponse") else {
            return extractGeneric(html: html, baseUrl: "https://www.youtube.com/")
        }
        guard let jsonText = Self.extractJSONObject(after: range.upperBound, in: html),
              let data = jsonText.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streaming = json["streamingData"] as? [String: Any] else {
            return extractGeneric(html: html, baseUrl: "https://www.youtube.com/")
        }
        var videos: [ExtractedVideo] = []
        var formats: [[String: Any]] = (streaming["formats"] as? [[String: Any]]) ?? []
        formats += (streaming["adaptiveFormats"] as? [[String: Any]]) ?? []
        for fmt in formats {
            if let url = fmt["url"] as? String {
                var v = ExtractedVideo(url: url, type: "mp4", headers: ["User-Agent": Self.userAgent])
                if let q = fmt["qualityLabel"] as? String { v.quality = q }
                videos.append(v)
            }
        }
        return videos.isEmpty ? extractGeneric(html: html, baseUrl: "https://www.youtube.com/") : videos
    }

    func extractVimeo(_ html: String) -> [ExtractedVideo] {
        guard let range = html.range(of: "var config") ?? html.range(of: "window.playerConfig") else {
            return extractGeneric(html: html, baseUrl: "https://vimeo.com/")
        }
        guard let jsonText = Self.extractJSONObject(after: range.upperBound, in: html),
              let data = jsonText.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return extractGeneric(html: html, baseUrl: "https://vimeo.com/")
        }
        var videos: [ExtractedVideo] = []
        if let request = json["request"] as? [String: Any],
           let files = request["files"] as? [String: Any],
           let progressive = files["progressive"] as? [[String: Any]] {
            for prog in progressive {
                if let url = prog["url"] as? String {
                    var v = ExtractedVideo(url: url, type: "mp4", headers: ["User-Agent": Self.userAgent])
                    if let q = prog["quality"] as? String { v.quality = q }
                    if let w = prog["width"] as? Int, let h = prog["height"] as? Int {
                        v.resolution = "\(w)x\(h)"
                    }
                    videos.append(v)
                }
            }
        }
        return videos.isEmpty ? extractGeneric(html: html, baseUrl: "https://vimeo.com/") : videos
    }

    // MARK: - JSON / 正则工具

    /// 从 `after` 位置开始找第一个 JSON 对象/数组，按括号计数返回完整文本。
    /// 用于 window.__playinfo__ / ytInitialPlayerResponse / QZOutputJson 等嵌套 JSON。
    static func extractJSONObject(after index: String.Index, in text: String) -> String? {
        var i = index
        while i < text.endIndex {
            let ch = text[i]
            if ch.isWhitespace || ch == "=" { i = text.index(after: i); continue }
            break
        }
        guard i < text.endIndex, text[i] == "{" || text[i] == "[" else { return nil }
        let start = i
        var depth = 0
        var inString = false
        var escaped = false
        while i < text.endIndex {
            let ch = text[i]
            if escaped {
                escaped = false
                i = text.index(after: i)
                continue
            }
            if ch == "\\" && inString {
                escaped = true
                i = text.index(after: i)
                continue
            }
            if ch == "\"" {
                inString.toggle()
                i = text.index(after: i)
                continue
            }
            if !inString {
                if ch == "{" || ch == "[" {
                    depth += 1
                } else if ch == "}" || ch == "]" {
                    depth -= 1
                    if depth == 0 {
                        return String(text[start...i])
                    }
                }
            }
            i = text.index(after: i)
        }
        return nil
    }

    func regexMatches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        let matches = regex.matches(in: text, range: range)
        return matches.compactMap { match in
            let index = match.numberOfRanges > 1 ? 1 : 0
            let r = match.range(at: index)
            guard let swiftRange = Range(r, in: text) else { return nil }
            return String(text[swiftRange])
        }
    }
}
