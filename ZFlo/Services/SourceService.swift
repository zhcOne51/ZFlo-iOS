import Foundation

/// 源服务：抓取 → 解析 → 落库 → 翻页加载
/// 对标 SourceFetcher.ts 的 fetchSource / loadMoreSourceEntries
final class SourceService {
    static let shared = SourceService()

    /// 单源刷新总死线（对齐 SOURCE_DEADLINE_MS）
    static let sourceDeadline: TimeInterval = 12
    /// 单请求超时（对齐 REQUEST_TIMEOUT_MS）
    static let requestTimeout: TimeInterval = 8
    /// 采集接口分页大小（首屏页）
    static let pageSize = 60

    /// 内存缓存：sourceID → (at, url, headersKey, entries, total)
    private struct CacheEntry {
        let at: TimeInterval
        let url: String
        let headersKey: String
        let entries: [VideoFile]
        let total: Int?
    }
    private var cache: [String: CacheEntry] = [:]
    private let cacheLock = NSLock()
    private var pageCursors: [String: (nextPage: Int, pageCount: Int?)] = [:]
    private let cursorLock = NSLock()

    private init() {}

    // MARK: - 抓取

    private func fetchText(url: String, headers: [String: String], timeout: TimeInterval) async throws -> (status: Int, body: String) {
        var request = URLRequest(url: URL(string: url)!)
        request.timeoutInterval = timeout
        request.httpMethod = "GET"
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        // 采集站会拒绝 CFNetwork 默认 UA（返回 403/空），必须伪装浏览器
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
                             forHTTPHeaderField: "User-Agent")
        }
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        // 桌面端特意不注入 Referer（与 LibreTV 探活一致，避免被反爬误判）
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
        return (status, body)
    }

    private func getSourceTextChecked(url: String, headers: [String: String], timeout: TimeInterval) async throws -> String {
        let result = try await fetchText(url: url, headers: headers, timeout: timeout)
        guard result.status >= 200 && result.status < 300 else {
            throw SourceError.httpStatus(result.status)
        }
        return result.body
    }

    enum SourceError: Error, LocalizedError {
        case httpStatus(Int)
        case deadline
        case network(String)

        var errorDescription: String? {
            switch self {
            case .httpStatus(let code): return "HTTP \(code)"
            case .deadline: return "源刷新超时"
            case .network(let msg): return msg
            }
        }
    }

    /// 构造采集接口分页 URL（对齐桌面 buildSourceRequestUrl）
    /// 关键：采集接口必须带 `ac=detail`，否则返回网站首页而非 JSON 数据
    private func buildSourceRequestUrl(raw: String, page: Int?) -> String {
        guard SourceParser.isCollectorUrl(raw) else { return raw }
        guard let url = URL(string: raw) else { return raw }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var items = components?.queryItems ?? []
        if !items.contains(where: { $0.name == "ac" }) {
            items.append(URLQueryItem(name: "ac", value: "detail"))
        }
        if !items.contains(where: { $0.name == "at" }) {
            items.append(URLQueryItem(name: "at", value: "json"))
        }
        if let page {
            items.append(URLQueryItem(name: "pg", value: "\(page)"))
        }
        components?.queryItems = items
        return components?.url?.absoluteString ?? raw
    }

    // MARK: - 刷新

    /// 刷新单个源，返回刷新结果
    @discardableResult
    func refresh(source: SourceItem, force: Bool = false) async -> SourceRefreshResult {
        let now = Date().timeIntervalSince1970
        // 读取设置页的源管理偏好
        let defaults = UserDefaults.standard
        let cacheEnabled = (defaults.object(forKey: "zflo.sourceCacheEnabled") as? Bool) ?? true
        let ttlMinutes = (defaults.object(forKey: "zflo.sourceCacheTtl") as? Int) ?? 30
        let ttl = Double(max(1, ttlMinutes)) * 60
        let headersKey = try? JSONSerialization.data(withJSONObject: source.headers).base64EncodedString()

        cacheLock.lock()
        let cached = cache[source.id]
        cacheLock.unlock()

        if cacheEnabled, let cached, !force, now - cached.at < ttl,
           cached.url == source.url, cached.headersKey == headersKey {
            return SourceRefreshResult(sourceId: source.id, itemCount: cached.total ?? cached.entries.count, updatedAt: cached.at)
        }

        var updated = source
        updated.status = "refreshing"
        updated.updatedAt = now
        Database.shared.upsertSource(updated)

        do {
            let protocolType = SourceParser.detectProtocol(url: source.url, explicit: source.protocolType)
            let paged = protocolType == "json" && SourceParser.isCollectorUrl(source.url)
            let requestUrl = buildSourceRequestUrl(raw: source.url, page: paged ? 1 : nil)

            let body = try await getSourceTextChecked(url: requestUrl,
                                                      headers: source.headers,
                                                      timeout: Self.requestTimeout)

            var entries: [VideoFile]
            var declaredPages = 0
            var declaredTotal: Int?
            if paged, let json = try? JSONSerialization.jsonObject(with: body.data(using: .utf8) ?? Data()) {
                entries = SourceParser.parseVodJsonObject(json, source: source)
                let list = SourceParser.extractVodList(json)
                declaredPages = readDeclaredPageCount(json)
                declaredTotal = readDeclaredTotal(json)
            } else {
                entries = SourceParser.parseSourceContent(text: body, source: source, protocolType: protocolType)
            }

            // 空结果 + 采集接口 → ac 回退链
            if entries.isEmpty && SourceParser.isCollectorUrl(source.url) {
                if let altEntries = await tryAltAc(requestUrl: requestUrl, source: source) {
                    entries = altEntries
                }
            }

            // 全部入库（先删旧条目，避免残留）
            Database.shared.deleteVideos(ofSource: source.id)
            stampLoadOrder(&entries, batch: 0)
            for entry in entries {
                Database.shared.upsertVideo(entry)
            }

            // 更新游标
            if paged {
                cursorLock.lock()
                pageCursors[source.id] = (nextPage: 2, pageCount: declaredPages > 0 ? declaredPages : nil)
                cursorLock.unlock()
            }

            let result = SourceRefreshResult(
                sourceId: source.id,
                itemCount: declaredTotal ?? entries.count,
                updatedAt: now,
                success: true
            )

            cacheLock.lock()
            cache[source.id] = CacheEntry(at: now, url: source.url, headersKey: headersKey ?? "", entries: entries, total: declaredTotal)
            cacheLock.unlock()

            updated.status = "active"
            updated.lastUpdated = now
            updated.itemCount = declaredTotal ?? entries.count
            updated.lastError = nil
            Database.shared.upsertSource(updated)
            return result
        } catch {
            updated.status = "error"
            updated.lastError = error.localizedDescription
            Database.shared.upsertSource(updated)
            return SourceRefreshResult(sourceId: source.id, success: false, error: error.localizedDescription)
        }
    }

    /// 采集接口 ac 参数回退链（并发发起，命中非空即取）
    private func tryAltAc(requestUrl: String, source: SourceItem) async -> [VideoFile]? {
        let currentAc = URLComponents(string: requestUrl)?.queryItems?.first(where: { $0.name == "ac" })?.value
        let altAcs = ["videolist", "list", "detail"].filter { $0 != currentAc }
        var results: [VideoFile] = []

        await withTaskGroup(of: [VideoFile]?.self) { group in
            for ac in altAcs {
                group.addTask {
                    var components = URLComponents(string: requestUrl)!
                    var items = components.queryItems ?? []
                    items.removeAll { $0.name == "ac" }
                    items.append(URLQueryItem(name: "ac", value: ac))
                    components.queryItems = items
                    guard let url = components.url?.absoluteString else { return nil }
                    guard let body = try? await self.getSourceTextChecked(url: url, headers: source.headers, timeout: Self.requestTimeout) else { return nil }
                    let entries = SourceParser.parseVodJson(body, source: source)
                    return entries.isEmpty ? nil : entries
                }
            }
            // 收集全部结果（提前 break 在 TaskGroup 里会等待剩余任务，这里简单收集）
            for await result in group {
                if let result, !result.isEmpty, results.isEmpty {
                    results = result
                }
            }
        }
        return results.isEmpty ? nil : results
    }

    /// 读取源站声明的总页数（对齐 readDeclaredPageCount）
    private func readDeclaredPageCount(_ json: Any) -> Int {
        guard let dict = json as? [String: Any] else { return 0 }
        let value = dict["pagecount"] ?? (dict["data"] as? [String: Any])?["pagecount"] ?? 0
        return Int(value as? String ?? String(describing: value)) ?? 0
    }

    /// 读取源站声明的总条数（对齐 readDeclaredTotal）
    private func readDeclaredTotal(_ json: Any) -> Int? {
        guard let dict = json as? [String: Any] else { return nil }
        let value = dict["total"] ?? (dict["data"] as? [String: Any])?["total"] ?? 0
        if let n = value as? Int { return n }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private func stampLoadOrder(_ entries: inout [VideoFile], batch: Int) {
        for (i, var entry) in entries.enumerated() {
            entry.sourceBatch = batch
            entry.sourceOrder = i
            entries[i] = entry
        }
    }

    // MARK: - 翻页加载（对齐 loadMoreSourceEntries）

    /// 加载下一页：把新抓到的条目追加入库，返回本次加载条数
    @discardableResult
    func loadMore(sourceId: String) async -> Int {
        guard let source = Database.shared.source(id: sourceId) else { return 0 }
        let protocolType = SourceParser.detectProtocol(url: source.url, explicit: source.protocolType)
        guard protocolType == "json", SourceParser.isCollectorUrl(source.url) else { return 0 }

        cursorLock.lock()
        let cursor = pageCursors[sourceId] ?? (nextPage: 2, pageCount: nil)
        cursorLock.unlock()

        guard cursor.nextPage >= 2 else { return 0 }
        // 超过声明页数上限
        if let pageCount = cursor.pageCount, cursor.nextPage > pageCount { return 0 }

        let requestUrl = buildSourceRequestUrl(raw: source.url, page: cursor.nextPage)
        do {
            let body = try await getSourceTextChecked(url: requestUrl, headers: source.headers, timeout: Self.requestTimeout)
            guard let json = try? JSONSerialization.jsonObject(with: body.data(using: .utf8) ?? Data()) else { return 0 }
            var entries = SourceParser.parseVodJsonObject(json, source: source)
            let declaredPages = readDeclaredPageCount(json)
            stampLoadOrder(&entries, batch: cursor.nextPage - 1)
            for entry in entries { Database.shared.upsertVideo(entry) }

            cursorLock.lock()
            pageCursors[sourceId] = (nextPage: cursor.nextPage + 1, pageCount: declaredPages > 0 ? declaredPages : cursor.pageCount)
            cursorLock.unlock()
            return entries.count
        } catch {
            return 0
        }
    }

    // MARK: - 删除/批量刷新

    func deleteSource(id: String) {
        Database.shared.deleteSource(id: id)
        cacheLock.lock(); cache.removeValue(forKey: id); cacheLock.unlock()
        cursorLock.lock(); pageCursors.removeValue(forKey: id); cursorLock.unlock()
    }

    func refreshAll() async {
        let sources = Database.shared.allSources().filter(\.enabled)
        for source in sources {
            _ = await refresh(source: source)
        }
    }
}

struct SourceRefreshResult {
    var sourceId: String
    var itemCount: Int?
    var updatedAt: Double?
    var success: Bool = true
    var error: String?
}
