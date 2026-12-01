import Foundation

/// 平台提取器：B站 / 腾讯 / Abyss（对齐桌面 extractors/）
enum BilibiliExtractor {
    static let referer = "https://www.bilibili.com"
    static let userAgent = VideoExtractorService.userAgent

    /// 从 URL 提取 BV/av 号
    static func extractIds(from url: String) -> (bvid: String?, aid: String?, page: Int?) {
        guard let u = URL(string: url) else { return (nil, nil, nil) }
        let path = u.path
        if let bv = regexFirst(#"/BV([\w]+)(?:/|$|\?)"#, in: path) {
            let page = u.queryItems.first(where: { $0.name == "p" }).flatMap { Int($0.value ?? "") }
            return (bv, nil, page)
        }
        if let av = regexFirst(#"/av(\d+)(?:/|$|\?)"#, in: path) {
            let page = u.queryItems.first(where: { $0.name == "p" }).flatMap { Int($0.value ?? "") }
            return (nil, av, page)
        }
        return (nil, nil, nil)
    }

    /// 主提取：fnval=1 拿 MP4 合流直链（音视频同文件），失败回落页面 __playinfo__
    static func extract(url: String, html: String) async -> [VideoExtractorService.ExtractedVideo] {
        let ids = extractIds(from: url)
        var result: [VideoExtractorService.ExtractedVideo] = []

        // API 路径（桌面优先）：fnval=1 请求 MP4 合流
        if let bvid = ids.bvid {
            let apiUrl = "https://api.bilibili.com/x/player/playurl?bvid=\(bvid)&fnval=1&qn=80&platform=html5&high_quality=1"
            if let json = await fetchJson(url: apiUrl) {
                let videos = parsePlayurl(json, baseName: "播放")
                if !videos.isEmpty { result.append(contentsOf: videos) }
            }
        }
        if let aid = ids.aid {
            let apiUrl = "https://api.bilibili.com/x/player/playurl?avid=\(aid)&fnval=1&qn=80&platform=html5&high_quality=1"
            if let json = await fetchJson(url: apiUrl) {
                let videos = parsePlayurl(json, baseName: "播放")
                if !videos.isEmpty { result.append(contentsOf: videos) }
            }
        }

        // 页面 __playinfo__（大括号计数提取）
        if result.isEmpty, !html.isEmpty {
            if let playinfo = extractPlayInfoJson(html) {
                if let data = playinfo.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) {
                    let videos = parsePlayurl(json, baseName: "播放")
                    result.append(contentsOf: videos)
                }
            }
        }

        return result
    }

    /// 大括号计数提取 window.__playinfo__= 后的 JSON（对齐 extractPlayInfoJson）
    static func extractPlayInfoJson(_ html: String) -> String? {
        let key = "window.__playinfo__="
        guard let startIdx = html.range(of: key) else { return nil }
        var idx = html.index(startIdx.upperBound, offsetBy: 0)
        let chars = Array(html[idx...])
        // 跳过空白
        var i = 0
        while i < chars.count && (chars[i] == " " || chars[i] == "\t" || chars[i] == "\n" || chars[i] == "\r") { i += 1 }
        guard i < chars.count, chars[i] == "{" else { return nil }
        var braceCount = 0
        var inString = false
        var escape = false
        var jsonChars: [Character] = []
        for j in i..<chars.count {
            let ch = chars[j]
            if escape { escape = false; jsonChars.append(ch); continue }
            if ch == "\\" && inString { escape = true; jsonChars.append(ch); continue }
            if ch == "\"" { inString.toggle(); jsonChars.append(ch); continue }
            if inString { jsonChars.append(ch); continue }
            if ch == "{" { braceCount += 1 }
            else if ch == "}" {
                braceCount -= 1
                jsonChars.append(ch)
                if braceCount == 0 { return String(jsonChars) }
                continue
            }
            jsonChars.append(ch)
        }
        return nil
    }

    static func parsePlayurl(_ json: Any, baseName: String) -> [VideoExtractorService.ExtractedVideo] {
        var videos: [VideoExtractorService.ExtractedVideo] = []
        guard let dict = json as? [String: Any],
              let result = dict["result"] as? [String: Any] else { return [] }

        // fnval=1 MP4 合流：durl
        if let durl = result["durl"] as? [[String: Any]] {
            for (i, item) in durl.enumerated() {
                if let u = item["url"] as? String {
                    var v = VideoExtractorService.ExtractedVideo(url: u, type: "mp4", headers: ["Referer": referer, "User-Agent": userAgent])
                    if durl.count > 1 { v.quality = "分片\(i + 1)" }
                    videos.append(v)
                }
            }
        }
        // dash 音视频分离：不播（无声音），但保留 video 流供下载
        if let dash = result["dash"] as? [String: Any] {
            if let videoArr = dash["video"] as? [[String: Any]] {
                for item in videoArr {
                    if let baseUrl = item["baseUrl"] as? String {
                        var v = VideoExtractorService.ExtractedVideo(url: baseUrl, type: "mp4", headers: ["Referer": referer, "User-Agent": userAgent])
                        if let q = item["quality"] as? Int { v.quality = "\(q)p" }
                        videos.append(v)
                    }
                }
            }
        }
        return videos
    }

    static func fetchJson(url: String) async -> Any? {
        guard let u = URL(string: url) else { return nil }
        var request = URLRequest(url: u)
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            return try? JSONSerialization.jsonObject(with: data)
        } catch {
            return nil
        }
    }

    static func regexFirst(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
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

    static func extract(html: String, url: String) -> [VideoExtractorService.ExtractedVideo] {
        var videos: [VideoExtractorService.ExtractedVideo] = []
        var vid = ""
        var cid = ""

        // URL 提取 vid/cid
        if let match = regexFirst(#"\/x\/cover\/([^/]+)\/([^/]+)\.html"#, in: url) {
            let parts = match.split(separator: "/")
            if parts.count >= 2 {
                cid = String(parts[0])
                vid = String(parts[1])
            }
        }
        if let match = regexFirst(#"\/x\/page\/([^/]+)\.html"#, in: url) {
            vid = match
        }
        if let match = regexFirst(#"[?&]vid=([a-z0-9]+)"#, in: url) {
            vid = match
        }
        if vid.isEmpty, let match = regexFirst(#""vid"\s*:\s*"([^"]+)""#, in: html) {
            vid = match
        }
        if cid.isEmpty, let match = regexFirst(#""cid"\s*:\s*"([^"]+)""#, in: html) {
            cid = match
        }

        // API 路径
        let apis = [
            "https://vv.video.qq.com/getinfo?vids=\(vid)&platform=101001&charge=0&otype=json&defn=shd",
            "https://vv.video.qq.com/getvinfo?vids=\(vid)&platform=101001&charge=0&otype=json",
            "https://vv.video.qq.com/getinfo?vids=\(vid)&otype=json&platform=11001&defnpayver=1&appver=3.2.19.333"
        ]
        for apiUrl in apis where !vid.isEmpty {
            if let response = fetchText(url: apiUrl) {
                if let match = regexFirst(#"QZOutputJson\s*=\s*({.+})"#, in: response),
                   let data = match.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let fl = json["fl"] as? [String: Any], let fi = fl["fi"] as? [[String: Any]] {
                        for item in fi {
                            if let u = item["url"] as? String {
                                videos.append(VideoExtractorService.ExtractedVideo(url: u, type: "mp4",
                                                                                   headers: ["Referer": referer, "User-Agent": userAgent]))
                            }
                        }
                    }
                    if let vl = json["vl"] as? [String: Any], let vi = vl["vi"] as? [[String: Any]] {
                        for item in vi {
                            if let u = item["url"] as? String {
                                videos.append(VideoExtractorService.ExtractedVideo(url: u, type: "mp4",
                                                                                   headers: ["Referer": referer, "User-Agent": userAgent]))
                            }
                            if let cl = item["cl"] as? [String: Any], let ci = cl["ci"] as? [[String: Any]] {
                                for ciItem in ci {
                                    if let u = ciItem["url"] as? String {
                                        videos.append(VideoExtractorService.ExtractedVideo(url: u, type: "mp4",
                                                                                           headers: ["Referer": referer, "User-Agent": userAgent]))
                                    }
                                }
                            }
                        }
                    }
                    if !videos.isEmpty { break }
                }
            }
        }

        // __INITIAL_STATE__
        if let match = regexFirst(#"window\.__INITIAL_STATE__\s*=\s*({[^;]+});"#, in: html),
           let data = match.data(using: .utf8),
           let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let videoInfo = state["videoInfo"] as? [String: Any] {
                if let v = videoInfo["vid"] as? String { vid = v }
                if let c = videoInfo["cid"] as? String { cid = c }
                if let playUrl = videoInfo["playUrl"] as? String {
                    videos.append(VideoExtractorService.ExtractedVideo(url: playUrl, type: "hls",
                                                                       headers: ["Referer": referer, "User-Agent": userAgent]))
                }
            }
            if let playerData = state["playerData"] as? [String: Any], let u = playerData["url"] as? String {
                videos.append(VideoExtractorService.ExtractedVideo(url: u, type: "hls",
                                                                   headers: ["Referer": referer, "User-Agent": userAgent]))
            }
        }

        // m3u8 正则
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
                    videos.append(VideoExtractorService.ExtractedVideo(url: videoUrl, type: "hls",
                                                                       headers: ["Referer": referer, "User-Agent": userAgent]))
                }
            }
        }

        if videos.isEmpty {
            return VideoExtractorService.shared.extractGeneric(html: html, baseUrl: url)
        }
        return VideoExtractorService.shared.deduplicateVideos(videos)
    }

    static func fetchText(url: String) -> String? {
        guard let u = URL(string: url) else { return nil }
        var request = URLRequest(url: u)
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        let semaphore = DispatchSemaphore(value: 0)
        var result: String?
        let task = URLSession.shared.dataTask(with: request) { data, _, _ in
            if let data { result = String(data: data, encoding: .utf8) }
            semaphore.signal()
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + 20)
        return result
    }

    static func regexFirst(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    static func regexMatches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        let matches = regex.matches(in: text, range: range)
        return matches.compactMap { match in
            guard match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
    }
}

/// Abyss 提取（对齐 AbyssExtractor.ts）
enum AbyssExtractor {
    static let userAgent = VideoExtractorService.userAgent

    static func extract(html: String, url: String) -> [VideoExtractorService.ExtractedVideo] {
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
                let resolved = extractor.resolveUrl(match, baseUrl: url)
                if resolved.hasPrefix("http"), extractor.isVideoUrl(resolved) {
                    videos.append(VideoExtractorService.ExtractedVideo(url: resolved, type: type,
                                                                       headers: ["Referer": url, "User-Agent": userAgent]))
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
                var config = match.replacingOccurrences(of: "'", with: "\"")
                if config.contains("src") || config.contains("url") {
                    if let src = extractor.regexMatches(#"src\s*:\s*"([^"]+)""#, in: config).first {
                        let resolved = extractor.resolveUrl(src, baseUrl: url)
                        videos.append(VideoExtractorService.ExtractedVideo(url: resolved, type: "direct",
                                                                           headers: ["Referer": url, "User-Agent": userAgent]))
                    }
                    if let u = extractor.regexMatches(#"url\s*:\s*"([^"]+)""#, in: config).first {
                        let resolved = extractor.resolveUrl(u, baseUrl: url)
                        videos.append(VideoExtractorService.ExtractedVideo(url: resolved, type: "direct",
                                                                           headers: ["Referer": url, "User-Agent": userAgent]))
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
                videos.append(contentsOf: extractor.extractVideosFromJson(json, baseUrl: url, headers: ["Referer": url, "User-Agent": userAgent], depth: 0))
            }
        }

        if videos.isEmpty {
            return extractor.extractGeneric(html: html, baseUrl: url)
        }
        return extractor.deduplicateVideos(videos)
    }
}
