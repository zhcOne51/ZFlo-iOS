import Foundation

/// 源服务：抓取 → 解析 → 落库 → 翻页加载 → 订阅派生源同步
/// 对标 SourceFetcher.ts 的 fetchSource / loadMoreSourceEntries / fetchSubscriptionSources
final class SourceService {
    static let shared = SourceService()

    /// 单请求超时（对齐 REQUEST_TIMEOUT_MS）
    static let requestTimeout: TimeInterval = 12
    /// 订阅拉取超时（订阅文件通常较大）
    static let subscriptionTimeout: TimeInterval = 20
    /// 采集接口分页大小（首屏页）
    static let pageSize = 60

    private struct CacheEntry {
        let at: TimeInterval
        let url: String
        let headersKey: String
        let entries: [VideoFile]
        let total: Int?
    }

    private struct Cursor {
        var nextPage: Int
        var pageCount: Int?
        var exhausted: Bool
        var duplicateStreak: Int = 0
    }

    private var cache: [String: CacheEntry] = [:]
    private let cacheLock = NSLock()
    private var pageCursors: [String: Cursor] = [:]
    private let cursorLock = NSLock()
    private let http = HTTPClient.shared

    /// 源解析与批量落库的专用 GCD 串行队列：
    /// 绝不在 Swift cooperative 线程池里跑大 JSON/M3U 正则解析或同步 SQLite 写事务，
    /// 避免占满协作池线程导致整个 App（网络回调、播放器控制、Task 调度）随机卡死数秒。
    private static let workQueue = DispatchQueue(label: "zflo.source.serial.work", qos: .utility)

    private let inFlightLock = NSLock()
    private var inFlightSources: Set<String> = []

    private func offPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in
            Self.workQueue.async {
                cont.resume(returning: work())
            }
        }
    }

    private init() {}

    // MARK: - 偏好

    private var preferredConcurrency: Int {
        let value = UserDefaults.standard.integer(forKey: "zflo.sourceConcurrency")
        return min(8, max(2, value == 0 ? 4 : value))
    }

    private var cacheEnabled: Bool {
        (UserDefaults.standard.object(forKey: "zflo.sourceCacheEnabled") as? Bool) ?? true
    }

    private var cacheTTL: TimeInterval {
        let minutes = UserDefaults.standard.integer(forKey: "zflo.sourceCacheTtl")
        return Double(max(1, minutes == 0 ? 30 : minutes)) * 60
    }

    func clearCache() {
        cacheLock.lock(); cache.removeAll(); cacheLock.unlock()
        cursorLock.lock(); pageCursors.removeAll(); cursorLock.unlock()
    }

    // MARK: - 刷新入口

    @discardableResult
    func refresh(source: SourceItem, force: Bool = false) async -> SourceRefreshResult {
        inFlightLock.lock()
        if inFlightSources.contains(source.id) {
            inFlightLock.unlock()
            return SourceRefreshResult(sourceId: source.id, itemCount: source.itemCount, updatedAt: source.lastUpdated, success: true)
        }
        inFlightSources.insert(source.id)
        inFlightLock.unlock()

        defer {
            inFlightLock.lock()
            inFlightSources.remove(source.id)
            inFlightLock.unlock()
        }

        let exists = await offPool { [self] in Database.shared.source(id: source.id) != nil }
        guard exists else {
            return SourceRefreshResult(sourceId: source.id, success: false, error: "源已被删除")
        }
        if source.isSubscription {
            return await refreshSubscription(source: source, force: force)
        }
        return await refreshEntries(source: source, force: force)
    }

    /// 刷新全部启用源：先订阅（同步派生源并刷新子源），再刷新其余源。
    /// 并发数读取「源管理偏好」，不再是一条一条串行。
    func refreshAll(force: Bool = true, progress: ((Int, Int) -> Void)? = nil) async {
        let all = Database.shared.allSources().filter(\.enabled)
        guard !all.isEmpty else { return }

        let subscriptions = all.filter(\.isSubscription)
        let others = all.filter { !$0.isSubscription }
        let total = all.count
        var completed = 0
        var refreshed = Set<String>()

        progress?(0, total)

        let subResults = await mapConcurrent(subscriptions, limit: preferredConcurrency) { source in
            await self.refresh(source: source, force: force)
        }
        for result in subResults {
            completed += 1
            if result.success {
                refreshed.insert(result.sourceId)
                refreshed.formUnion(result.childSourceIds)
            }
            progress?(min(completed, total), total)
        }

        let pending = others.filter { !refreshed.contains($0.id) }
        let otherResults = await mapConcurrent(pending, limit: preferredConcurrency) { source in
            await self.refresh(source: source, force: force)
        }
        _ = otherResults
        progress?(total, total)
    }

    // MARK: - 订阅刷新

    private func missingSourceResult(_ sourceId: String) -> SourceRefreshResult {
        SourceRefreshResult(sourceId: sourceId, success: false, error: "源已被删除")
    }

    private func refreshSubscription(source: SourceItem, force: Bool) async -> SourceRefreshResult {
        let now = Date().timeIntervalSince1970
        var updated = source
        updated.status = "refreshing"
        updated.updatedAt = now
        Database.shared.upsertSource(updated)

        do {
            let body = try await http.text(url: source.url,
                                           headers: source.headers,
                                           timeout: Self.subscriptionTimeout)
            // 刷新期间源被删除：不能把已删除的源写回数据库
            guard Database.shared.source(id: source.id) != nil else {
                return missingSourceResult(source.id)
            }
            let candidates = await offPool { SourceParser.parseSubscriptionSources(text: body, source: source) }
            guard !candidates.isEmpty else {
                updated.status = "error"
                updated.lastError = "订阅内容里没有解析到任何源（可能返回空内容、防护页或格式不支持）"
                updated.updatedAt = now
                if Database.shared.source(id: source.id) != nil {
                    Database.shared.upsertSource(updated)
                }
                NotificationCenter.postSourceDidUpdate()
                return SourceRefreshResult(sourceId: source.id, success: false, error: updated.lastError)
            }

            // 订阅地址本身就是一个采集接口媒体库：自动转成点播源，避免派生源与自身 URL 冲突
            if candidates.count == 1, candidates[0].url == source.url {
                var vod = source
                vod.type = "vod"
                vod.protocolType = "json"
                vod.status = "idle"
                vod.updatedAt = now
                Database.shared.upsertSource(vod)
                return await refreshEntries(source: vod, force: true)
            }

            guard Database.shared.source(id: source.id) != nil else {
                return missingSourceResult(source.id)
            }
            let derivedResult = await offPool { [self] () -> ([SourceItem], Int) in
                let list = self.syncDerivedSources(subscription: source, candidates: candidates)
                let cnt = Database.shared.sources(originSourceId: source.id).count
                return (list, cnt)
            }
            let children = derivedResult.0
            let derivedCount = derivedResult.1
            updated.status = "active"
            updated.lastUpdated = now
            updated.itemCount = derivedCount
            updated.lastError = nil
            updated.updatedAt = now
            Database.shared.upsertSource(updated)

            // 派生源较多时同步刷新会让「添加订阅」转好几分钟。
            // 这里先返回（订阅本身已成功），子源在后台按偏好并发刷新，
            // 每完成一个就发通知让列表刷新计数。
            let enabledChildren = children.filter(\.enabled)
            let childIds = enabledChildren.map(\.id)
            if !enabledChildren.isEmpty {
                Task.detached(priority: .utility) { [weak self] in
                    guard let self else { return }
                    _ = await self.mapConcurrent(enabledChildren, limit: self.preferredConcurrency) { child in
                        let result = await self.refresh(source: child, force: force)
                        NotificationCenter.postSourceDidUpdate()
                        return result
                    }
                    NotificationCenter.postSourceDidUpdate()
                }
            }
            NotificationCenter.postSourceDidUpdate()
            return SourceRefreshResult(
                sourceId: source.id,
                itemCount: derivedCount,
                updatedAt: now,
                success: true,
                childSourceIds: childIds
            )
        } catch {
            updated.status = "error"
            updated.lastError = error.localizedDescription
            updated.updatedAt = now
            if Database.shared.source(id: source.id) != nil {
                Database.shared.upsertSource(updated)
            }
            NotificationCenter.postSourceDidUpdate()
            return SourceRefreshResult(sourceId: source.id, success: false, error: updated.lastError)
        }
    }

    /// 把订阅清单增量同步为派生源。返回本次清单对应的源（含复用的同 URL 源）。
    @discardableResult
    private func syncDerivedSources(subscription: SourceItem,
                                    candidates: [SourceParser.SourceCandidate]) -> [SourceItem] {
        let existing = Database.shared.sources(originSourceId: subscription.id)
        var existingByURL: [String: SourceItem] = [:]
        for source in existing { existingByURL[source.url] = source }

        // 全局按 URL 去重：手加源 / 其他订阅已派生的同 URL 源不重复建
        var globalByURL: [String: SourceItem] = [:]
        for source in Database.shared.allSources() where source.id != subscription.id {
            globalByURL[source.url] = source
        }

        let now = Date().timeIntervalSince1970
        var result: [SourceItem] = []
        var seen = Set<String>()

        for candidate in candidates {
            let url = candidate.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty, !seen.contains(url), url != subscription.url else { continue }
            seen.insert(url)

            if var source = existingByURL[url] {
                source.name = candidate.name
                source.group = candidate.group
                source.type = candidate.type
                source.protocolType = candidate.protocolType ?? source.protocolType
                if !candidate.headers.isEmpty { source.headers = candidate.headers }
                source.origin = "subscription"
                source.originSourceId = subscription.id
                source.subscriptionKey = url
                source.updatedAt = now
                Database.shared.upsertSource(source)
                result.append(Database.shared.source(url: url) ?? source)
                continue
            }

            if var claimed = globalByURL[url] {
                // 手加源保持不变（类型/协议/名称由用户决定），只保证不重复建源
                if claimed.originSourceId == nil || claimed.originSourceId?.isEmpty == true {
                    claimed.origin = "manual"
                }
                Database.shared.upsertSource(claimed)
                result.append(Database.shared.source(url: url) ?? claimed)
                continue
            }

            var source = SourceItem(
                id: UUID().uuidString,
                name: candidate.name,
                type: candidate.type,
                url: url,
                group: candidate.group,
                protocolType: candidate.protocolType ?? SourceParser.detectProtocol(url: url, explicit: nil),
                enabled: candidate.enabled,
                headers: candidate.headers,
                origin: "subscription",
                originSourceId: subscription.id,
                subscriptionKey: url,
                createdAt: now,
                updatedAt: now
            )
            source.priority = 100
            source.status = "idle"
            source.remark = candidate.remark
            Database.shared.upsertSource(source)
            let persisted = Database.shared.source(url: url) ?? source
            globalByURL[url] = persisted
            result.append(persisted)
        }

        // 回收：只删除本订阅派生、且本次清单里已不存在的源；清单为空时绝不回收
        let keep = Set(result.map(\.id))
        for old in existing where !keep.contains(old.id) {
            Database.shared.deleteSource(id: old.id)
        }
        return result
    }

    // MARK: - 普通源刷新

    private func refreshEntries(source: SourceItem, force: Bool) async -> SourceRefreshResult {
        let now = Date().timeIntervalSince1970
        let headersKey = source.headers.keys.sorted()
            .map { "\($0)=\(source.headers[$0] ?? "")" }
            .joined(separator: "&")

        cacheLock.lock()
        let cached = cache[source.id]
        cacheLock.unlock()

        if cacheEnabled, let cached, !force, now - cached.at < cacheTTL,
           cached.url == source.url, cached.headersKey == headersKey {
            let count = max(cached.entries.count, cached.total ?? 0)
            return SourceRefreshResult(sourceId: source.id, itemCount: count, updatedAt: cached.at)
        }

        var updated = source
        updated.status = "refreshing"
        updated.updatedAt = now
        Database.shared.upsertSource(updated)

        // 直接媒体地址不需要抓正文；.m3u8 可能是多频道 IPTV 列表，必须抓正文区分
        let directKind = SourceParser.inferMediaUrlKind(source.url)
        if !SourceParser.isCollectorUrl(source.url),
           directKind.ext != "http",
           directKind.ext != ".txt",
           directKind.ext != ".m3u",
           directKind.ext != ".m3u8" {
            guard Database.shared.source(id: source.id) != nil else {
                return missingSourceResult(source.id)
            }
            let entry = SourceParser.buildEntry(source,
                                                name: source.name.isEmpty ? "直链" : source.name,
                                                url: source.url,
                                                group: source.group)
            let saved = Database.shared.replaceVideos(ofSource: source.id, with: [entry])
            if saved {
                updated.status = "active"
                updated.lastUpdated = now
                updated.itemCount = 1
                updated.lastError = nil
                updated.updatedAt = now
                updated.pageCursor = nil
                Database.shared.upsertSource(updated)
                cacheLock.lock()
                cache[source.id] = CacheEntry(at: now, url: source.url, headersKey: headersKey,
                                              entries: [entry], total: 1)
                cacheLock.unlock()
                NotificationCenter.postSourceDidUpdate()
                return SourceRefreshResult(sourceId: source.id, itemCount: 1, updatedAt: now, success: true)
            }
        }

        do {
            let protocolType = SourceParser.detectProtocol(url: source.url, explicit: source.protocolType)
            let paged = protocolType == "json" && SourceParser.isCollectorUrl(source.url)
            let requestUrl = buildSourceRequestUrl(raw: source.url, page: paged ? 1 : nil)

            let body = try await http.text(url: requestUrl,
                                           headers: source.headers,
                                           timeout: Self.requestTimeout)
            // 刷新期间源被删除：不能继续写条目/把源写回数据库
            guard Database.shared.source(id: source.id) != nil else {
                return missingSourceResult(source.id)
            }

            var entries: [VideoFile] = []
            var declaredPages = 0
            var declaredTotal: Int?
            var initialJson: Any?
            let trimmedForJSON = body.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerHead = String(trimmedForJSON.prefix(32)).lowercased()
            let looksLikeJSON = trimmedForJSON.hasPrefix("{") || trimmedForJSON.hasPrefix("[") ||
                lowerHead.hasPrefix("callback(") || lowerHead.hasPrefix("jsonp") ||
                lowerHead.contains("jsonp")
            // 解析与 JSON 反序列化放到专用 GCD 队列（不占协作池）
            let parseResult = await offPool { [self] () -> ([VideoFile], Int, Int?, Any?) in
                let parsedBodyJSON: Any? = looksLikeJSON ? SourceParser.jsonObject(from: body) : nil
                var localEntries: [VideoFile] = []
                var localPages = 0
                var localTotal: Int? = nil
                var localJSON: Any? = nil
                if paged {
                    if let json = parsedBodyJSON {
                        localJSON = json
                        localEntries = SourceParser.parseVodJsonObject(json, source: source)
                        localPages = self.readDeclaredPageCount(json)
                        localTotal = self.readDeclaredTotal(json)
                    }
                } else {
                    localEntries = SourceParser.parseSourceContent(text: body, source: source, protocolType: protocolType)
                }
                if localEntries.isEmpty {
                    let sniffed = SourceParser.sniffProtocol(text: body, urlHint: source.url)
                    if sniffed != protocolType {
                        localEntries = SourceParser.parseSourceContent(text: body, source: source, protocolType: sniffed)
                    }
                }
                return (localEntries, localPages, localTotal, localJSON)
            }
            entries = parseResult.0
            declaredPages = parseResult.1
            declaredTotal = parseResult.2
            initialJson = parseResult.3

            if let json = initialJson, SourceParser.isSubscriptionPayload(json) {
                let candidates = await offPool { SourceParser.parseSubscriptionSources(text: body, source: source) }
                if candidates.contains(where: { $0.url != source.url }) {
                    var subscription = source
                    subscription.type = "subscription"
                    subscription.protocolType = "json"
                    subscription.updatedAt = now
                    Database.shared.upsertSource(subscription)
                    return await refreshSubscription(source: subscription, force: true)
                }
            }

            // TVBox/源清单被误加为点播：自动转成订阅源并同步派生源。
            let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if entries.isEmpty, trimmedBody.hasPrefix("{") || trimmedBody.hasPrefix("[") {
                let candidates = await offPool { SourceParser.parseSubscriptionSources(text: body, source: source) }
                if candidates.contains(where: { $0.url != source.url }) {
                    var subscription = source
                    subscription.type = "subscription"
                    subscription.protocolType = "json"
                    subscription.updatedAt = now
                    Database.shared.upsertSource(subscription)
                    return await refreshSubscription(source: subscription, force: true)
                }
            }

            // 空结果 + 采集接口 → ac 回退链（并发，命中非空即取）
            if entries.isEmpty && SourceParser.isCollectorUrl(source.url) {
                if let alt = await tryAltAc(requestUrl: requestUrl, source: source, protocolType: protocolType) {
                    entries = alt.entries
                    declaredPages = max(declaredPages, alt.pages)
                    declaredTotal = declaredTotal ?? alt.total
                }
            }

            // 条目全是 /share/ 中转页（没有真实媒体后缀）时，也走详情页降级
            let hasPlayableURL = entries.contains { entry in
                guard let url = entry.networkUrl else { return false }
                let kind = SourceParser.inferMediaUrlKind(url)
                return kind.isHls || kind.isDash || kind.ext != "http"
            }
            // 只有整页都没有可播放直链时才走详情降级，绝不把整页条目替换成第一部的分集
            if entries.isEmpty,
               let json = initialJson, let vodId = firstVodId(json) {
                let detailEntries = await fetchDetailEntries(source: source, vodId: vodId)
                if !detailEntries.isEmpty { entries = detailEntries }
            }

            // 空结果不能算成功：保留旧条目/旧计数，明确报错（对齐桌面 P0-2）
            guard !entries.isEmpty else {
                updated.status = "error"
                updated.lastError = "未解析到任何条目（源可能返回空内容、防护页或接口结构已变更）"
                updated.updatedAt = now
                if Database.shared.source(id: source.id) != nil {
                    Database.shared.upsertSource(updated)
                }
                NotificationCenter.postSourceDidUpdate()
                return SourceRefreshResult(sourceId: source.id, success: false, error: updated.lastError)
            }

            guard Database.shared.source(id: source.id) != nil else {
                return missingSourceResult(source.id)
            }
            let saved = await offPool { [self] in self.saveEntries(entries, sourceId: source.id, replace: true) }
            guard saved else {
                updated.status = "error"
                updated.lastError = "条目写入数据库失败"
                updated.updatedAt = now
                if Database.shared.source(id: source.id) != nil {
                    Database.shared.upsertSource(updated)
                }
                NotificationCenter.postSourceDidUpdate()
                return SourceRefreshResult(sourceId: source.id, success: false, error: updated.lastError)
            }

            let count = max(entries.count, declaredTotal ?? 0)
            updated.status = "active"
            updated.lastUpdated = now
            updated.itemCount = count
            updated.lastError = nil
            updated.updatedAt = now
            updated.pageCursor = paged
                ? PageCursor(nextPage: 2, pageCount: declaredPages > 0 ? declaredPages : nil)
                : nil
            Database.shared.upsertSource(updated)

            cursorLock.lock()
            if paged {
                pageCursors[source.id] = Cursor(
                    nextPage: 2,
                    pageCount: declaredPages > 0 ? declaredPages : nil,
                    exhausted: false
                )
            } else {
                pageCursors[source.id] = Cursor(nextPage: 1, pageCount: 1, exhausted: true)
            }
            cursorLock.unlock()

            cacheLock.lock()
            cache[source.id] = CacheEntry(at: now, url: source.url, headersKey: headersKey,
                                          entries: entries, total: declaredTotal)
            cacheLock.unlock()

            NotificationCenter.postSourceDidUpdate()
            return SourceRefreshResult(sourceId: source.id, itemCount: count, updatedAt: now, success: true)
        } catch {
            updated.status = "error"
            updated.lastError = error.localizedDescription
            updated.updatedAt = now
            if Database.shared.source(id: source.id) != nil {
                Database.shared.upsertSource(updated)
            }
            NotificationCenter.postSourceDidUpdate()
            return SourceRefreshResult(sourceId: source.id, success: false, error: updated.lastError)
        }
    }

    /// 构造采集接口分页 URL（对齐桌面 buildSourceRequestUrl）
    /// 关键：采集接口必须带 `ac=detail`，否则返回网站首页而非 JSON 数据
    private func buildSourceRequestUrl(raw: String, page: Int?) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SourceParser.isCollectorUrl(trimmed) else { return trimmed }

        if var components = URLComponents(string: trimmed) {
            var items = components.queryItems ?? []
            if !items.contains(where: { $0.name.caseInsensitiveCompare("ac") == .orderedSame }) {
                items.append(URLQueryItem(name: "ac", value: "detail"))
            }
            // 强制 JSON：TVBox 里常见 at=xml 接口，iOS 无 XML 解析器
            items.removeAll { $0.name.caseInsensitiveCompare("at") == .orderedSame }
            items.append(URLQueryItem(name: "at", value: "json"))
            if let page {
                items.removeAll { $0.name.caseInsensitiveCompare("pg") == .orderedSame }
                items.append(URLQueryItem(name: "pg", value: "\(max(1, page))"))
            }
            components.queryItems = items
            if let url = components.url?.absoluteString { return url }
        }

        // URL 解析失败时按字符串拼接兜底
        var url = trimmed
        let lower = url.lowercased()
        let sep = url.contains("?") ? "&" : "?"
        if !lower.contains("ac=") { url += "\(sep)ac=detail" }
        if !lower.contains("at=") { url += "&at=json" }
        if let page { url += "&pg=\(max(1, page))" }
        return url
    }

    /// 采集接口 ac 参数回退链（并发发起，命中非空即取）
    private func tryAltAc(requestUrl: String,
                          source: SourceItem,
                          protocolType: String) async -> (entries: [VideoFile], pages: Int, total: Int?)? {
        let currentAc = URLComponents(string: requestUrl)?
            .queryItems?
            .first(where: { $0.name.caseInsensitiveCompare("ac") == .orderedSame })?
            .value
        let altAcs = ["videolist", "list", "detail"].filter { $0 != currentAc }

        return await withTaskGroup(of: (entries: [VideoFile], pages: Int, total: Int?)?.self) { group in
            for ac in altAcs {
                group.addTask {
                    guard var components = URLComponents(string: requestUrl) else { return nil }
                    var items = components.queryItems ?? []
                    items.removeAll { $0.name.caseInsensitiveCompare("ac") == .orderedSame }
                    items.append(URLQueryItem(name: "ac", value: ac))
                    components.queryItems = items
                    guard let url = components.url?.absoluteString else { return nil }
                    guard let body = try? await self.http.text(url: url,
                                                               headers: source.headers,
                                                               timeout: Self.requestTimeout) else { return nil }
                    guard let json = SourceParser.jsonObject(from: body) else { return nil }
                    let entries = await self.offPool { SourceParser.parseVodJsonObject(json, source: source) }
                    return (entries, self.readDeclaredPageCount(json), self.readDeclaredTotal(json))
                }
            }
            for await result in group {
                if let result, !result.entries.isEmpty {
                    group.cancelAll()
                    return result
                }
            }
            return nil
        }
    }

    /// 采集响应里的第一条 vod_id（详情页降级用）
    private func firstVodId(_ json: Any) -> String? {
        for item in SourceParser.extractVodList(json) {
            if let n = item["vod_id"] as? NSNumber { return n.stringValue }
            if let s = item["vod_id"] as? String, !s.isEmpty { return s }
            if let s = item["id"] as? String, !s.isEmpty { return s }
        }
        return nil
    }

    /// 采集列表不含播放地址时，抓详情页 HTML 提取 m3u8/mp4 直链
    private func fetchDetailEntries(source: SourceItem, vodId: String) async -> [VideoFile] {
        guard let root = collectorRoot(source.url) else { return [] }
        let detailURL = "\(root)/index.php/vod/detail/id/\(vodId).html"
        var headers = source.headers
        headers["Accept"] = "text/html,application/xhtml+xml"
        guard let html = try? await http.text(url: detailURL,
                                              headers: headers,
                                              timeout: Self.requestTimeout) else { return [] }
        let normalizedHTML = html
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u002F", with: "/")

        let patterns = [
            #"https?:\/\/[^"'\s<>]+\.m3u8[^"'\s<>]*"#,
            #""url"\s*:\s*"([^"]+\.m3u8[^"]*)""#,
            #""url"\s*:\s*"([^"]+\.mp4[^"]*)""#
        ]
        var urls: [String] = []
        var seen = Set<String>()
        for pattern in patterns {
            for raw in VideoExtractorService.shared.regexMatches(pattern, in: normalizedHTML) {
                let normalized = SourceParser.normalizeEmbeddedURL(raw)
                guard SourceParser.isChannelUrl(normalized), !seen.contains(normalized) else { continue }
                seen.insert(normalized)
                urls.append(normalized)
            }
        }
        guard !urls.isEmpty else { return [] }
        return urls.enumerated().map { index, url in
            SourceParser.buildEntry(source,
                                    name: urls.count > 1 ? "\(source.name) · 第\(index + 1)集" : source.name,
                                    url: url,
                                    group: source.group)
        }
    }

    private func collectorRoot(_ raw: String) -> String? {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme,
              let host = components.host else { return nil }
        return "\(scheme)://\(host)"
    }

    /// 读取源站声明的总页数（对齐 readDeclaredPageCount）
    private func readDeclaredPageCount(_ json: Any) -> Int {
        guard let dict = json as? [String: Any] else { return 0 }
        let value = dict["pagecount"] ?? (dict["data"] as? [String: Any])?["pagecount"]
        guard let value else { return 0 }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) ?? 0 }
        return 0
    }

    /// 读取源站声明的总条数；缺失/0 返回 nil，避免把有内容的源显示成 0 条
    private func readDeclaredTotal(_ json: Any) -> Int? {
        guard let dict = json as? [String: Any] else { return nil }
        let value = dict["total"] ?? (dict["data"] as? [String: Any])?["total"]
        guard let value else { return nil }
        let number: Int?
        if let n = value as? NSNumber { number = n.intValue }
        else if let s = value as? String { number = Int(s) }
        else { number = nil }
        guard let number, number > 0 else { return nil }
        return number
    }

    /// 全局追加序号：源视频按「抓回来的先后」连续追加到列表底部，不做任何重排。
    /// 同一批内部保持源站返回的顺序。
    private static var appendCounter: Int = {
        UserDefaults.standard.integer(forKey: "zflo.sourceAppendCounter")
    }()
    private let appendLock = NSLock()

    private func nextAppendBase() -> Int {
        appendLock.lock()
        defer { appendLock.unlock() }
        let base = Self.appendCounter
        Self.appendCounter += 10000
        UserDefaults.standard.set(Self.appendCounter, forKey: "zflo.sourceAppendCounter")
        return base
    }

    /// 保存源条目并打上连续追加序号（batch=追加批次，order=批内顺序）
    @discardableResult
    private func saveEntries(_ entries: [VideoFile], sourceId: String, replace: Bool) -> Bool {
        let base = nextAppendBase()
        var stamped: [VideoFile] = []
        for (i, var entry) in entries.enumerated() {
            entry.sourceBatch = base / 10000
            entry.sourceOrder = base % 10000 + i
            stamped.append(entry)
        }
        if replace {
            return Database.shared.replaceVideos(ofSource: sourceId, with: stamped)
        }
        Database.shared.upsertVideos(stamped)
        return true
    }

    // MARK: - 翻页加载（对齐 loadMoreSourceEntries）

    /// 加载下一页：把新抓到的条目追加入库，返回本次加载条数
    @discardableResult
    func loadMore(sourceId: String) async -> Int {
        guard let source = Database.shared.source(id: sourceId), !source.isSubscription else { return 0 }
        let protocolType = SourceParser.detectProtocol(url: source.url, explicit: source.protocolType)
        guard protocolType == "json", SourceParser.isCollectorUrl(source.url) else { return 0 }

        cursorLock.lock()
        var cursor = pageCursors[sourceId] ??
            source.pageCursor.map { Cursor(nextPage: $0.nextPage, pageCount: $0.pageCount, exhausted: false) } ??
            Cursor(nextPage: 2, pageCount: nil, exhausted: false)
        cursorLock.unlock()

        guard !cursor.exhausted else { return 0 }
        if let pageCount = cursor.pageCount, cursor.nextPage > pageCount {
            cursor.exhausted = true
            cursorLock.lock(); pageCursors[sourceId] = cursor; cursorLock.unlock()
            return 0
        }

        let requestUrl = buildSourceRequestUrl(raw: source.url, page: cursor.nextPage)
        do {
            let body = try await http.text(url: requestUrl, headers: source.headers, timeout: Self.requestTimeout)
            let parsed = await offPool { [self] () -> (Int, [VideoFile], Int, Int?) in
                guard let json = SourceParser.jsonObject(from: body) else { return (0, [], 0, nil) }
                let list = SourceParser.parseVodJsonObject(json, source: source)
                let rawCount = SourceParser.extractVodList(json).count
                let pages = self.readDeclaredPageCount(json)
                let total = self.readDeclaredTotal(json)
                let existingIds = Database.shared.sourceVideoIDs(sourceId: sourceId)
                let fresh = list.filter { !existingIds.contains($0.id) }
                if !list.isEmpty { _ = self.saveEntries(list, sourceId: sourceId, replace: false) }
                return (rawCount, fresh, pages, total)
            }
            let rawCount = parsed.0
            let fresh = parsed.1
            let declaredPages = parsed.2
            let declaredTotal = parsed.3

            cursor.nextPage += 1
            if let pageCount = declaredPages > 0 ? declaredPages : cursor.pageCount, cursor.nextPage > pageCount {
                cursor.exhausted = true
            }
            if rawCount == 0 {
                cursor.exhausted = true
            } else if fresh.isEmpty {
                // 源站忽略 pg、每页返回同一批：连续 2 页没有新内容才判定到底
                cursor.duplicateStreak += 1
                if cursor.duplicateStreak >= 2 { cursor.exhausted = true }
            } else {
                cursor.duplicateStreak = 0
            }
            cursorLock.lock(); pageCursors[sourceId] = cursor; cursorLock.unlock()

            let existingCount = Database.shared.sourceVideoCount(sourceId: sourceId)
            var updated = source
            updated.itemCount = max(existingCount, declaredTotal ?? 0)
            updated.pageCursor = PageCursor(nextPage: cursor.nextPage, pageCount: cursor.pageCount)
            updated.updatedAt = Date().timeIntervalSince1970
            Database.shared.upsertSource(updated)
            NotificationCenter.postSourceDidUpdate()
            return fresh.count
        } catch {
            return 0
        }
    }

    /// 该源是否还有下一页（UI 用来决定是否显示「加载更多」）。传入已读出的 source 可避免逐源查库。
    func hasMore(sourceId: String, knownSource: SourceItem? = nil) -> Bool {
        cursorLock.lock()
        let cursor = pageCursors[sourceId]
        cursorLock.unlock()
        guard let cursor else {
            guard let source = knownSource ?? Database.shared.source(id: sourceId) else { return false }
            if let stored = source.pageCursor, let pageCount = stored.pageCount {
                return stored.nextPage <= pageCount
            }
            return SourceParser.isCollectorUrl(source.url) && !source.isSubscription
        }
        return !cursor.exhausted
    }

    // MARK: - 跨源在线搜索（对齐桌面端跨源搜索：wd 参数 + 流式追加）

    /// 单个源按关键词搜索。采集接口 `?ac=detail&wd=关键词` 直接返回匹配条目，
    /// 不需要先把整个源翻完——与电脑版一致。
    func search(source: SourceItem, query: String) async -> [VideoFile] {
        guard !source.isSubscription else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // 采集接口：走 wd 参数在线搜索
        if SourceParser.isCollectorUrl(source.url) {
            guard var components = URLComponents(string: source.url) else { return [] }
            var items = components.queryItems ?? []
            items.removeAll { ["ac", "at", "wd", "pg"].contains($0.name.lowercased()) }
            items.append(URLQueryItem(name: "ac", value: "detail"))
            items.append(URLQueryItem(name: "at", value: "json"))
            items.append(URLQueryItem(name: "wd", value: trimmed))
            components.queryItems = items
            guard let requestUrl = components.url?.absoluteString else { return [] }
            guard let body = try? await http.text(url: requestUrl, headers: source.headers, timeout: Self.requestTimeout),
                  let json = SourceParser.jsonObject(from: body) else { return [] }
            let entries = await offPool { SourceParser.parseVodJsonObject(json, source: source) }
            if !entries.isEmpty { return await resolveSearchEntries(entries) }
            // 部分源 ac=detail 不支持 wd，回退 videolist
            return await searchWithAc(source: source, query: trimmed, ac: "videolist")
        }

        // M3U/TXT 直播源：抓回全文按名字过滤
        if let body = try? await http.text(url: source.url, headers: source.headers, timeout: Self.requestTimeout) {
            let protocolType = SourceParser.detectProtocol(url: source.url, explicit: source.protocolType)
            return await offPool {
                let entries = SourceParser.parseSourceContent(text: body, source: source, protocolType: protocolType)
                return entries.filter { Pinyin.fuzzyMatch(text: $0.name, query: trimmed) }
            }
        }
        return []
    }

    private func searchWithAc(source: SourceItem, query: String, ac: String) async -> [VideoFile] {
        guard var components = URLComponents(string: source.url) else { return [] }
        var items = components.queryItems ?? []
        items.removeAll { ["ac", "at", "wd", "pg"].contains($0.name.lowercased()) }
        items.append(URLQueryItem(name: "ac", value: ac))
        items.append(URLQueryItem(name: "at", value: "json"))
        items.append(URLQueryItem(name: "wd", value: query))
        components.queryItems = items
        guard let requestUrl = components.url?.absoluteString else { return [] }
        guard let body = try? await http.text(url: requestUrl, headers: source.headers, timeout: Self.requestTimeout),
              let json = SourceParser.jsonObject(from: body) else { return [] }
        let entries = SourceParser.parseVodJsonObject(json, source: source)
        return entries.isEmpty ? entries : await resolveSearchEntries(entries)
    }

    /// 在线搜索结果里指向 HTML 播放页/中转页的条目，并发解析真实 m3u8/mp4；直链原样保留
    private func resolveSearchEntries(_ entries: [VideoFile]) async -> [VideoFile] {
        let isWebPage: (VideoFile) -> Bool = { item in
            let kind = SourceParser.inferMediaUrlKind(item.networkUrl ?? "")
            return !kind.isHls && !kind.isDash && kind.ext == "http"
        }
        let webEntries = Array(entries.filter(isWebPage).prefix(12))
        guard !webEntries.isEmpty else { return entries }
        let groups = await mapConcurrent(webEntries, limit: 4) { item -> (String, [VideoFile]) in
            guard let pageUrl = item.networkUrl else { return (item.id, [item]) }
            let info = await VideoExtractorService.shared.extractFromUrl(pageUrl)
            let videos = info.videos
            if videos.isEmpty { return (item.id, [item]) }
            let mapped = videos.prefix(4).enumerated().map { idx, v -> VideoFile in
                var copy = item
                copy.id = "\(item.id)#\(idx)"
                copy.path = "\(item.sourceId ?? "src"):\(item.id)#\(idx)"
                copy.networkUrl = v.url
                let kind = SourceParser.inferMediaUrlKind(v.url)
                copy.extension = kind.ext
                copy.isHls = kind.isHls
                copy.isDash = kind.isDash
                copy.referer = v.headers["Referer"] ?? item.referer
                copy.userAgent = v.headers["User-Agent"] ?? item.userAgent
                if videos.count > 1 { copy.name = "\(item.name) · \(v.quality ?? "线路\(idx + 1)")" }
                return copy
            }
            return (item.id, mapped)
        }
        var mapDict: [String: [VideoFile]] = [:]
        for (key, list) in groups { mapDict[key] = list }
        var out: [VideoFile] = []
        for item in entries {
            if let resolved = mapDict[item.id] { out.append(contentsOf: resolved) }
            else { out.append(item) }
        }
        return out
    }

    // MARK: - 删除 / 编辑 / 批量刷新

    func deleteSource(id: String) {
        Database.shared.deleteSource(id: id)
        cacheLock.lock(); cache.removeValue(forKey: id); cacheLock.unlock()
        cursorLock.lock(); pageCursors.removeValue(forKey: id); cursorLock.unlock()
        NotificationCenter.postSourceDidUpdate()
    }

    /// 编辑源：URL / headers / 协议变化时清缓存并删除旧条目，避免刷新拉回旧地址内容
    func updateSource(_ source: SourceItem) {
        let old = Database.shared.source(id: source.id)
        let changed = old == nil ||
            old?.url != source.url ||
            old?.headers != source.headers ||
            old?.protocolType != source.protocolType
        var updated = source
        updated.updatedAt = Date().timeIntervalSince1970
        Database.shared.upsertSource(updated)
        if changed {
            cacheLock.lock(); cache.removeValue(forKey: source.id); cacheLock.unlock()
            cursorLock.lock(); pageCursors.removeValue(forKey: source.id); cursorLock.unlock()
            if old?.url != source.url {
                Database.shared.deleteVideos(ofSource: source.id)
                updated.itemCount = 0
                updated.status = "idle"
                updated.lastError = nil
                updated.pageCursor = nil
                Database.shared.upsertSource(updated)
            }
        }
        NotificationCenter.postSourceDidUpdate()
    }

    func setEnabled(_ enabled: Bool, sourceId: String) {
        guard var source = Database.shared.source(id: sourceId) else { return }
        source.enabled = enabled
        source.status = enabled ? (source.itemCount > 0 ? "active" : "idle") : "disabled"
        source.updatedAt = Date().timeIntervalSince1970
        Database.shared.upsertSource(source)
        if source.isSubscription {
            for var child in Database.shared.sources(originSourceId: sourceId) {
                child.enabled = enabled
                child.status = enabled ? (child.itemCount > 0 ? "active" : "idle") : "disabled"
                child.updatedAt = source.updatedAt
                Database.shared.upsertSource(child)
            }
        }
        NotificationCenter.postSourceDidUpdate()
    }

    // MARK: - 并发工具

    func mapConcurrent<T, R>(_ items: [T],
                                     limit: Int,
                                     _ worker: @escaping (T) async -> R) async -> [R] {
        guard !items.isEmpty else { return [] }
        let size = max(1, min(limit, items.count))
        return await withTaskGroup(of: (Int, R).self) { group in
            var results = [R?](repeating: nil, count: items.count)
            var iterator = items.enumerated().makeIterator()

            for _ in 0..<size {
                if let (index, item) = iterator.next() {
                    group.addTask { (index, await worker(item)) }
                }
            }
            for await (index, result) in group {
                results[index] = result
                if let (nextIndex, nextItem) = iterator.next() {
                    group.addTask { (nextIndex, await worker(nextItem)) }
                }
            }
            return results.compactMap { $0 }
        }
    }
}

struct SourceRefreshResult {
    var sourceId: String
    var itemCount: Int?
    var updatedAt: Double?
    var success: Bool = true
    var error: String?
    var childSourceIds: [String] = []
}

extension Notification.Name {
    /// 后台派生源刷新完成（UI 收到后重新读数据库）
    static let zfloSourceDidUpdate = Notification.Name("zfloSourceDidUpdate")
}

extension NotificationCenter {
    /// 统一在主线程投递源更新通知：避免非 @MainActor 上下文收到通知后裸 Task {} 跑在后台线程并修改 @State
    static func postSourceDidUpdate() {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: .zfloSourceDidUpdate, object: nil)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .zfloSourceDidUpdate, object: nil)
            }
        }
    }
}
