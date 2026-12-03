import Foundation

/// 平台提取器：B站 / 腾讯 / Abyss（对齐桌面 extractors/）
enum BilibiliExtractor {
    static let referer = "https://www.bilibili.com"
    static let userAgent = VideoExtractorService.userAgent

    private static func headers() -> [String: String] {
        ["Referer": referer, "User-Agent": userAgent]
    }

    /// 从 URL 提取 BV/av 号与分 P
    static func extractIds(from url: String) -> (bvid: String?, aid: String?, page: Int?) {
        guard let u = URL(string: url) else { return (nil, nil, nil) }
        let path = u.path
        let page = u.queryItems.first(where: { $0.name == "p" }).flatMap { Int($0.value ?? "") }
        if let bv = regexFirst(#"/BV([\w]+)(?:/|$|\?)"#, in: path) {
            return ("BV" + bv, nil, page)
        }
        if let av = regexFirst(#"/av(\d+)(?:/|$|\?)"#, in: path) {
            return (nil, av, page)
        }
        return (nil, nil, nil)
    }

    /// 主提取：view API 取 cid → playurl fnval=1 拿 MP4 合流直链
    /// 失败时用页面 __playinfo__ 兜底（需要调用方传入 HTML）
    static func extract(url: String, html: String) async -> [VideoExtractorService.ExtractedVideo] {
        let ids = extractIds(from: url)
        var result: [VideoExtractorService.ExtractedVideo] = []

        if ids.bvid != nil || ids.aid != nil {
            if let cid = await fetchCid(bvid: ids.bvid, aid: ids.aid, page: ids.page) {
                result = await fetchMp4PlayUrl(bvid: ids.bvid, aid: ids.aid, cid: cid)
            }
        }

        // 页面 __playinfo__（大括号计数提取）
        if result.isEmpty, !html.isEmpty {
            result = parsePlayInfo(html)
        }
        return result
    }

    /// 获取 cid：view 接口；分 P 从 pages 里取对应页
    static func fetchCid(bvid: String?, aid: String?, page: Int?) async -> Int? {
        let param: String
        if let bvid { param = "bvid=\(bvid)" }
        else if let aid { param = "aid=\(aid)" }
        else { return nil }

        guard let json = await fetchJson(url: "https://api.bilibili.com/x/web-interface/view?\(param)"),
              let dict = json as? [String: Any],
              (dict["code"] as? NSNumber)?.intValue == 0,
              let data = dict["data"] as? [String: Any] else { return nil }

        if let page, page > 1,
           let pages = data["pages"] as? [[String: Any]],
           let pageData = pages.first(where: { ($0["page"] as? NSNumber)?.intValue == page }),
           let cid = (pageData["cid"] as? NSNumber)?.intValue {
            return cid
        }
        if let cid = (data["cid"] as? NSNumber)?.intValue { return cid }
        if let pages = data["pages"] as? [[String: Any]],
           let first = pages.first,
           let cid = (first["cid"] as? NSNumber)?.intValue {
            return cid
        }
        return nil
    }

    /// 调用 playurl API 获取 MP4 合流格式（fnval=1 → durl）
    static func fetchMp4PlayUrl(bvid: String?, aid: String?, cid: Int) async -> [VideoExtractorService.ExtractedVideo] {
        let qualities: [(Int, String)] = [(80, "1080P"), (64, "720P"), (32, "480P"), (16, "360P")]

        for (qn, quality) in qualities {
            guard var components = URLComponents(string: "https://api.bilibili.com/x/player/playurl") else { continue }
            var items = [
                URLQueryItem(name: "cid", value: "\(cid)"),
                URLQueryItem(name: "fnval", value: "1"),
                URLQueryItem(name: "fnver", value: "0"),
                URLQueryItem(name: "qn", value: "\(qn)"),
                URLQueryItem(name: "fourk", value: "1"),
                URLQueryItem(name: "platform", value: "html5"),
                URLQueryItem(name: "high_quality", value: "1")
            ]
            if let bvid { items.append(URLQueryItem(name: "bvid", value: bvid)) }
            else if let aid { items.append(URLQueryItem(name: "avid", value: aid)) }
            components.queryItems = items
            guard let apiUrl = components.url?.absoluteString,
                  let json = await fetchJson(url: apiUrl),
                  let dict = json as? [String: Any],
                  (dict["code"] as? NSNumber)?.intValue == 0,
                  let data = dict["data"] as? [String: Any] else { continue }

            let durl = data["durl"] as? [[String: Any]] ?? []
            let urls = durl.compactMap { item -> String? in
                guard let raw = item["url"] as? String else { return nil }
                let normalized = normalize(raw)
                return normalized.hasPrefix("http") ? normalized : nil
            }
            guard !urls.isEmpty else { continue }

            if urls.count == 1 {
                return [VideoExtractorService.ExtractedVideo(url: urls[0], type: "mp4",
                                                             quality: quality, headers: headers())]
            }
            // 长视频被切成多段：每段一个条目，避免只播第一段
            return urls.enumerated().map { index, url in
                VideoExtractorService.ExtractedVideo(url: url, type: "mp4",
                                                     quality: "\(quality) 分片\(index + 1)",
                                                     headers: headers())
            }
        }
        return []
    }

    /// 页面 __playinfo__ 兜底：只收 durl（音视频合流 MP4），跳过 dash 的 m4s 纯视频流
    static func parsePlayInfo(_ html: String) -> [VideoExtractorService.ExtractedVideo] {
        guard let jsonStr = extractPlayInfoJson(html),
              let data = jsonStr.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let root = (json as? [String: Any])?["data"] as? [String: Any] ?? (json as? [String: Any]) ?? [:]
        var videos: [VideoExtractorService.ExtractedVideo] = []
        if let durl = root["durl"] as? [[String: Any]] {
            for (i, item) in durl.enumerated() {
                guard let raw = item["url"] as? String else { continue }
                let url = normalize(raw)
                guard url.hasPrefix("http") else { continue }
                videos.append(VideoExtractorService.ExtractedVideo(
                    url: url,
                    type: "mp4",
                    quality: durl.count > 1 ? "分片\(i + 1)" : "MP4",
                    headers: headers()
                ))
            }
        }
        return videos
    }

    /// 大括号计数提取 window.__playinfo__= 后的 JSON（对齐 extractPlayInfoJson）
    static func extractPlayInfoJson(_ html: String) -> String? {
        guard let keyRange = html.range(of: "window.__playinfo__") else { return nil }
        return VideoExtractorService.extractJSONObject(after: keyRange.upperBound, in: html)
    }

    static func fetchJson(url: String) async -> Any? {
        guard let text = try? await HTTPClient.shared.text(
            url: url,
            headers: ["Accept": "application/json, text/plain, */*"],
            timeout: 15,
            referer: referer
        ) else { return nil }
        return SourceParser.jsonObject(from: text)
    }

    static func regexFirst(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    private static func normalize(_ raw: String) -> String {
        var value = raw.replacingOccurrences(of: "\\u002F", with: "/")
            .replacingOccurrences(of: "\\u002f", with: "/")
            .replacingOccurrences(of: "\\/", with: "/")
        if value.hasPrefix("//") { value = "https:" + value }
        return value
    }
}

extension URL {
    var queryItems: [URLQueryItem] {
        URLComponents(url: self, resolvingAgainstBaseURL: false)?.queryItems ?? []
    }
}

/// 腾讯视频提取（对齐 TencentExtractor.ts）
enum TencentExtractor {
    static let referer = "https://v.qq.com/"
    static let userAgent = VideoExtractorService.userAgent

    static func extract(html: String, url: String) async -> [VideoExtractorService.ExtractedVideo] {
        var videos: [VideoExtractorService.ExtractedVideo] = []
        var vid = ""
        var cid = ""

        // /x/cover/{cid}/{vid}.html —— 必须同时取两个捕获组
        if let groups = regexGroups(#"\/x\/cover\/([^/]+)\/([^/]+)\.html"#, in: url), groups.count >= 2 {
            cid = groups[0]
            vid = groups[1]
        }
        if let match = regexFirst(#"\/x\/page\/([^/]+)\.html"#, in: url) { vid = match }
        if let match = regexFirst(#"[?&]vid=([a-z0-9]+)"#, in: url) { vid = match }
        if vid.isEmpty, let match = regexFirst(#""vid"\s*:\s*"([^"]+)""#, in: html) { vid = match }
        if cid.isEmpty, let match = regexFirst(#""cid"\s*:\s*"([^"]+)""#, in: html) { cid = match }

        if !vid.isEmpty {
            videos.append(contentsOf: await fetchVideoUrls(vid: vid))
        }

        // __INITIAL_STATE__
        if let state = parseInitialState(html) {
            if let videoInfo = state["videoInfo"] as? [String: Any] {
                if let v = videoInfo["vid"] as? String, vid.isEmpty { vid = v }
                if let c = videoInfo["cid"] as? String, cid.isEmpty { cid = c }
                if let playUrl = videoInfo["playUrl"] as? String {
                    videos.append(VideoExtractorService.ExtractedVideo(
                        url: playUrl, type: "hls",
                        headers: ["Referer": referer, "User-Agent": userAgent]
                    ))
                }
            }
            if let playerData = state["playerData"] as? [String: Any],
               let u = playerData["url"] as? String {
                videos.append(VideoExtractorService.ExtractedVideo(
                    url: u, type: "hls",
                    headers: ["Referer": referer, "User-Agent": userAgent]
                ))
            }
        }

        // m3u8 正则兜底
        let m3u8Patterns = [
            #"https?:\/\/[^"'\s]+\.m3u8[^"'\s]*"#,
            #""url"\s*:\s*"(https?:[^"]+\.m3u8[^"]*)""#,
            #"'url'\s*:\s*'(https?:[^']+\.m3u8[^']*)'"#
        ]
        for pattern in m3u8Patterns {
            for match in regexMatches(pattern, in: html) {
                var videoUrl = match
                videoUrl = videoUrl.replacingOccurrences(of: #"\\/"#, with: "/")
                videoUrl = videoUrl.replacingOccurrences(of: #"\\u002F"#, with: "/")
                if videoUrl.hasPrefix("http") {
                    videos.append(VideoExtractorService.ExtractedVideo(
                        url: videoUrl, type: "hls",
                        headers: ["Referer": referer, "User-Agent": userAgent]
                    ))
                }
            }
        }

        if videos.isEmpty {
            return VideoExtractorService.shared.extractGeneric(html: html, baseUrl: url)
        }
        return VideoExtractorService.shared.deduplicateVideos(videos)
    }

    /// 腾讯 getinfo / getvinfo API；失败时用 getkey 兜底
    static func fetchVideoUrls(vid: String) async -> [VideoExtractorService.ExtractedVideo] {
        let apis = [
            "https://vv.video.qq.com/getinfo?vids=\(vid)&platform=101001&charge=0&otype=json&defn=shd",
            "https://vv.video.qq.com/getvinfo?vids=\(vid)&platform=101001&charge=0&otype=json",
            "https://vv.video.qq.com/getinfo?vids=\(vid)&otype=json&platform=11001&defnpayver=1&appver=3.2.19.333"
        ]
        for apiUrl in apis {
            guard let text = try? await HTTPClient.shared.text(
                url: apiUrl,
                headers: [:],
                timeout: 15,
                referer: referer
            ) else { continue }
            guard let jsonText = extractQZOutput(text),
                  let data = jsonText.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

            var videos: [VideoExtractorService.ExtractedVideo] = []
            if let fl = json["fl"] as? [String: Any], let fi = fl["fi"] as? [[String: Any]] {
                for item in fi {
                    if let u = item["url"] as? String {
                        videos.append(VideoExtractorService.ExtractedVideo(
                            url: u, type: "mp4",
                            quality: item["name"] as? String,
                            headers: ["Referer": referer, "User-Agent": userAgent]
                        ))
                    }
                }
            }
            if let vl = json["vl"] as? [String: Any], let vi = vl["vi"] as? [[String: Any]] {
                for item in vi {
                    if let u = item["url"] as? String {
                        videos.append(VideoExtractorService.ExtractedVideo(
                            url: u, type: "mp4",
                            headers: ["Referer": referer, "User-Agent": userAgent]
                        ))
                    }
                    if let cl = item["cl"] as? [String: Any], let ci = cl["ci"] as? [[String: Any]] {
                        for ciItem in ci {
                            if let u = ciItem["url"] as? String {
                                videos.append(VideoExtractorService.ExtractedVideo(
                                    url: u, type: "mp4",
                                    headers: ["Referer": referer, "User-Agent": userAgent]
                                ))
                            }
                        }
                    }
                }
            }
            if !videos.isEmpty { return videos }
        }

        // getkey 兜底
        let keyUrl = "https://vv.video.qq.com/getkey?otype=json&platform=11001&vid=\(vid)&filename=\(vid).mp4"
        if let text = try? await HTTPClient.shared.text(url: keyUrl, timeout: 15, referer: referer),
           let jsonText = extractQZOutput(text),
           let data = jsonText.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let key = json["key"] as? String, !key.isEmpty {
            return [VideoExtractorService.ExtractedVideo(
                url: "https://ugcbsy.qq.com/\(vid).mp4?key=\(key)",
                type: "mp4",
                headers: ["Referer": referer, "User-Agent": userAgent]
            )]
        }
        return []
    }

    static func extractQZOutput(_ text: String) -> String? {
        guard let range = text.range(of: "QZOutputJson") else { return nil }
        return VideoExtractorService.extractJSONObject(after: range.upperBound, in: text)
    }

    static func parseInitialState(_ html: String) -> [String: Any]? {
        guard let range = html.range(of: "window.__INITIAL_STATE__") else { return nil }
        guard let jsonText = VideoExtractorService.extractJSONObject(after: range.upperBound, in: html),
              let data = jsonText.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json
    }

    static func regexFirst(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    static func regexGroups(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1 else { return nil }
        var groups: [String] = []
        for i in 1..<match.numberOfRanges {
            if let r = Range(match.range(at: i), in: text) {
                groups.append(String(text[r]))
            } else {
                groups.append("")
            }
        }
        return groups
    }

    static func regexMatches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        let matches = regex.matches(in: text, range: range)
        return matches.compactMap { match in
            let index = match.numberOfRanges > 1 ? 1 : 0
            guard let r = Range(match.range(at: index), in: text) else { return nil }
            return String(text[r])
        }
    }
}

/// Abyss 提取（对齐 AbyssExtractor.ts）
enum AbyssExtractor {
    static let userAgent = VideoExtractorService.userAgent

    static func extract(html: String, url: String) async -> [VideoExtractorService.ExtractedVideo] {
        var videos: [VideoExtractorService.ExtractedVideo] = []
        let extractor = VideoExtractorService.shared

        let patterns = [
            (#"["']([^"']*\.m3u8[^"']*)["']"#, "hls"),
            (#"["']([^"']*\.mpd[^"']*)["']"#, "dash"),
            (#"["']([^"']*\.mp4[^"']*)["']"#, "mp4"),
            (#"data-src\s*=\s*["']([^"']+)["']"#, "direct"),
            (#"data-url\s*=\s*["']([^"']+)["']"#, "direct"),
            (#"data-video\s*=\s*["']([^"']+)["']"#, "direct"),
            (#"<source[^>]+src\s*=\s*["']([^"']+)["']"#, "direct"),
            (#"<video[^>]+src\s*=\s*["']([^"']+)["']"#, "direct")
        ]
        for (pattern, type) in patterns {
            for match in extractor.regexMatches(pattern, in: html) {
                let resolved = extractor.resolveUrl(SourceParser.normalizeEmbeddedURL(match), baseUrl: url)
                if resolved.hasPrefix("http"), extractor.isVideoUrl(resolved) {
                    videos.append(VideoExtractorService.ExtractedVideo(
                        url: resolved, type: type,
                        headers: ["Referer": url, "User-Agent": userAgent]
                    ))
                }
            }
        }

        // 播放器配置
        let playerPatterns = [
            #"player\.setup\s*\(\s*({[\s\S]*?})\s*\)"#,
            #"videojs\s*\(\s*[^,]+\s*,\s*({[\s\S]*?})\s*\)"#,
            #"new\s+Player\s*\(\s*[^,]*\s*,\s*({[\s\S]*?})\s*\)"#,
            #"sources\s*:\s*\[([\s\S]*?)\]"#
        ]
        for pattern in playerPatterns {
            for match in extractor.regexMatches(pattern, in: html) {
                let config = match.replacingOccurrences(of: "'", with: "\"")
                if config.contains("src") || config.contains("url") || config.contains("file") {
                    for key in ["src", "url", "file"] {
                        if let src = extractor.regexMatches(#"\#(key)\s*:\s*"([^"]+)""#, in: config).first {
                            let resolved = extractor.resolveUrl(SourceParser.normalizeEmbeddedURL(src), baseUrl: url)
                            videos.append(VideoExtractorService.ExtractedVideo(
                                url: resolved, type: "direct",
                                headers: ["Referer": url, "User-Agent": userAgent]
                            ))
                        }
                    }
                }
            }
        }

        // JSON 配置
        let jsonPatterns = [
            #"window\.__playinfo__\s*=\s*({[\s\S]*?});"#,
            #"window\.__INITIAL_STATE__\s*=\s*({[\s\S]*?});"#,
            #"window\.videoData\s*=\s*({[\s\S]*?});"#,
            #"var\s+videoConfig\s*=\s*({[\s\S]*?});"#
        ]
        for pattern in jsonPatterns {
            if let match = extractor.regexMatches(pattern, in: html).first,
               match.hasPrefix("{"), let data = match.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) {
                videos.append(contentsOf: extractor.extractVideosFromJson(
                    json, baseUrl: url,
                    headers: ["Referer": url, "User-Agent": userAgent],
                    depth: 0
                ))
            }
        }

        // 部分 Abyss 页面把真实地址放在 `api: "..."` 指向的 JSON 接口里
        if let apiPath = extractor.regexMatches(#"api\s*:\s*["']([^"']+)["']"#, in: html).first {
            let apiURL = extractor.resolveUrl(SourceParser.normalizeEmbeddedURL(apiPath), baseUrl: url)
            if apiURL.hasPrefix("http"),
               let text = try? await HTTPClient.shared.text(url: apiURL, headers: ["Referer": url], timeout: 15),
               let json = SourceParser.jsonObject(from: text) {
                videos.append(contentsOf: extractor.extractVideosFromJson(
                    json, baseUrl: apiURL,
                    headers: ["Referer": url, "User-Agent": userAgent],
                    depth: 0
                ))
            }
        }

        if videos.isEmpty {
            return extractor.extractGeneric(html: html, baseUrl: url)
        }
        return extractor.deduplicateVideos(videos)
    }
}
