import Foundation
import Darwin

/// 本地 HLS 并发预取代理（解决源站单分片串行下载 4~5 秒导致的起播/快进极慢）
/// 原理：源站 CDN 单连接拉一片 1.5MB 要 3~5 秒，串行根本喂不饱播放器；而 16 片并发拉只需 3 秒。
/// 本代理在本机回环 127.0.0.1 起一个极轻量 POSIX HTTP 服务：
/// - 把远端 m3u8（含多层 master 嵌套）重写为本地地址；
/// - VLC 请求本地 m3u8 时毫秒级返回（后台预取，绝不阻塞回包）；
/// - 后台 8 路并发预取播放窗口内 24 个分片并落盘缓存；
/// - VLC 请求任意分片时：命中缓存立即回；未命中优先拉当前片，并立即把预取窗口中心移到该片位置（seek 跟手）。
/// 全程使用 GCD + URLSession（不占用 Swift cooperative 线程池）。
final class LocalHLSProxy: @unchecked Sendable {
    static let shared = LocalHLSProxy()

    private var serverSocket: Int32 = -1
    private(set) var port: UInt16 = 0
    private var startLock = NSLock()
    private let acceptQueue = DispatchQueue(label: "zflo.hlsproxy.accept", qos: .userInitiated)
    private let workerQueue = DispatchQueue(label: "zflo.hlsproxy.worker", qos: .userInitiated, attributes: .concurrent)

    // 会话：一个播放 URL 对应一个 session token（保留最近 4 个会话）
    private struct Session {
        let token: String
        let rootPlaylistURL: String
        let referer: String?
        let userAgent: String
        let headers: [String: String]
        var mediaPlaylistURL: String?
    }
    private var sessions: [String: Session] = [:]
    private var order: [String] = []
    private let lock = NSLock()

    // 磁盘分片缓存（LRU，上限 600MB）
    private let cacheDir: URL
    private var accessLog: [String: TimeInterval] = [:]
    private let cacheLock = NSLock()
    private let maxCacheBytes: Int64 = 600 * 1024 * 1024

    // 预取调度状态（按 session token 隔离）
    private struct PrefetchState {
        var targetCenterURL: String = ""
        var generation: Int = 0
    }
    private var prefetchBySession: [String: PrefetchState] = [:]

    /// 前景会话：专供 VLC 当前正在等的分片/列表请求，绝不与后台预取抢连接
    private let foregroundSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpMaximumConnectionsPerHost = 6
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 25
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    /// 后台预取会话：独立连接池并发拉未来分片
    private let prefetchSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpMaximumConnectionsPerHost = 8
        c.timeoutIntervalForRequest = 18
        c.timeoutIntervalForResource = 30
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    private init() {
        cacheDir = FileSystem.thumbsDir.deletingLastPathComponent()
            .appendingPathComponent("HLSCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        start()
    }

    // MARK: - 公开接口

    /// 为给定的源播放地址生成本地代理 URL；非 http(s) 或直播非 HLS 返回原地址
    func localURL(for rawURL: String, referer: String? = nil, userAgent: String? = nil, headers: [String: String] = [:]) -> URL? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") else { return nil }

        // 若非明确 HLS（无 .m3u8 后缀），先探测是否网页中转页（/share/ 等），解出真实 m3u8
        var finalPlaylistURL = trimmed
        let kind = SourceParser.inferMediaUrlKind(trimmed)
        if !kind.isHls {
            let isMp4Like = kind.ext != "http" && kind.ext != ".html"
            if isMp4Like {
                // 纯 mp4 直链不经过 HLS 代理（直接 VLC 播放，保留原生 mp4 seek）
                return nil
            }
            // 无扩展名播放地址 / share 页：同步解析超时控制在 6s 内（在调用方后台线程执行）
            if let resolved = resolvePageToM3U8Sync(trimmed, referer: referer, headers: headers, timeout: 6) {
                finalPlaylistURL = resolved
            } else {
                // 解不出 m3u8 的直接返回 nil（让 VLC 原样尝试，不误把 mp4 塞进 m3u8 解析）
                return nil
            }
        }

        startLock.lock()
        if serverSocket < 0 { start() }
        startLock.unlock()
        guard port > 0 else { return nil }

        let token = String(format: "%08x", arc4random())
        let ua = (userAgent?.isEmpty == false ? userAgent! : HTTPClient.desktopUserAgent)
        let sess = Session(token: token, rootPlaylistURL: finalPlaylistURL, referer: referer, userAgent: ua, headers: headers, mediaPlaylistURL: nil)
        lock.lock()
        sessions[token] = sess
        order.append(token)
        while order.count > 6 {
            let old = order.removeFirst()
            sessions.removeValue(forKey: old)
            prefetchBySession.removeValue(forKey: old)
        }
        lock.unlock()

        guard let enc = finalPlaylistURL.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        // 用 query 形式传 id 与 u，避免 path 中编码斜杠问题
        return URL(string: "http://127.0.0.1:\(port)/m3u8?sid=\(token)&u=\(enc)")
    }

    func stopSession(for urlString: String) {
        // 不做激进清理（保留分片缓存便于重进秒开）
    }

    // MARK: - 网页中转页解直链（/share/<id> → const url = "..."）

    private func resolvePageToM3U8Sync(_ pageURL: String, referer: String?, headers: [String: String], timeout: TimeInterval) -> String? {
        let sem = DispatchSemaphore(value: 0)
        let box = LockedBox<String?>()
        workerQueue.async {
            let reqBox = self.makeRequestSync(url: pageURL, referer: referer, headers: headers, timeout: timeout)
            guard let req = reqBox, let (data, resp) = try? self.dataSync(req), (resp as? HTTPURLResponse)?.statusCode ?? 0 == 200 else {
                sem.signal()
                return
            }
            let html = SourceParser.decodeText(data)
            let resolved = self.extractM3U8(fromHTML: html, baseURL: pageURL)
            box.value = resolved
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeout + 1)
        return box.value ?? nil
    }

    private func extractM3U8(fromHTML html: String, baseURL: String) -> String? {
        let text = SourceParser.normalizeEmbeddedURL(html)
        // 1) 直接绝对 m3u8 链接
        let absPattern = #"https?://[^\s"'\`<>\\]+?\.m3u8(?:\?[^\s"'\`<>\\]*)?"#
        if let r = text.range(of: absPattern, options: [.regularExpression, .caseInsensitive]) {
            return String(text[r])
        }
        // 2) const url = "/path/xx.m3u8?sign=..." 或 "url":"..." 等键值对中的相对路径
        let relPatterns = [
            #"["']url["']\s*[:=]\s*["'](/[^"']+\.m3u8[^"']*)["']"#,
            #"(?i)\b(?:const|var|let)\s+url\s*=\s*["'](/[^"']+)["']"#,
            #"["'](/(?:[^\s"']+?/)?(?:index|playlist|master|video|mixed)?[^"']*\.m3u8[^"']*)["']"#
        ]
        for pat in relPatterns {
            guard let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            guard let m = regex.firstMatch(in: text, range: range), m.numberOfRanges >= 2,
                  let captureRange = Range(m.range(at: 1), in: text) else { continue }
            let rel = String(text[captureRange])
            if let resolved = URL(string: rel, relativeTo: URL(string: baseURL))?.absoluteString {
                return resolved
            }
        }
        return nil
    }

    // MARK: - POSIX Socket HTTP 服务

    private func start() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // 系统分配空闲端口
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { close(fd); return }
        guard listen(fd, 64) == 0 else { close(fd); return }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        port = UInt16(bigEndian: bound.sin_port)
        serverSocket = fd

        acceptQueue.async { [weak self] in
            self?.acceptLoop(fd: fd)
        }
    }

    private func acceptLoop(fd: Int32) {
        while true {
            var addr = sockaddr()
            var len = socklen_t(MemoryLayout<sockaddr>.size)
            let client = accept(fd, &addr, &len)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            // 设置 socket 读写超时 20s，防止 VLC 挂起连接导致 fd 泄漏
            var tv = timeval(tv_sec: 20, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            workerQueue.async {
                self.handleConnection(client)
            }
        }
    }

    private func handleConnection(_ client: Int32) {
        defer { close(client) }
        // 读请求头（到 \r\n\r\n 为止）
        var buffer = [UInt8]()
        buffer.reserveCapacity(2048)
        var tmp = [UInt8](repeating: 0, count: 2048)
        while buffer.count < 16384 {
            let n = read(client, &tmp, 2048)
            if n <= 0 { return }
            buffer.append(contentsOf: tmp[0..<n])
            if let _ = findHeaderEnd(buffer) { break }
        }
        guard let headerEnd = findHeaderEnd(buffer),
              let headerStr = String(bytes: buffer[0..<headerEnd], encoding: .utf8) else {
            writeSimpleResponse(client, status: "400 Bad Request", body: Data())
            return
        }
        let firstLine = headerStr.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            writeSimpleResponse(client, status: "400 Bad Request", body: Data())
            return
        }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        // 解析 range header
        var rangeHeader: String?
        for line in headerStr.components(separatedBy: "\r\n").dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces).lowercased() == "range" {
                rangeHeader = kv[1].trimmingCharacters(in: .whitespaces)
            }
        }

        guard let comps = URLComponents(string: "http://127.0.0.1\(target)"),
              let items = comps.queryItems else {
            writeSimpleResponse(client, status: "404 Not Found", body: Data())
            return
        }
        let sid = items.first(where: { $0.name == "sid" })?.value ?? ""
        let u = items.first(where: { $0.name == "u" })?.value ?? ""

        lock.lock()
        let sess = sessions[sid]
        lock.unlock()

        if comps.path == "/m3u8" {
            servePlaylist(client: client, method: method, sessionToken: sid, playlistURL: u, fallbackSession: sess)
        } else if comps.path == "/seg" {
            serveSegment(client: client, method: method, sessionToken: sid, segmentURL: u, rangeHeader: rangeHeader, fallbackSession: sess)
        } else {
            writeSimpleResponse(client, status: "404 Not Found", body: Data())
        }
    }

    private func findHeaderEnd(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for i in 0...(bytes.count - 4) {
            if bytes[i] == 13, bytes[i+1] == 10, bytes[i+2] == 13, bytes[i+3] == 10 {
                return i + 4
            }
        }
        return nil
    }

    private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        var sent = 0
        let total = data.count
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            while sent < total {
                let n = send(fd, base.advanced(by: sent), total - sent, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    private func writeSimpleResponse(_ fd: Int32, status: String, body: Data, contentType: String = "text/plain", extraHeaders: [String] = []) {
        var head = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\nAccess-Control-Allow-Origin: *\r\n"
        for h in extraHeaders { head += "\(h)\r\n" }
        head += "\r\n"
        guard let headData = head.data(using: .utf8), writeAll(fd, headData) else { return }
        if !body.isEmpty { _ = writeAll(fd, body) }
    }

    // MARK: - m3u8 处理与本地重写

    private func servePlaylist(client: Int32, method: String, sessionToken: String, playlistURL: String, fallbackSession: Session?) {
        let referer = fallbackSession?.referer
        let ua = fallbackSession?.userAgent ?? HTTPClient.desktopUserAgent
        let extraHeaders = fallbackSession?.headers ?? [:]

        guard let req = makeRequestSync(url: playlistURL, referer: referer, headers: extraHeaders, userAgent: ua, timeout: 12),
              let (data, resp) = try? dataSync(req) else {
            writeSimpleResponse(client, status: "502 Bad Gateway", body: Data("m3u8 fetch failed".utf8))
            return
        }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            writeSimpleResponse(client, status: "502 Bad Gateway", body: Data("upstream \(status)".utf8))
            return
        }
        let rawText = SourceParser.decodeText(data)
        guard rawText.contains("#EXTM3U") else {
            writeSimpleResponse(client, status: "502 Bad Gateway", body: Data("not m3u8".utf8))
            return
        }

        let finalURL = (resp as? HTTPURLResponse)?.url?.absoluteString ?? playlistURL

        let lines = rawText.components(separatedBy: CharacterSet.newlines)
        var outLines: [String] = []
        var subPlaylistURLs: [String] = []
        var segmentURLs: [String] = []

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                // 重写 EXT-X-KEY URI 走本地代理（防止加密流跨域/防盗链拉不到 key）
                if (line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-MAP:") || line.hasPrefix("#EXT-X-MEDIA:")),
                   let r = line.range(of: "URI=\""),
                   let endQ = line[r.upperBound...].firstIndex(of: "\"") {
                    let uri = String(line[r.upperBound..<endQ])
                    if let absURI = absoluteURL(uri, base: finalURL),
                       let enc = absURI.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
                        let newURI = "URI=\"http://127.0.0.1:\(port)/seg?sid=\(sessionToken)&u=\(enc)\""
                        outLines.append(String(line[..<r.lowerBound]) + newURI + String(line[line.index(after: endQ)...]))
                        continue
                    }
                }
                // 不强制传 EXT-X-DISCONTINUITY 以外的广告过滤，保持时长准确
                outLines.append(line)
            } else {
                if let abs = absoluteURL(line, base: finalURL) {
                    let isSubPlaylist = line.lowercased().contains(".m3u8")
                    if let enc = abs.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
                        outLines.append("http://127.0.0.1:\(port)/\(isSubPlaylist ? "m3u8" : "seg")?sid=\(sessionToken)&u=\(enc)")
                    } else {
                        outLines.append(abs)
                    }
                    if isSubPlaylist {
                        subPlaylistURLs.append(abs)
                    } else {
                        segmentURLs.append(abs)
                    }
                } else {
                    outLines.append(line)
                }
            }
        }

        // 后台触发预取：子 playlist 先预取主分片列表，再并发拉分片
        let sToken = sessionToken
        let segList = segmentURLs
        workerQueue.async {
            if !segList.isEmpty {
                self.schedulePrefetch(sessionToken: sToken, segmentURLs: segList, centerIndex: 0)
            }
        }
        for sub in subPlaylistURLs.prefix(2) {
            // 顺便后台预取第一个子播放列表里的分片（这样 VLC 再请求子列表时也能提前开始拉分片）
            let sRef = referer
            let sUA = ua
            workerQueue.async {
                guard let r = self.makeRequestSync(url: sub, referer: sRef, headers: extraHeaders, userAgent: sUA, timeout: 10),
                      let (d, _) = try? self.dataSync(r, session: self.prefetchSession) else { return }
                let t = SourceParser.decodeText(d)
                let segs = t.components(separatedBy: CharacterSet.newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && !$0.hasPrefix("#") }
                    .compactMap { self.absoluteURL($0, base: sub) }
                if !segs.isEmpty {
                    self.schedulePrefetch(sessionToken: sToken, segmentURLs: segs, centerIndex: 0)
                }
            }
        }

        let bodyData = outLines.joined(separator: "\n").data(using: .utf8) ?? Data()
        if method == "HEAD" {
            var head = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
            if let h = head.data(using: .utf8) { _ = writeAll(client, h) }
        } else {
            writeSimpleResponse(client, status: "200 OK", body: bodyData, contentType: "application/vnd.apple.mpegurl")
        }
    }

    private func absoluteURL(_ str: String, base: String) -> String? {
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") { return trimmed }
        if trimmed.hasPrefix("//") { return "https:" + trimmed }
        guard let url = URL(string: trimmed, relativeTo: URL(string: base)) else { return nil }
        return url.absoluteString
    }

    // MARK: - 分片下载 / 缓存 / 纯异步并发预取（无阻塞线程、单飞合并下载）

    private let engineLock = NSLock()
    /// 单飞下载表：正在下载的 segmentURL -> 等待该分片的回调列表（前景 VLC 请求优先级最高）
    private var inflightDownloads: [String: [((Data?, Bool) -> Void)]] = [:]
    /// 正在运行的后台预取下载数（上限 8）
    private var activePrefetchCount = 0
    private let maxPrefetchConcurrency = 8
    /// 待预取队列（FIFO，每次 seek 窗口重排优先级）
    private var prefetchQueue: [(segURL: String, sessionToken: String)] = []
    /// 预取元数据（referer / ua / headers）
    private var sessionMeta: [String: (referer: String?, ua: String, headers: [String: String])] = [:]
    /// 各会话的分片列表与预取中心
    private var sessionPlaylist: [String: [String]] = [:]
    private var sessionCenter: [String: Int] = [:]

    private func cacheFileURL(for segURL: String) -> URL {
        let h = FNV1aHash.hash(segURL)
        return cacheDir.appendingPathComponent("\(h).ts")
    }

    private func serveSegment(client: Int32, method: String, sessionToken: String, segmentURL: String, rangeHeader: String?, fallbackSession: Session?) {
        // 每次 VLC 请求分片（代表当前播放位置），立即更新预取窗口中心
        notifyPlaybackPosition(sessionToken: sessionToken, segmentURL: segmentURL)

        let fileURL = cacheFileURL(for: segmentURL)
        let key = fileURL.lastPathComponent
        touchCache(key)

        // 1) 磁盘缓存命中：立即切片回给 VLC
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0,
           let fh = try? FileHandle(forReadingFrom: fileURL) {
            defer { try? fh.close() }
            let (status, offset, length, extra) = computeRange(size: size, rangeHeader: rangeHeader)
            do {
                try fh.seek(toOffset: UInt64(offset))
                let data = fh.readData(ofLength: Int(length))
                writeSimpleResponse(client, status: status, body: data, contentType: "video/mp2t", extraHeaders: extra)
            } catch {
                writeSimpleResponse(client, status: "500 Internal Server Error", body: Data())
            }
            return
        }

        // 2) 未命中缓存：合并到单飞下载（若预取已在下载这片则直接共享，不重复发请求）
        let referer = fallbackSession?.referer
        let ua = fallbackSession?.userAgent ?? HTTPClient.desktopUserAgent
        let extraHeaders = fallbackSession?.headers ?? [:]

        // 若客户端指定了非整片 Range，直接透传（避免切片错位）
        if let rangeHeader, rangeHeader.lowercased().hasPrefix("bytes="),
           rangeHeader.trimmingCharacters(in: .whitespaces) != "bytes=0-" {
            guard let req = makeRequestSync(url: segmentURL, referer: referer, headers: extraHeaders, userAgent: ua, timeout: 15) else {
                writeSimpleResponse(client, status: "502 Bad Gateway", body: Data())
                return
            }
            var fetchReq = req
            fetchReq.setValue(rangeHeader, forHTTPHeaderField: "Range")
            guard let (data, resp) = try? dataSync(fetchReq) else {
                writeSimpleResponse(client, status: "502 Bad Gateway", body: Data())
                return
            }
            let http = resp as? HTTPURLResponse
            let code = http?.statusCode ?? 200
            if code == 206 {
                var extra: [String] = []
                if let cr = http?.value(forHTTPHeaderField: "Content-Range") { extra.append("Content-Range: \(cr)") }
                writeSimpleResponse(client, status: "206 Partial Content", body: data, contentType: "video/mp2t", extraHeaders: extra)
            } else {
                writeSimpleResponse(client, status: "200 OK", body: data, contentType: "video/mp2t")
            }
            return
        }

        // 纯异步等待下载结果：回调里直接写 socket 回 VLC（绝不占线程 sleep/wait）
        fetchSegmentShared(url: segmentURL, referer: referer, ua: ua, headers: extraHeaders, isPrefetch: false, priorityFront: true) { [weak self] data, _ in
            guard let self else { return }
            guard let data, !data.isEmpty else {
                self.writeSimpleResponse(client, status: "502 Bad Gateway", body: Data())
                return
            }
            self.writeSimpleResponse(client, status: "200 OK", body: data, contentType: "video/mp2t")
        }
    }

    private func computeRange(size: Int64, rangeHeader: String?) -> (String, Int64, Int64, [String]) {
        guard let rangeHeader, rangeHeader.lowercased().hasPrefix("bytes=") else {
            return ("200 OK", 0, size, [])
        }
        let spec = rangeHeader.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard let first = spec.first, let start = Int64(first) else {
            return ("200 OK", 0, size, [])
        }
        var end = size - 1
        if spec.count > 1, let e = Int64(spec[1]) { end = min(e, size - 1) }
        if start >= size || start > end {
            return ("416 Requested Range Not Satisfiable", 0, 0, ["Content-Range: bytes */\(size)"])
        }
        return ("206 Partial Content", start, end - start + 1, ["Content-Range: bytes \(start)-\(end)/\(size)"])
    }

    private func touchCache(_ name: String) {
        cacheLock.lock()
        accessLog[name] = Date().timeIntervalSince1970
        cacheLock.unlock()
    }

    /// 播放位置推进 / seek 定位：把预取窗口中心移动到这里，并优先预取后续 20 片 + 前 5 片
    private func schedulePrefetch(sessionToken: String, segmentURLs: [String], centerIndex: Int) {
        guard !segmentURLs.isEmpty else { return }
        lock.lock()
        let sess = sessions[sessionToken]
        lock.unlock()
        let ua = sess?.userAgent ?? HTTPClient.desktopUserAgent
        engineLock.lock()
        sessionMeta[sessionToken] = (referer: sess?.referer, ua: ua, headers: sess?.headers ?? [:])
        sessionPlaylist[sessionToken] = segmentURLs
        sessionCenter[sessionToken] = centerIndex
        engineLock.unlock()

        pumpPrefetchWindow(sessionToken: sessionToken)
    }

    private func notifyPlaybackPosition(sessionToken: String, segmentURL: String) {
        engineLock.lock()
        guard let list = sessionPlaylist[sessionToken], let idx = list.firstIndex(of: segmentURL) else {
            engineLock.unlock()
            return
        }
        let oldCenter = sessionCenter[sessionToken] ?? 0
        sessionCenter[sessionToken] = idx
        engineLock.unlock()

        // 快进/大跳（或向前推进了多片）：重排预取窗口，取消还没开始的旧窗口远处分片
        if abs(idx - oldCenter) >= 2 {
            pumpPrefetchWindow(sessionToken: sessionToken, rebuildQueue: true)
        }
    }

    private func pumpPrefetchWindow(sessionToken: String, rebuildQueue: Bool = false) {
        engineLock.lock()
        guard let list = sessionPlaylist[sessionToken], !list.isEmpty else {
            engineLock.unlock()
            return
        }
        let center = max(0, min(sessionCenter[sessionToken] ?? 0, list.count - 1))

        var orderedTargets: [String] = []
        let fwdEnd = min(list.count, center + 20)
        if center < fwdEnd { orderedTargets.append(contentsOf: list[center..<fwdEnd]) }
        let backStart = max(0, center - 5)
        if backStart < center { orderedTargets.append(contentsOf: list[backStart..<center].reversed()) }

        if rebuildQueue {
            // 清理属于本 session 且不在新窗口内的排队项（不影响已在下载的）
            let keepSet = Set(orderedTargets)
            prefetchQueue.removeAll { $0.sessionToken == sessionToken && !keepSet.contains($0.segURL) }
        }
        for seg in orderedTargets {
            // 已排队的不重复加入
            if !prefetchQueue.contains(where: { $0.segURL == seg && $0.sessionToken == sessionToken }) {
                prefetchQueue.append((segURL: seg, sessionToken: sessionToken))
            }
        }
        engineLock.unlock()

        startPrefetchSlots()
    }

    private func startPrefetchSlots() {
        while true {
            engineLock.lock()
            guard activePrefetchCount < maxPrefetchConcurrency, !prefetchQueue.isEmpty else {
                engineLock.unlock()
                return
            }
            // 挑出下一个未缓存且未在下载的项
            var selected: (segURL: String, sessionToken: String)?
            while !prefetchQueue.isEmpty {
                let candidate = prefetchQueue.removeFirst()
                let path = cacheFileURL(for: candidate.segURL).path
                if FileManager.default.fileExists(atPath: path) { continue }
                if inflightDownloads[candidate.segURL] != nil { continue }
                selected = candidate
                break
            }
            guard let item = selected else {
                engineLock.unlock()
                return
            }
            activePrefetchCount += 1
            let meta = sessionMeta[item.sessionToken]
            engineLock.unlock()

            fetchSegmentShared(
                url: item.segURL,
                referer: meta?.referer,
                ua: meta?.ua ?? HTTPClient.desktopUserAgent,
                headers: meta?.headers ?? [:],
                isPrefetch: true,
                priorityFront: false
            ) { [weak self] _, _ in
                guard let self else { return }
                self.engineLock.lock()
                self.activePrefetchCount -= 1
                self.engineLock.unlock()
                self.startPrefetchSlots()
            }
        }
    }

    /// 单飞共享下载：同一 URL 无论前台 VLC 还是后台预取同时来，只发一次 HTTP 请求，结果一起回调并写缓存
    private func fetchSegmentShared(url: String, referer: String?, ua: String, headers: [String: String],
                                    isPrefetch: Bool, priorityFront: Bool, completion: @escaping (Data?, Bool) -> Void) {
        let path = cacheFileURL(for: url).path
        // 再次查缓存（极小竞态窗口）
        if FileManager.default.fileExists(atPath: path), let d = try? Data(contentsOf: URL(fileURLWithPath: path)), !d.isEmpty {
            completion(d, true)
            return
        }

        engineLock.lock()
        if var callbacks = inflightDownloads[url] {
            if priorityFront {
                callbacks.insert(completion, at: 0)
            } else {
                callbacks.append(completion)
            }
            inflightDownloads[url] = callbacks
            engineLock.unlock()
            return
        }
        inflightDownloads[url] = [completion]
        engineLock.unlock()

        guard let req = makeRequestSync(url: url, referer: referer, headers: headers, userAgent: ua, timeout: 18) else {
            finishSharedDownload(url: url, data: nil, status: 0)
            return
        }
        // 后台预取用独立 prefetchSession；前台 VLC 急需分片用 foregroundSession（不抢连接）
        let urlSession = isPrefetch ? prefetchSession : foregroundSession
        let task = urlSession.dataTask(with: req) { [weak self] data, resp, _ in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let validData: Data?
            if (200..<300).contains(status), let d = data, !d.isEmpty {
                validData = d
                if let self { self.saveSegmentData(d, to: self.cacheFileURL(for: url)) }
            } else {
                validData = nil
            }
            self?.finishSharedDownload(url: url, data: validData, status: status)
        }
        task.resume()
    }

    private func finishSharedDownload(url: String, data: Data?, status: Int) {
        engineLock.lock()
        let callbacks = inflightDownloads.removeValue(forKey: url) ?? []
        engineLock.unlock()
        let ok = (200..<300).contains(status)
        for cb in callbacks { cb(data, ok) }
    }

    private func saveSegmentData(_ data: Data, to url: URL) {
        let tmp = url.appendingPathExtension("tmp\(arc4random())")
        do {
            try data.write(to: tmp)
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: tmp, to: url)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return
        }
        touchCache(url.lastPathComponent)
        evictCacheIfNeeded()
    }

    private func evictCacheIfNeeded() {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let files = try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: [.fileSizeKey, .contentAccessDateKey], options: []) else { return }
        var entries: [(URL, Int64, TimeInterval)] = []
        var total: Int64 = 0
        for f in files where f.pathExtension == "ts" {
            let v = try? f.resourceValues(forKeys: [.fileSizeKey, .contentAccessDateKey])
            let sz = Int64(v?.fileSize ?? 0)
            let at = v?.contentAccessDate?.timeIntervalSince1970 ?? 0
            entries.append((f, sz, at))
            total += sz
        }
        guard total > maxCacheBytes else { return }
        entries.sort { $0.2 < $1.2 }
        for (f, sz, _) in entries {
            try? FileManager.default.removeItem(at: f)
            total -= sz
            if total <= maxCacheBytes / 2 { break }
        }
    }

    // MARK: - HTTP 工具

    private func makeRequestSync(url: String, referer: String?, headers: [String: String] = [:], userAgent: String? = nil, timeout: TimeInterval) -> URLRequest? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = timeout
        let ua = (userAgent?.isEmpty == false ? userAgent! : HTTPClient.desktopUserAgent)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        if let referer, !referer.isEmpty {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        } else {
            // 自动同源 Referer 兜底防盗链
            if let scheme = u.scheme, let host = u.host {
                req.setValue("\(scheme)://\(host)/", forHTTPHeaderField: "Referer")
            }
        }
        for (k, v) in headers {
            if k.caseInsensitiveCompare("User-Agent") == .orderedSame || k.caseInsensitiveCompare("Referer") == .orderedSame { continue }
            req.setValue(v, forHTTPHeaderField: k)
        }
        return req
    }

    private func dataSync(_ request: URLRequest, session: URLSession? = nil) throws -> (Data, URLResponse) {
        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox()
        let task = (session ?? foregroundSession).dataTask(with: request) { data, resp, err in
            box.set(data: data, response: resp, error: err)
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + request.timeoutInterval + 5)
        return try box.result()
    }

    private final class ResultBox: @unchecked Sendable {
        private var data: Data?
        private var response: URLResponse?
        private var error: Error?
        private let l = NSLock()
        func set(data: Data?, response: URLResponse?, error: Error?) {
            l.lock(); defer { l.unlock() }
            self.data = data; self.response = response; self.error = error
        }
        func result() throws -> (Data, URLResponse) {
            l.lock(); defer { l.unlock() }
            if let e = error { throw e }
            guard let d = data, let r = response else {
                throw NSError(domain: "LocalHLSProxy", code: -1, userInfo: [NSLocalizedDescriptionKey: "request timeout"])
            }
            return (d, r)
        }
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    var value: T?
}

private enum FNV1aHash {
    static func hash(_ s: String) -> String {
        var h: UInt64 = 14695981039346656037
        for byte in s.utf8 {
            h ^= UInt64(byte)
            h &*= 1099511628211
        }
        return String(h, radix: 16)
    }
}
