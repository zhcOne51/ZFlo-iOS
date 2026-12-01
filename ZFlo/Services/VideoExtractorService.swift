import Foundation

/// 联网解析：从视频页 URL 提取可播地址
/// 对标 VideoExtractor.ts 的 builtin 路径（非 yt-dlp）
final class VideoExtractorService {
    static let shared = VideoExtractorService()

    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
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

    private func fetch(url: String, headers: [String: String], timeout: TimeInterval = 30) async -> String? {
        guard let u = URL(string: url) else { return nil }
        var request = URLRequest(url: u)
        request.timeoutInterval = timeout
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,image/webp,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        } catch {
            return nil
        }
    }

    /// Range 探测 Content-Type（对齐 fetchContentType）
    private func fetchContentType(url: String, timeout: TimeInterval = 10) async -> String? {
        guard let u = URL(string: url) else { return nil }
        var request = URLRequest(url: u)
        request.timeoutInterval = timeout
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let ct = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")
            return ct?.lowercased()
        } catch {
            return nil
        }
    }

    // MARK: - 判断（对齐 isDirectVideoUrl / isVideoUrl / detectVideoType）

    private let videoExts: [String] = [".m3u8", ".mpd", ".mp4", ".webm", ".mkv", ".avi", ".mov", ".flv", ".ts", ".m4v", ".mpg", ".mpeg", ".ogg", ".ogv"]

    private func isDirectVideoUrl(_ url: String) -> Bool {
        guard let u = URL(string: url) else { return false }
        let path = u.path.lowercased()
        return videoExts.contains { path.hasSuffix($0) }
    }

    private func isVideoUrl(_ url: String) -> Bool {
        let lower = url.lowercased()
        if videoExts.contains(where: { lower.contains($0) }) { return true }
        return lower.contains("video") || lower.contains("stream") || lower.contains("play") || lower.contains("media")
    }

    private func detectVideoType(_ url: String, defaultType: String) -> String {
        let lower = url.lowercased()
        if lower.contains(".m3u8") || lower.contains("m3u8?") { return "hls" }
        if lower.contains(".mpd") || lower.contains("mpd?") { return "dash" }
        if lower.contains(".mp4") { return "mp4" }
        if lower.contains(".webm") { return "webm" }
        if lower.contains(".mkv") { return "direct" }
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
        var result = WebpageVideoInfo(videos: [], source: url)

        // 1) 直链快速路径
        if isDirectVideoUrl(url) {
            let type = detectVideoType(url, defaultType: "direct")
            let referer = getRefererFromHost(url)
            var headers: [String: String] = [:]
            if let referer { headers["Referer"] = referer }
            result.videos.append(ExtractedVideo(url: url, type: type, headers: headers))
            result.title = extractFilenameFromUrl(url)
            return result
        }

        // 1.5) Content-Type 探测
        if let ct = await fetchContentType(url: url), isVideoContentType(ct) {
            let type = detectTypeFromContentType(ct, url: url)
            let referer = getRefererFromHost(url)
            var headers: [String: String] = [:]
            if let referer { headers["Referer"] = referer }
            result.videos.append(ExtractedVideo(url: url, type: type, headers: headers))
            result.title = extractFilenameFromUrl(url)
            return result
        }

        // 1.8) B 站优先（fnval=1 MP4 合流）
        if url.contains("bilibili.com") || url.contains("b23.tv") {
            let biliVideos = await BilibiliExtractor.extract(url: url, html: "")
            if !biliVideos.isEmpty {
                result.videos = biliVideos
                result.title = extractFilenameFromUrl(url)
                return result
            }
        }

        // 2) 平台特判（腾讯 / abyss / youtube / vimeo / 短链）
        if let platformVideos = await extractPlatformVideos(url: url) {
            result.videos = platformVideos
            return result
        }

        // 3) 通用提取：抓 HTML → 正则扫
        guard let html = await fetch(url: url, headers: [:]) else {
            return result
        }
        result.title = extractTitle(html) ?? extractFilenameFromUrl(url)
        result.description = extractDescription(html)
        result.thumbnail = extractThumbnail(html, baseUrl: url)

        let videos = extractGeneric(html: html, baseUrl: url)
        if videos.isEmpty {
            // iframe embeds
            let iframes = extractIframeEmbeds(html, baseUrl: url)
            for iframeUrl in iframes {
                if let iframeHtml = await fetch(url: iframeUrl, headers: [:]) {
                    result.videos.append(contentsOf: extractGeneric(html: iframeHtml, baseUrl: iframeUrl))
                }
            }
        } else {
            result.videos = videos
        }

        result.videos = deduplicateVideos(result.videos)
        return result
    }

    private func extractPlatformVideos(url: String) async -> [ExtractedVideo]? {
        // 平台级提取：腾讯 / abyss / youtube / vimeo
        if url.contains("v.qq.com") || url.contains("qq.com") {
            if let html = await fetch(url: url, headers: [:]) {
                let videos = TencentExtractor.extract(html: html, url: url)
                if !videos.isEmpty { return videos }
            }
        }
        if url.contains("abyss.to") || url.contains("abyss.zone") || url.contains("abyss.site") ||
            url.contains("abyss7.") || url.contains("abyssfamily.") || url.contains("abysship.") {
            if let html = await fetch(url: url, headers: [:]) {
                let videos = AbyssExtractor.extract(html: html, url: url)
                if !videos.isEmpty { return videos }
            }
        }
        if url.contains("youtube.com") || url.contains("youtu.be") {
            if let html = await fetch(url: url, headers: [:]) {
                let videos = extractYouTube(html: html)
                if !videos.isEmpty { return videos }
            }
        }
        if url.contains("vimeo.com") {
            if let html = await fetch(url: url, headers: [:]) {
                let videos = extractVimeo(html: html)
                if !videos.isEmpty { return videos }
            }
        }
        // 短链
        if url.contains("short.icu") || url.contains("bit.ly") || url.contains("goo.gl") || url.contains("tinyurl.com") || url.contains("t.co") {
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

        func add(_ rawUrl: String, type: String, headers: [String: String] = defaultHeaders) {
            let url = resolveUrl(rawUrl, baseUrl: baseUrl)
            guard !seen.contains(url) else { return }
            seen.insert(url)
            videos.append(ExtractedVideo(url: url, type: detectVideoType(url, defaultType: type), headers: headers))
        }

        // iframe / embed
        let iframePattern = #"<(?:iframe|embed)[^>]+src\s*=\s*["']([^"']+)["']"#
        for match in regexMatches(iframePattern, in: html) {
            add(match, type: "direct")
        }

        let patterns: [(String, String)] = [
            (#"url\s*:\s*["']([^"']+\.(?:m3u8)[^"']*)["']"#, "hls"),
            (#"url\s*:\s*["']([^"']+\.(?:mpd)[^"']*)["']"#, "dash"),
            (#"["']([^"']+\.(?:m3u8)(?:\?[^"']*)?)["']"#, "hls"),
            (#"["']([^"']+\.(?:mpd)(?:\?[^"']*)?)["']"#, "dash"),
            (#"src\s*=\s*["']([^"']+\.(?:mp4|webm|mkv|avi)(?:\?[^"']*)?)["']"#, "mp4"),
            (#"<source[^>]+src\s*=\s*["']([^"']+)["']"#, "direct"),
            (#"<video[^>]+src\s*=\s*["']([^"']+)["']"#, "direct"),
            (#"["']([^"']+\.(?:mp4|webm|mkv)(?:\?[^"']*)?)["']"#, "mp4"),
            (#"videoUrl\s*[=:]\s*["']([^"']+)["']"#, "direct"),
            (#"video_url\s*[=:]\s*["']([^"']+)["']"#, "direct"),
            (#"playUrl\s*[=:]\s*["']([^"']+)["']"#, "direct"),
            (#"play_url\s*[=:]\s*["']([^"']+)["']"#, "direct"),
            (#"streamUrl\s*[=:]\s*["']([^"']+)["']"#, "direct"),
            (#"stream_url\s*[=:]\s*["']([^"']+)["']"#, "direct")
        ]

        for (pattern, type) in patterns {
            for match in regexMatches(pattern, in: html) {
                add(match, type: type)
            }
        }

        // JSON 内嵌提取
        let jsonPatterns = [
            #"window\.__INITIAL_STATE__\s*=\s*({[^;]+});"#,
            #"window\.__playinfo__\s*=\s*({[^;]+});"#,
            #"var\s+videoData\s*=\s*({[^;]+});"#
        ]
        for pattern in jsonPatterns {
            if let match = regexMatches(pattern, in: html).first {
                if match.hasPrefix("{"), let data = match.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) {
                    for video in extractVideosFromJson(json, baseUrl: baseUrl, headers: defaultHeaders, depth: 0) {
                        if !seen.contains(video.url) {
                            seen.insert(video.url)
                            videos.append(video)
                        }
                    }
                } else if !match.isEmpty {
                    add(match, type: "direct")
                }
            }
        }

        return deduplicateVideos(videos)
    }

    /// JSON 递归提取视频地址（对齐 extractVideosFromJson）
    func extractVideosFromJson(_ data: Any, baseUrl: String, headers: [String: String], depth: Int) -> [ExtractedVideo] {
        if depth > 10 { return [] }
        var videos: [ExtractedVideo] = []
        let videoKeys = ["url", "src", "source", "playUrl", "play_url", "videoUrl", "video_url", "streamUrl", "stream_url", "m3u8", "mpd"]

        if let s = data as? String {
            if isVideoUrl(s) {
                videos.append(ExtractedVideo(url: resolveUrl(s, baseUrl: baseUrl),
                                             type: detectVideoType(s, defaultType: "direct"),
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
                if let value = dict[key] as? String, isVideoUrl(value) {
                    var video = ExtractedVideo(url: resolveUrl(value, baseUrl: baseUrl),
                                               type: detectVideoType(value, defaultType: "direct"),
                                               headers: headers)
                    if let q = dict["quality"] as? String { video.quality = q }
                    if let w = dict["width"] as? Int, let h = dict["height"] as? Int {
                        video.resolution = "\(w)x\(h)"
                    } else if let r = dict["resolution"] as? String { video.resolution = r }
                    videos.append(video)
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
            if seen.contains(key) { continue }
            seen.insert(key)
            var merged = v
            if let existing = out.firstIndex(where: { normalizeUrl($0.url) == key }) {
                if v.quality != nil && out[existing].quality == nil { out[existing].quality = v.quality }
                if v.resolution != nil && out[existing].resolution == nil { out[existing].resolution = v.resolution }
                continue
            }
            out.append(merged)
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
        if url.hasPrefix("//") {
            guard let base = URL(string: baseUrl) else { return url }
            return "\(base.scheme ?? "https"):\(url)"
        }
        if url.hasPrefix("/") {
            guard let base = URL(string: baseUrl) else { return url }
            return "\(base.scheme ?? "https")://\(base.host ?? "")\(url)"
        }
        guard let resolved = URL(string: url, relativeTo: URL(string: baseUrl))?.absoluteString else { return url }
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

    /// 短链解析：跟随重定向拿最终 URL
    private func resolveShortUrl(_ url: String) async -> String? {
        guard let u = URL(string: url) else { return nil }
        var request = URLRequest(url: u)
        request.httpMethod = "HEAD"
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        var redirects = 0
        var current = request
        while redirects < Self.maxRedirects {
            do {
                let (_, response) = try await URLSession.shared.data(for: current)
                if let http = response as? HTTPURLResponse {
                    if (300..<400).contains(http.statusCode), let loc = http.value(forHTTPHeaderField: "Location") {
                        guard let newURL = URL(string: loc, relativeTo: current.url)?.absoluteString else { return nil }
                        current = URLRequest(url: URL(string: newURL)!)
                        current.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
                        redirects += 1
                        continue
                    }
                    return current.url?.absoluteString ?? url
                }
            } catch {
                return nil
            }
        }
        return nil
    }

    // MARK: - YouTube / Vimeo 提取（对齐 extractYouTube / extractVimeo）

    func extractYouTube(_ html: String) -> [ExtractedVideo] {
        var videos: [ExtractedVideo] = []
        let pattern = #"ytInitialPlayerResponse\s*=\s*({.+?});"#
        if let match = regexMatches(pattern, in: html).first,
           let data = match.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let streaming = json["streamingData"] as? [String: Any] {
            var formats: [[String: Any]] = (streaming["formats"] as? [[String: Any]]) ?? []
            formats += (streaming["adaptiveFormats"] as? [[String: Any]]) ?? []
            for fmt in formats {
                if let url = fmt["url"] as? String {
                    var v = ExtractedVideo(url: url, type: "mp4", headers: [:])
                    if let q = fmt["qualityLabel"] as? String { v.quality = q }
                    videos.append(v)
                }
            }
        }
        if videos.isEmpty { return extractGeneric(html: html, baseUrl: "https://www.youtube.com/") }
        return videos
    }

    func extractVimeo(_ html: String) -> [ExtractedVideo] {
        var videos: [ExtractedVideo] = []
        let pattern = #"var\s+config\s*=\s*({.+?});"#
        if let match = regexMatches(pattern, in: html).first,
           let data = match.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let request = json["request"] as? [String: Any],
           let files = request["files"] as? [String: Any],
           let progressive = files["progressive"] as? [[String: Any]] {
            for prog in progressive {
                if let url = prog["url"] as? String {
                    var v = ExtractedVideo(url: url, type: "mp4", headers: [:])
                    if let q = prog["quality"] as? String { v.quality = q }
                    if let w = prog["width"] as? Int, let h = prog["height"] as? Int {
                        v.resolution = "\(w)x\(h)"
                    }
                    videos.append(v)
                }
            }
        }
        if videos.isEmpty { return extractGeneric(html: html, baseUrl: "https://vimeo.com/") }
        return videos
    }

    // MARK: - 正则工具

    func regexMatches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        let matches = regex.matches(in: text, range: range)
        return matches.compactMap { match in
            guard match.numberOfRanges > 1 else { return nil }
            let r = match.range(at: 1)
            guard let swiftRange = Range(r, in: text) else { return nil }
            return String(text[swiftRange])
        }
    }
}
