import Foundation
import Darwin

/// 本机回环 HLS 并发预取代理（纯手机本地运行，与电脑无关）
///
/// 解决的核心问题：源站单片下载需 3~5 秒，播放器串行拉片跟不上播放速度，快进时需重新串行拉片。
/// 原理与桌面/网页版 hls.js 一致：后台 8 路并发预取未来分片并缓存到本地磁盘，播放器从本机 127.0.0.1 读取。
///
/// 连接模型：每个客户端连接交给一个独立的 GCD 后台线程同步处理——
/// 拉取分片 → 完整写入 socket → 再关闭连接。绝不在请求未完成前关闭连接，也不会让慢请求阻塞 accept 主循环。
final class LocalHLSProxy: @unchecked Sendable {
    static let shared = LocalHLSProxy()

    private var serverSocket: Int32 = -1
    private(set) var port: UInt16 = 0
    private let startLock = NSLock()
    private let acceptQueue = DispatchQueue(label: "zflo.hlsproxy.accept", qos: .userInitiated)
    /// 客户端连接处理并发队列（每个连接一个 block，阻塞等待上游下载只占该 GCD 线程，不占 Swift 协作线程池）
    private let connQueue = DispatchQueue(label: "zflo.hlsproxy.conn", qos: .userInitiated, attributes: .concurrent)

    private struct Session {
        let token: String
        let rootPlaylistURL: String
        let referer: String?
        let userAgent: String
        let headers: [String: String]
    }
    private let stateLock = NSLock()
    private var sessions: [String: Session] = [:]
    private var sessionOrder: [String] = []

    // 磁盘分片缓存（上限 500MB LRU）
    private let cacheDir: URL
    private let cacheLock = NSLock()
    private let maxCacheBytes: Int64 = 500 * 1024 * 1024

    // 纯异步后台预取状态（用 URLSession 异步回调驱动，不占任何阻塞线程）
    private var prefetchMeta: [String: (referer: String?, ua: String, headers: [String: String])] = [:]
    private var prefetchList: [String: [String]] = [:]
    private var prefetchCenter: [String: Int] = [:]
    private var prefetchPending: [String] = [] // 保存 segURL（全局队列，配合当前活跃 session）
    private var prefetchActiveToken: String = ""
    private var prefetchActiveCount = 0
    private var prefetchInflightURLs = Set<String>()
    private let maxPrefetchInflight = 8

    /// 前景请求专用连接池（m3u8 列表与未缓存分片）：连接上限 32，多个 VLC 并发请求互不排队
    private let foregroundSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpMaximumConnectionsPerHost = 32
        c.timeoutIntervalForRequest = 20
        c.timeoutIntervalForResource = 35
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    /// 预取专用 URLSession（独立连接池，绝不与前景拉取争抢）
    private let prefetchSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpMaximumConnectionsPerHost = 8
        c.timeoutIntervalForRequest = 20
        c.timeoutIntervalForResource = 30
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    private init() {
        // 缓存放到系统 Library/Caches 目录（媒体库不扫描这里；旧版误放 Documents/HLSCache 被扫进了「全部」）
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        cacheDir = caches.appendingPathComponent("ZFloHLSCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        // 清理旧版误建在 Documents 下的缓存目录，避免继续被扫描为视频
        let oldCache = FileSystem.documents.appendingPathComponent("HLSCache", isDirectory: true)
        if FileManager.default.fileExists(atPath: oldCache.path) {
            try? FileManager.default.removeItem(at: oldCache)
        }
        start()
    }

    // MARK: - 公开接口

    /// 在调用方后台线程执行（含网页直链解析，最多约 4~5 秒）
    func localURL(for rawURL: String, referer: String? = nil, userAgent: String? = nil, headers: [String: String] = [:]) -> URL? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return nil }

        startLock.lock()
        if serverSocket < 0 { start() }
        startLock.unlock()
        guard port > 0 else { return nil }

        var playlistURL = trimmed
        let kind = SourceParser.inferMediaUrlKind(trimmed)
        if !kind.isHls {
            // mp4 / mkv / ts 直链不经过 HLS 代理（VLC 原生 mp4 seek 很快）
            if kind.ext != "http" && kind.ext != ".html" {
                return nil
            }
            // 网页中转地址（/share/ 等）：尝试解析出真实 m3u8，解析不到就不走代理
            guard let resolved = resolveM3U8FromWebPage(trimmed, referer: referer, ua: userAgent, timeout: 5),
                  SourceParser.inferMediaUrlKind(resolved).isHls else {
                return nil
            }
            playlistURL = resolved
        }

        let token = String(format: "%08x%04x", arc4random(), Int(arc4random_uniform(65536)))
        let ua = (userAgent?.isEmpty == false ? userAgent! : HTTPClient.desktopUserAgent)
        // 防盗链 Referer 优先级：显式传入 referer > headers["Referer"] > 若解析自中转页则回退到中转页 URL
        let headerReferer = headers.first { $0.key.caseInsensitiveCompare("Referer") == .orderedSame }?.value
        let effectiveReferer = (referer?.isEmpty == false ? referer : headerReferer) ?? (playlistURL != trimmed ? trimmed : nil)
        let sess = Session(token: token, rootPlaylistURL: playlistURL, referer: effectiveReferer, userAgent: ua, headers: headers)
        stateLock.lock()
        sessions[token] = sess
        sessionOrder.append(token)
        while sessionOrder.count > 8 {
            let old = sessionOrder.removeFirst()
            sessions.removeValue(forKey: old)
        }
        stateLock.unlock()

        // 本地代理链接直接挂主 m3u8 地址：/p/<token>.m3u8 形式（无 query 编码歧义，VLC 解析最干净）
        return URL(string: "http://127.0.0.1:\(port)/p/\(token).m3u8")
    }

    // MARK: - 网页解 m3u8

    private func resolveM3U8FromWebPage(_ pageURL: String, referer: String?, ua: String?, timeout: TimeInterval) -> String? {
        guard let req = makeRequest(url: pageURL, referer: referer, ua: ua, headers: [:], timeout: timeout) else { return nil }
        guard let (data, resp) = fetchDataSync(req), (resp as? HTTPURLResponse)?.statusCode ?? 0 == 200 else { return nil }
        let html = SourceParser.normalizeEmbeddedURL(SourceParser.decodeText(data))
        // 1) 绝对 m3u8
        if let r = html.range(of: #"https?://[^\s"'`<>\\]+?\.m3u8(?:\?[^\s"'`<>\\]*)?"#, options: [.regularExpression, .caseInsensitive]) {
            return String(html[r])
        }
        // 2) const url = "/2026.../index.m3u8?sign=..."
        let relPatterns = [
            #"["']url["']\s*[:=]\s*["'](/[^"']+\.m3u8[^"']*)["']"#,
            #"(?i)\b(?:const|var|let)\s+url\s*=\s*["'](/[^"']+\.m3u8[^"']*)["']"#,
            #"["'](/[^"']+\.m3u8[^"']*)["']"#
        ]
        for pat in relPatterns {
            guard let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) else { continue }
            let full = NSRange(html.startIndex..., in: html)
            if let m = regex.firstMatch(in: html, range: full), m.numberOfRanges >= 2,
               let cr = Range(m.range(at: 1), in: html) {
                let rel = String(html[cr])
                if let u = URL(string: rel, relativeTo: URL(string: pageURL))?.absoluteString { return u }
            }
        }
        return nil
    }

    // MARK: - Socket 服务

    private func start() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0, listen(fd, 128) == 0 else { close(fd); return }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: bound.sin_port)
        serverSocket = fd
        acceptQueue.async { [weak self] in self?.acceptLoop(fd: fd) }
    }

    private func acceptLoop(fd: Int32) {
        while true {
            var addr = sockaddr()
            var len = socklen_t(MemoryLayout<sockaddr>.size)
            let client = accept(fd, &addr, &len)
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            // 每个连接独立并发 block 处理，处理完在 handleClient 内部关闭 socket
            connQueue.async { self.handleClient(client) }
        }
    }

    /// 一个连接处理到底：支持 HTTP/1.1 Keep-Alive（VLC 复用连接拉多个分片时更快），或者处理完即关闭
    private func handleClient(_ client: Int32) {
        defer { close(client) }
        var noSigPipe: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 45, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var leftover = [UInt8]()
        // 单连接循环支持 Keep-Alive（最多 16 个请求后关闭）
        for _ in 0..<16 {
            // 读到 \r\n\r\n
            while true {
                if let endIdx = findHeaderEndIndex(leftover) {
                    let headBytes = Array(leftover[0..<endIdx])
                    leftover.removeSubrange(0..<endIdx)
                    guard let headStr = String(bytes: headBytes, encoding: .utf8),
                          let firstLine = headStr.components(separatedBy: "\r\n").first else {
                        writeResponse(client, status: "400 Bad Request", body: Data(), contentType: "text/plain", keepAlive: false)
                        return
                    }
                    let parts = firstLine.split(separator: " ")
                    guard parts.count >= 2 else { return }
                    let method = String(parts[0]).uppercased()
                    let target = String(parts[1])
                    let isKeepAlive = headStr.lowercased().contains("connection: keep-alive")

                    // 解析路径：/p/<token>.m3u8 或 /s/<token>/<base64urlEncodedURL>
                    let pathOnly = target.split(separator: "?").first.map(String.init) ?? target
                    if pathOnly.hasPrefix("/p/"), pathOnly.hasSuffix(".m3u8") {
                        let token = String(pathOnly.dropFirst(3).dropLast(5))
                        handleMasterPlaylist(client: client, method: method, token: token)
                    } else if pathOnly.hasPrefix("/u/") {
                        // /u/<base64url>?sid=xxx&kind=seg|list
                        let query = target.split(separator: "?").dropFirst().first.map(String.init) ?? ""
                        let queryItems = query.split(separator: "&").reduce(into: [String: String]()) { dict, pair in
                            let kv = pair.split(separator: "=", maxSplits: 1)
                            if kv.count == 2 { dict[String(kv[0])] = String(kv[1]) }
                        }
                        let token = queryItems["sid"] ?? ""
                        let kind = queryItems["k"] ?? "seg"
                        let encoded = String(pathOnly.dropFirst(3))
                        if let url = decodeBase64URL(encoded) {
                            if kind == "list" {
                                handleChildPlaylist(client: client, method: method, token: token, playlistURL: url)
                            } else {
                                handleSegment(client: client, method: method, token: token, segURL: url)
                            }
                        } else {
                            writeResponse(client, status: "400 Bad Request", body: Data(), contentType: "text/plain", keepAlive: false)
                        }
                    } else {
                        writeResponse(client, status: "404 Not Found", body: Data(), contentType: "text/plain", keepAlive: false)
                        return
                    }

                    if !isKeepAlive { return }
                    break
                }
                var tmp = [UInt8](repeating: 0, count: 4096)
                let n = read(client, &tmp, 4096)
                if n <= 0 { return }
                leftover.append(contentsOf: tmp[0..<n])
                if leftover.count > 32768 { return }
            }
        }
    }

    private func findHeaderEndIndex(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for i in 0...(bytes.count - 4) {
            if bytes[i] == 13, bytes[i + 1] == 10, bytes[i + 2] == 13, bytes[i + 3] == 10 {
                return i + 4
            }
        }
        return nil
    }

    private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        let count = data.count
        if count == 0 { return true }
        var written = 0
        return data.withUnsafeBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return true }
            while written < count {
                let n = send(fd, base.advanced(by: written), count - written, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                written += n
            }
            return true
        }
    }

    private func writeResponse(_ fd: Int32, status: String, body: Data, contentType: String, keepAlive: Bool, extra: [String] = []) {
        let connHeader = keepAlive ? "keep-alive" : "close"
        var head = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: \(connHeader)\r\nAccess-Control-Allow-Origin: *\r\nAccept-Ranges: bytes\r\n"
        for e in extra { head += "\(e)\r\n" }
        head += "\r\n"
        guard writeAll(fd, Data(head.utf8)) else { return }
        if !body.isEmpty { _ = writeAll(fd, body) }
    }

    // MARK: - m3u8 拉取与重写

    private func handleMasterPlaylist(client: Int32, method: String, token: String) {
        stateLock.lock()
        let sess = sessions[token]
        stateLock.unlock()
        guard let sess else {
            writeResponse(client, status: "404 Not Found", body: Data("session expired".utf8), contentType: "text/plain", keepAlive: false)
            return
        }
        servePlaylistURL(client: client, method: method, token: token, url: sess.rootPlaylistURL)
    }

    private func handleChildPlaylist(client: Int32, method: String, token: String, playlistURL: String) {
        servePlaylistURL(client: client, method: method, token: token, url: playlistURL)
    }

    private func servePlaylistURL(client: Int32, method: String, token: String, url: String) {
        stateLock.lock()
        let sess = sessions[token]
        stateLock.unlock()
        let referer = sess?.referer
        let ua = sess?.userAgent ?? HTTPClient.desktopUserAgent
        let extra = sess?.headers ?? [:]

        guard let req = makeRequest(url: url, referer: referer, ua: ua, headers: extra, timeout: 15) else {
            writeResponse(client, status: "502 Bad Gateway", body: Data(), contentType: "text/plain", keepAlive: false)
            return
        }
        guard let (data, resp) = fetchDataSync(req, session: foregroundSession) else {
            writeResponse(client, status: "502 Bad Gateway", body: Data("timeout".utf8), contentType: "text/plain", keepAlive: false)
            return
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            writeResponse(client, status: "502 Bad Gateway", body: Data("upstream \(code)".utf8), contentType: "text/plain", keepAlive: false)
            return
        }
        let text = SourceParser.decodeText(data)
        guard text.contains("#EXTM3U") else {
            writeResponse(client, status: "502 Bad Gateway", body: Data("not m3u8".utf8), contentType: "text/plain", keepAlive: false)
            return
        }
        let finalURL = (resp as? HTTPURLResponse)?.url?.absoluteString ?? url
        var out: [String] = []
        var directSegments: [String] = []
        var subPlaylists: [String] = []

        let isMasterPlaylist = text.contains("#EXT-X-STREAM-INF")
        for rawLine in text.components(separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                // EXT-X-KEY（密钥）和 EXT-X-MAP（初始化段）走 raw 数据通道；EXT-X-MEDIA 是音轨/字幕子列表（m3u8），必须走 list 通道
                if line.contains("URI=\""), let r = line.range(of: "URI=\""),
                   let endQ = line[r.upperBound...].firstIndex(of: "\"") {
                    let uri = String(line[r.upperBound..<endQ])
                    if let abs = absoluteURL(uri, base: finalURL) {
                        let isSubListTag = line.hasPrefix("#EXT-X-MEDIA:")
                        let proxyPath = makeProxyPath(for: abs, token: token, isPlaylist: isSubListTag)
                        out.append(String(line[..<r.lowerBound]) + "URI=\"\(proxyPath)\"" + String(line[line.index(after: endQ)...]))
                        continue
                    }
                }
                out.append(line)
            } else if let abs = absoluteURL(line, base: finalURL) {
                // 子列表判断：当前是 master 列表里的行一律是子列表；否则看是否含 m3u8
                let isPlaylistLine = isMasterPlaylist || line.lowercased().contains("m3u8")
                out.append(makeProxyPath(for: abs, token: token, isPlaylist: isPlaylistLine))
                if isPlaylistLine {
                    subPlaylists.append(abs)
                } else {
                    directSegments.append(abs)
                }
            }
        }

        // 后台异步预热：如果是直接含分片的列表，立即并发预取
        if !directSegments.isEmpty {
            schedulePrefetch(sessionToken: token, segmentURLs: directSegments, center: 0)
        } else if let firstSub = subPlaylists.first {
            // master 列表：后台先拉第一个子列表并提前把它的分片加入预取（不等 VLC 来拉才拉）
            let sToken = token
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self, let req = self.makeRequest(url: firstSub, referer: referer, ua: ua, headers: extra, timeout: 12),
                      let (d, _) = self.fetchDataSync(req, session: self.prefetchSession) else { return }
                let subText = SourceParser.decodeText(d)
                let subFinal = firstSub
                let segs = subText.components(separatedBy: CharacterSet.newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && !$0.hasPrefix("#") }
                    .compactMap { self.absoluteURL($0, base: subFinal) }
                if !segs.isEmpty {
                    self.schedulePrefetch(sessionToken: sToken, segmentURLs: segs, center: 0)
                }
            }
        }

        let body = Data(out.joined(separator: "\n").utf8)
        writeResponse(client, status: "200 OK", body: body, contentType: "application/vnd.apple.mpegurl", keepAlive: method != "HEAD")
    }

    private func makeProxyPath(for absURL: String, token: String, isPlaylist: Bool) -> String {
        let b64 = Data(absURL.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "http://127.0.0.1:\(port)/u/\(b64)?sid=\(token)&k=\(isPlaylist ? "list" : "seg")"
    }

    private func decodeBase64URL(_ s: String) -> String? {
        var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64.append("=") }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func absoluteURL(_ str: String, base: String) -> String? {
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") { return trimmed }
        if trimmed.hasPrefix("//") { return "https:" + trimmed }
        return URL(string: trimmed, relativeTo: URL(string: base))?.absoluteString
    }

    // MARK: - 分片请求处理（同步阻塞当前 GCD 连接线程，写完再返回关闭，绝不提前关 socket）

    private func handleSegment(client: Int32, method: String, token: String, segURL: String) {
        // 更新预取中心到当前请求的分片（快进/定位跟手）
        notifyPlaybackPosition(token: token, segURL: segURL)

        stateLock.lock()
        let sess = sessions[token]
        stateLock.unlock()
        let referer = sess?.referer
        let ua = sess?.userAgent ?? HTTPClient.desktopUserAgent
        let extra = sess?.headers ?? [:]

        let fileURL = cacheFileURL(for: segURL)
        // 1) 缓存命中：直接同步回文件内容（毫秒级），同时推进预取队列不断档
        if FileManager.default.fileExists(atPath: fileURL.path),
           let data = try? Data(contentsOf: fileURL), !data.isEmpty {
            touchCache(fileURL.lastPathComponent)
            schedulePrefetchNextWindow(token: token, aroundSeg: segURL)
            writeResponse(client, status: "200 OK", body: method == "HEAD" ? Data() : data, contentType: contentTypeForRaw(url: segURL), keepAlive: true)
            return
        }

        // 2) 未命中：同步下载该片（在该连接的 GCD 后台线程上等待，下载完写入并落缓存）
        // 注意：不使用前台/预取共享异步锁，保证每个 VLC 连接互不阻塞，各自独立拉片
        guard let req = makeRequest(url: segURL, referer: referer, ua: ua, headers: extra, timeout: 18),
              let (data, resp) = fetchDataSync(req, session: foregroundSession) else {
            writeResponse(client, status: "502 Bad Gateway", body: Data(), contentType: "text/plain", keepAlive: false)
            return
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code), !data.isEmpty else {
            writeResponse(client, status: "502 Bad Gateway", body: Data(), contentType: "text/plain", keepAlive: false)
            return
        }
        // 写磁盘缓存
        let destURL = fileURL
        try? data.write(to: destURL, options: .atomic)
        touchCache(destURL.lastPathComponent)
        schedulePrefetchNextWindow(token: token, aroundSeg: segURL)
        writeResponse(client, status: "200 OK", body: method == "HEAD" ? Data() : data, contentType: contentTypeForRaw(url: segURL), keepAlive: true)
    }

    private func contentTypeForRaw(url: String) -> String {
        let p = url.split(separator: "?").first.map(String.init)?.lowercased() ?? ""
        if p.hasSuffix(".m4s") || p.hasSuffix(".mp4") || p.hasSuffix(".cmfv") { return "video/mp4" }
        if p.hasSuffix(".key") || !p.hasSuffix(".ts") { return "application/octet-stream" }
        return "video/mp2t"
    }

    private func schedulePrefetchNextWindow(token: String, aroundSeg: String) {
        cacheLock.lock()
        guard let list = prefetchList[token], let idx = list.firstIndex(of: aroundSeg) else {
            cacheLock.unlock()
            return
        }
        // 补充未来窗口未在队列里的分片（保持队列始终有约 20 片储备）
        let endF = min(list.count, idx + 16)
        var added: [String] = []
        if idx < endF {
            for u in list[idx..<endF] where !prefetchPending.contains(u) {
                added.append(u)
            }
        }
        if !added.isEmpty {
            if token != prefetchActiveToken {
                prefetchActiveToken = token
                prefetchPending.removeAll { list.contains($0) }
                prefetchPending = added + prefetchPending
            } else {
                prefetchPending.append(contentsOf: added)
            }
        }
        cacheLock.unlock()
        drainPrefetchQueue()
    }

    // MARK: - 后台异步预取（纯 URLSession 回调驱动，零 Semaphore、零阻塞 GCD 线程）

    private func schedulePrefetch(sessionToken: String, segmentURLs: [String], center: Int) {
        guard !segmentURLs.isEmpty else { return }
        let c = max(0, min(center, segmentURLs.count - 1))
        stateLock.lock()
        let sess = sessions[sessionToken]
        stateLock.unlock()

        cacheLock.lock()
        prefetchMeta[sessionToken] = (referer: sess?.referer, ua: sess?.userAgent ?? HTTPClient.desktopUserAgent, headers: sess?.headers ?? [:])
        // 非首次拉取列表时保留当前播放中心（VLC 周期性刷新 m3u8 时绝不把预取中心重置回第 0 片！）
        let effectiveCenter: Int
        if let existing = prefetchList[sessionToken], !existing.isEmpty, let prevCenter = prefetchCenter[sessionToken] {
            effectiveCenter = max(0, min(prevCenter, segmentURLs.count - 1))
        } else {
            effectiveCenter = c
        }
        prefetchList[sessionToken] = segmentURLs
        prefetchCenter[sessionToken] = effectiveCenter
        // 如果这是当前主播放会话，更新预取队列
        if prefetchActiveToken.isEmpty || prefetchActiveToken == sessionToken || prefetchActiveCount < 3 {
            prefetchActiveToken = sessionToken
            var win: [String] = []
            let endF = min(segmentURLs.count, effectiveCenter + 18)
            if effectiveCenter < endF { win.append(contentsOf: segmentURLs[effectiveCenter..<endF]) }
            let startB = max(0, effectiveCenter - 4)
            if startB < effectiveCenter { win.append(contentsOf: segmentURLs[startB..<effectiveCenter].reversed()) }
            var merged = win
            for old in prefetchPending where !win.contains(old) {
                merged.append(old)
            }
            prefetchPending = Array(merged.prefix(80))
        }
        cacheLock.unlock()
        drainPrefetchQueue()
    }

    private func notifyPlaybackPosition(token: String, segURL: String) {
        cacheLock.lock()
        guard let list = prefetchList[token], let idx = list.firstIndex(of: segURL) else {
            cacheLock.unlock()
            return
        }
        prefetchCenter[token] = idx
        // 若是当前活跃会话且位置变了，重排待拉队列到新位置附近
        if token == prefetchActiveToken {
            var win: [String] = []
            let endF = min(list.count, idx + 16)
            if idx < endF { win.append(contentsOf: list[idx..<endF]) }
            let startB = max(0, idx - 3)
            if startB < idx { win.append(contentsOf: list[startB..<idx].reversed()) }
            prefetchPending.removeAll { list.contains($0) } // 移除旧列表里的项，换成新窗口置顶
            prefetchPending = win + prefetchPending
        }
        cacheLock.unlock()
        drainPrefetchQueue()
    }

    private func drainPrefetchQueue() {
        while true {
            cacheLock.lock()
            guard prefetchActiveCount < maxPrefetchInflight, !prefetchPending.isEmpty else {
                cacheLock.unlock()
                return
            }
            var nextURL: String?
            var nextToken: String = ""
            // 循环弹出直到找到一个未缓存且未在下载的
            while !prefetchPending.isEmpty {
                let u = prefetchPending.removeFirst()
                if prefetchInflightURLs.contains(u) { continue }
                if FileManager.default.fileExists(atPath: cacheFileURL(for: u).path) { continue }
                nextURL = u
                // 找到这个 URL 属于哪个会话的 meta（主用 prefetchActiveToken，找不到就遍历最近会话）
                nextToken = prefetchActiveToken
                if prefetchMeta[nextToken] == nil {
                    nextToken = prefetchMeta.keys.first ?? ""
                }
                break
            }
            guard let url = nextURL else {
                cacheLock.unlock()
                return
            }
            prefetchActiveCount += 1
            prefetchInflightURLs.insert(url)
            let meta = prefetchMeta[nextToken]
            cacheLock.unlock()

            guard let req = makeRequest(url: url, referer: meta?.referer, ua: meta?.ua, headers: meta?.headers ?? [:], timeout: 18) else {
                prefetchTaskDone(url: url)
                continue
            }
            let task = prefetchSession.dataTask(with: req) { [weak self] data, resp, _ in
                guard let self else { return }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(code), let d = data, !d.isEmpty {
                    let dest = self.cacheFileURL(for: url)
                    try? d.write(to: dest, options: .atomic)
                    self.touchCache(dest.lastPathComponent)
                    self.evictCacheIfNeeded()
                }
                self.prefetchTaskDone(url: url)
            }
            task.resume()
        }
    }

    private func prefetchTaskDone(url: String) {
        cacheLock.lock()
        prefetchActiveCount -= 1
        prefetchInflightURLs.remove(url)
        cacheLock.unlock()
        drainPrefetchQueue()
    }

    // MARK: - 缓存与工具

    private func cacheFileURL(for segURL: String) -> URL {
        cacheDir.appendingPathComponent("\(fnv1a(segURL)).ts")
    }

    private func fnv1a(_ s: String) -> String {
        var h: UInt64 = 14695981039346656037
        for b in s.utf8 { h ^= UInt64(b); h &*= 1099511628211 }
        return String(h, radix: 16)
    }

    private func touchCache(_ name: String) {
        cacheLock.lock()
        let path = cacheDir.appendingPathComponent(name)
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
        cacheLock.unlock()
    }

    private func evictCacheIfNeeded() {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let files = try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey], options: []) else { return }
        var items: [(URL, Int64, TimeInterval)] = []
        var total: Int64 = 0
        for f in files where f.pathExtension == "ts" {
            let v = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = Int64(v?.fileSize ?? 0)
            total += sz
            items.append((f, sz, v?.contentModificationDate?.timeIntervalSince1970 ?? 0))
        }
        guard total > maxCacheBytes else { return }
        items.sort { $0.2 < $1.2 }
        for (f, sz, _) in items {
            try? FileManager.default.removeItem(at: f)
            total -= sz
            if total <= maxCacheBytes / 2 { break }
        }
    }

    private func makeRequest(url: String, referer: String?, ua: String?, headers: [String: String], timeout: TimeInterval) -> URLRequest? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = timeout
        req.setValue((ua?.isEmpty == false ? ua! : HTTPClient.desktopUserAgent), forHTTPHeaderField: "User-Agent")
        if let referer, !referer.isEmpty {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        } else if let scheme = u.scheme, let host = u.host {
            req.setValue("\(scheme)://\(host)/", forHTTPHeaderField: "Referer")
        }
        for (k, v) in headers {
            let kl = k.lowercased()
            if kl == "user-agent" || kl == "referer" { continue }
            req.setValue(v, forHTTPHeaderField: k)
        }
        return req
    }

    private func fetchDataSync(_ request: URLRequest, session: URLSession? = nil) -> (Data, URLResponse)? {
        let sem = DispatchSemaphore(value: 0)
        var resultData: Data?
        var resultResp: URLResponse?
        let s = session ?? foregroundSession
        let task = s.dataTask(with: request) { data, resp, _ in
            resultData = data
            resultResp = resp
            sem.signal()
        }
        task.resume()
        let timeout = request.timeoutInterval + 3
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            task.cancel()
            return nil
        }
        guard let d = resultData, let r = resultResp else { return nil }
        return (d, r)
    }
}
