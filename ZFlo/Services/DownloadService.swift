import Foundation
import GRDB
import CryptoKit

/// 下载服务：直链分片 + HLS 分段下载 + 断点续传
/// 修复要点：取消/暂停不会被覆盖成 error；HLS 分片断点保留；不使用同步信号量阻塞 cooperative 线程；
/// URL 安全构造（不闪退）；同名文件不串数据；主/子清单透传 Referer/User-Agent；重启恢复 running 状态。
final class DownloadService: NSObject, ObservableObject {
    static let shared = DownloadService()

    @Published var tasks: [DownloadTask] = []

    private var activeTasks: [String: Task<Void, Never>] = [:]
    private let activeTasksLock = NSLock()

    private func activeTask(for id: String) -> Task<Void, Never>? {
        activeTasksLock.lock(); defer { activeTasksLock.unlock() }
        return activeTasks[id]
    }

    private func setActiveTask(_ task: Task<Void, Never>?, for id: String) {
        activeTasksLock.lock(); defer { activeTasksLock.unlock() }
        if let task { activeTasks[id] = task } else { activeTasks.removeValue(forKey: id) }
    }
    private let concurrencyLimit = 4
    // 进度落库与 @Published 刷新节流：避免下载速度较快时每秒数十次写 SQLite + 全量重刷 tasks 把主线程拖卡
    private let progressLock = NSLock()
    private var lastPersistByTask: [String: TimeInterval] = [:]
    private var pendingPublish = false

    private func progressShouldPersist(_ taskID: String, force: Bool) -> Bool {
        let now = Date().timeIntervalSince1970
        progressLock.lock()
        defer { progressLock.unlock() }
        if force || now - (lastPersistByTask[taskID] ?? 0) >= 0.5 {
            lastPersistByTask[taskID] = now
            return true
        }
        return false
    }

    private override init() {
        super.init()
        var list = (try? Database.shared.dbQueue.read { db in try DownloadTask.fetchAll(db) }) ?? []
        // 上次退出时还在 running 的任务：复位成 paused，由用户点击继续（或自动重启）
        for i in list.indices where list[i].status == "running" {
            list[i].status = "paused"
            list[i].updatedAt = Date().timeIntervalSince1970
            try? Database.shared.dbQueue.write { db in try list[i].upsert(db) }
        }
        tasks = list
    }

    // MARK: - 任务管理

    private func uniqueDestURL(name: String, url: String) -> URL {
        // 用 URL 的短哈希作为前缀，避免不同源同名视频写同一个文件串数据
        let digest = SHA256.hash(data: Data(url.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return FileSystem.downloadsDir.appendingPathComponent("\(digest)-\(sanitize(name))")
    }

    func addDirect(url: String, name: String, referer: String?, headers: [String: String]? = nil) {
        let cleanUrl = Self.cleanURLString(url)
        guard Self.url(from: cleanUrl) != nil else { return }
        let dest = uniqueDestURL(name: name, url: cleanUrl)
        let task = DownloadTask(
            id: UUID().uuidString,
            name: name,
            url: cleanUrl,
            kind: "direct",
            destPath: dest.path,
            referer: referer,
            headers: headers ?? [:],
            createdAt: Date().timeIntervalSince1970,
            updatedAt: Date().timeIntervalSince1970
        )
        insert(task)
        start(taskID: task.id)
    }

    func addHLS(url: String, name: String, referer: String?, headers: [String: String]? = nil) {
        let cleanUrl = Self.cleanURLString(url)
        guard Self.url(from: cleanUrl) != nil else { return }
        let dest = uniqueDestURL(name: name, url: cleanUrl + "#hls")
        let task = DownloadTask(
            id: UUID().uuidString,
            name: name,
            url: cleanUrl,
            kind: "hls",
            destPath: dest.path,
            referer: referer,
            headers: headers ?? [:],
            createdAt: Date().timeIntervalSince1970,
            updatedAt: Date().timeIntervalSince1970
        )
        insert(task)
        start(taskID: task.id)
    }

    private func insert(_ task: DownloadTask) {
        var copy = task
        try? Database.shared.dbQueue.write { db in try copy.insert(db) }
        reload()
    }

    func reload() {
        let list = (try? Database.shared.dbQueue.read { db in try DownloadTask.fetchAll(db) }) ?? []
        if Thread.isMainThread {
            tasks = list
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.tasks = list
            }
        }
    }

    func start(taskID: String) {
        guard activeTask(for: taskID) == nil else { return }
        guard var t = Database.shared.downloadTask(id: taskID) else { return }
        t.status = "running"
        t.errorText = nil
        t.updatedAt = Date().timeIntervalSince1970
        statusCacheLock.lock()
        statusCache[taskID] = "running"
        statusCacheLock.unlock()
        progressLock.lock()
        lastPersistByTask[taskID] = 0
        progressLock.unlock()
        update(t)

        let job = Task { [weak self] in
            guard let self else { return }
            if t.kind == "hls" {
                await self.downloadHLS(taskID: taskID)
            } else {
                await self.downloadDirect(taskID: taskID)
            }
        }
        setActiveTask(job, for: taskID)
    }

    func pause(taskID: String) {
        activeTask(for: taskID)?.cancel()
        setActiveTask(nil, for: taskID)
        statusCacheLock.lock()
        statusCache[taskID] = "paused"
        statusCacheLock.unlock()
        if var t = Database.shared.downloadTask(id: taskID) {
            if t.status == "running" {
                t.status = "paused"
                t.updatedAt = Date().timeIntervalSince1970
                update(t)
            }
        }
    }

    func remove(taskID: String) {
        activeTask(for: taskID)?.cancel()
        setActiveTask(nil, for: taskID)
        statusCacheLock.lock()
        statusCache.removeValue(forKey: taskID)
        statusCacheLock.unlock()
        if let t = Database.shared.downloadTask(id: taskID) {
            try? FileManager.default.removeItem(atPath: t.destPath)
            try? FileManager.default.removeItem(at: tmpDir(for: t))
        }
        try? Database.shared.dbQueue.write { db in
            try DownloadTask.filter(Column("id") == taskID).deleteAll(db)
        }
        reload()
    }

    private var pendingTasksByID: [String: DownloadTask] = [:]

    private func update(_ task: DownloadTask, throttled: Bool = false) {
        if !throttled || progressShouldPersist(task.id, force: false) {
            try? Database.shared.dbQueue.write { db in try task.upsert(db) }
        }
        publishInMemoryOnly(task)
    }

    private func publishInMemoryOnly(_ task: DownloadTask) {
        progressLock.lock()
        pendingTasksByID[task.id] = task
        if pendingPublish {
            progressLock.unlock()
            return
        }
        pendingPublish = true
        progressLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.progressLock.lock()
            self.pendingPublish = false
            let pending = self.pendingTasksByID
            self.pendingTasksByID.removeAll()
            self.progressLock.unlock()
            var list = self.tasks
            var indexByID: [String: Int] = [:]
            for (i, item) in list.enumerated() { indexByID[item.id] = i }
            for (id, item) in pending {
                if let idx = indexByID[id] { list[idx] = item }
                else { list.insert(item, at: 0) }
            }
            self.tasks = list
        }
    }

    private func sanitize(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|")
        var n = name.components(separatedBy: invalid).joined(separator: "_")
        if n.isEmpty { n = "video" }
        if !n.contains(".") { n += ".mp4" }
        return String(n.prefix(120))
    }

    private func tmpDir(for task: DownloadTask) -> URL {
        // 分片临时目录放进 Library/Caches，避免下载中的 .ts 分片被媒体库当视频扫进「全部」
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("ZFloDownloadSegments/\(task.id)-segs", isDirectory: true)
    }

    // MARK: - URL 安全构造

    static func cleanURLString(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // 多地址分隔符只取第一个地址；去掉尾部的参数拼接
        if let bar = s.firstIndex(of: "|") { s = String(s[..<bar]) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func url(from raw: String) -> URL? {
        let s = cleanURLString(raw)
        guard !s.isEmpty else { return nil }
        if let u = URL(string: s) { return u }
        // 含中文/空格等非法字符时做一次 percent-encoding
        if let encoded = s.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) {
            return URL(string: encoded)
        }
        return nil
    }

    private func makeRequest(urlString: String, headers: [String: String]) -> URLRequest? {
        guard let u = Self.url(from: urlString) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 30
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        return req
    }

    private func mergedHeaders(for task: DownloadTask) -> [String: String] {
        var headers = task.headers
        if let referer = task.referer, !referer.isEmpty, headers["Referer"] == nil {
            headers["Referer"] = referer
        }
        if headers["User-Agent"] == nil {
            headers["User-Agent"] = HTTPClient.desktopUserAgent
        }
        return headers
    }

    private func markPaused(taskID: String) {
        if var t = Database.shared.downloadTask(id: taskID), t.status != "done", t.status != "cancelled" {
            t.status = "paused"
            t.updatedAt = Date().timeIntervalSince1970
            update(t)
        }
        clearActive(taskID: taskID)
    }

    private var statusCache: [String: String] = [:]
    private let statusCacheLock = NSLock()

    private func isCancelledOrPaused(_ taskID: String) -> Bool {
        if Task.isCancelled { return true }
        statusCacheLock.lock()
        let cachedPaused = statusCache[taskID] == "paused"
        statusCacheLock.unlock()
        if cachedPaused { return true }
        // running 不永久缓存（外部暂停后取消 Task 同时会把 statusCache 置为 paused，最多多读一次库）
        let status = Database.shared.downloadTask(id: taskID)?.status ?? ""
        return status == "paused"
    }

    // MARK: - 直链下载

    private func downloadDirect(taskID: String) async {
        guard let task = Database.shared.downloadTask(id: taskID) else { clearActive(taskID: taskID); return }
        let headers = mergedHeaders(for: task)

        guard let probeReq = makeRequest(urlString: task.url, headers: headers) else {
            fail(taskID: taskID, error: "无效的下载地址")
            return
        }

        // 探测总大小与 Range 支持（只读响应头，不把 body 读进内存）
        var total: Int64 = 0
        var supportsRange = false
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config)
        do {
            let (bytes, response) = try await session.bytes(for: probeReq)
            try? bytes.task.cancel()
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 206 {
                    supportsRange = true
                    total = http.value(forHTTPHeaderField: "Content-Range")?
                        .split(separator: "/").last.flatMap { Int64($0) } ?? 0
                } else if http.statusCode == 200 {
                    // 服务器忽略 Range：不要先白下全量，直接走整包流式写盘
                    total = http.expectedContentLength > 0 ? http.expectedContentLength : 0
                    supportsRange = false
                }
            }
        } catch {
            if isCancelledOrPaused(taskID) { markPaused(taskID: taskID); return }
            fail(taskID: taskID, error: "无法连接下载地址：\(error.localizedDescription)")
            return
        }

        if isCancelledOrPaused(taskID) { markPaused(taskID: taskID); return }

        if !supportsRange || total <= 0 {
            await downloadWhole(taskID: taskID)
            return
        }

        var t0 = task
        t0.totalSize = total
        update(t0)

        let fm = FileManager.default
        if !fm.fileExists(atPath: task.destPath) {
            fm.createFile(atPath: task.destPath, contents: nil)
        }
        guard let handle = FileHandle(forWritingAtPath: task.destPath) else {
            fail(taskID: taskID, error: "无法创建文件")
            return
        }
        defer { try? handle.close() }

        var existing = (try? fm.attributesOfItem(atPath: task.destPath)[.size] as? Int64) ?? 0
        if existing >= total {
            // 已有完整文件：直接完成
            finishDirect(taskID: taskID, total: total)
            return
        }
        if existing < 0 { existing = 0 }

        let chunkSize: Int64 = 2 * 1_048_576
        var offset = existing
        while offset < total {
            if isCancelledOrPaused(taskID) { markPaused(taskID: taskID); return }

            let chunkEnd = min(offset + chunkSize, total)
            var req = makeRequest(urlString: task.url, headers: headers)!
            req.setValue("bytes=\(offset)-\(chunkEnd - 1)", forHTTPHeaderField: "Range")
            do {
                let (data, response) = try await session.data(for: req)
                if isCancelledOrPaused(taskID) { markPaused(taskID: taskID); return }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 206 || status == 200 else {
                    fail(taskID: taskID, error: "HTTP \(status)")
                    return
                }
                // 服务器返回 200 全量时只写当前请求区间（防御）
                let writeData: Data
                if status == 200, Int64(data.count) > chunkEnd - offset {
                    writeData = data.subdata(in: 0..<Int(chunkEnd - offset))
                } else {
                    writeData = data
                }
                try handle.seek(toOffset: UInt64(offset))
                try handle.write(contentsOf: writeData)
                offset += Int64(writeData.count)

                var t = Database.shared.downloadTask(id: taskID) ?? task
                t.downloadedSize = offset
                t.totalSize = total
                t.updatedAt = Date().timeIntervalSince1970
                update(t, throttled: true)
            } catch {
                if isCancelledOrPaused(taskID) { markPaused(taskID: taskID); return }
                fail(taskID: taskID, error: error.localizedDescription)
                return
            }
        }
        finishDirect(taskID: taskID, total: total)
    }

    private func finishDirect(taskID: String, total: Int64) {
        if var task = Database.shared.downloadTask(id: taskID) {
            task.status = "done"
            task.downloadedSize = total
            task.totalSize = total
            task.updatedAt = Date().timeIntervalSince1970
            update(task)
        }
        clearActive(taskID: taskID)
    }

    /// 不支持 Range 时：使用 downloadTask 直接写临时文件，避免整包读进内存；中断可从头重下
    private func downloadWhole(taskID: String) async {
        guard let task = Database.shared.downloadTask(id: taskID) else { clearActive(taskID: taskID); return }
        let headers = mergedHeaders(for: task)
        guard let req = makeRequest(urlString: task.url, headers: headers) else {
            fail(taskID: taskID, error: "无效的下载地址")
            return
        }

        let tmpURL = URL(fileURLWithPath: task.destPath + ".partial")
        try? FileManager.default.removeItem(at: tmpURL)

        // 用下载 delegate 支持取消与进度回调
        let result = await StreamDownloadRunner.shared.run(
            request: req,
            destination: tmpURL
        ) { [weak self] written, total in
            guard let self, var updated = Database.shared.downloadTask(id: taskID), updated.status == "running" else { return }
            updated.downloadedSize = written
            if total > 0 { updated.totalSize = total }
            updated.updatedAt = Date().timeIntervalSince1970
            self.update(updated, throttled: true)
        }

        switch result {
        case .success(let total):
            if isCancelledOrPaused(taskID) {
                markPaused(taskID: taskID)
                return
            }
            do {
                try? FileManager.default.removeItem(atPath: task.destPath)
                try FileManager.default.moveItem(at: tmpURL, to: URL(fileURLWithPath: task.destPath))
                var t = Database.shared.downloadTask(id: taskID) ?? task
                t.status = "done"
                t.downloadedSize = total
                t.totalSize = max(t.totalSize, total)
                t.updatedAt = Date().timeIntervalSince1970
                update(t)
                clearActive(taskID: taskID)
            } catch {
                fail(taskID: taskID, error: "保存文件失败：\(error.localizedDescription)")
            }
        case .cancelled:
            try? FileManager.default.removeItem(at: tmpURL)
            markPaused(taskID: taskID)
        case .failure(let message):
            try? FileManager.default.removeItem(at: tmpURL)
            fail(taskID: taskID, error: message)
        }
    }

    // MARK: - HLS 下载

    private func downloadHLS(taskID: String) async {
        guard let task = Database.shared.downloadTask(id: taskID) else { clearActive(taskID: taskID); return }
        guard let baseURL = Self.url(from: task.url) else {
            fail(taskID: taskID, error: "无效的 m3u8 地址")
            return
        }
        let headers = mergedHeaders(for: task)

        guard let playlist = await fetchText(url: task.url, headers: headers), !playlist.isEmpty else {
            if isCancelledOrPaused(taskID) { markPaused(taskID: taskID); return }
            fail(taskID: taskID, error: "无法获取 m3u8 清单")
            return
        }
        if isCancelledOrPaused(taskID) { markPaused(taskID: taskID); return }

        // 解析分段（含递归子清单，透传 headers；AES-128 加密流提示暂不支持直接合并）
        guard let segments = await resolveSegments(from: playlist, baseURL: baseURL, headers: headers, depth: 0) else {
            if isCancelledOrPaused(taskID) { markPaused(taskID: taskID); return }
            fail(taskID: taskID, error: "清单中没有可下载的分片（加密或嵌套格式不支持）")
            return
        }
        guard !segments.isEmpty else {
            fail(taskID: taskID, error: "清单中没有分片")
            return
        }

        let tmpDir = tmpDir(for: task)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let fm = FileManager.default

        // 断点：已存在的分片文件直接复用，暂停不清空临时目录
        var completedCount = 0
        var failedCount = 0
        var lastDone = Int64(completedCount)

        // 有界滑动窗口（最多 concurrencyLimit 个并发 async 任务，不使用 DispatchSemaphore）
        let total = segments.count
        var nextIndex = 0
        var results: [Int: Bool] = [:]

        func segFile(_ i: Int) -> URL { tmpDir.appendingPathComponent("\(i).ts") }

        await withTaskGroup(of: (Int, Bool).self) { group in
            func enqueue() {
                guard nextIndex < total else { return }
                let i = nextIndex
                nextIndex += 1
                if fm.fileExists(atPath: segFile(i).path),
                   ((try? fm.attributesOfItem(atPath: segFile(i).path)[.size] as? Int64) ?? 0) > 0 {
                    group.addTask { (i, true) }
                    return
                }
                group.addTask { [weak self] in
                    guard let self, let req = self.makeRequest(urlString: segments[i].absoluteString, headers: headers) else {
                        return (i, false)
                    }
                    for _ in 0..<2 {
                        if Task.isCancelled { return (i, false) }
                        do {
                            let (data, response) = try await URLSession.shared.data(for: req)
                            guard (200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 0), !data.isEmpty else { continue }
                            try data.write(to: segFile(i), options: .atomic)
                            return (i, true)
                        } catch {
                            if Task.isCancelled { return (i, false) }
                        }
                    }
                    return (i, false)
                }
            }

            for _ in 0..<min(concurrencyLimit, total) { enqueue() }
            while let (idx, ok) = await group.next() {
                results[idx] = ok
                if ok { completedCount += 1 } else { failedCount += 1 }
                if completedCount % 5 == 0 || failedCount > 0 {
                    let doneNow = Int64(completedCount)
                    if doneNow - lastDone >= 5 || !ok {
                        lastDone = doneNow
                        var t = Database.shared.downloadTask(id: taskID) ?? task
                        t.downloadedSize = Int64(completedCount)
                        t.totalSize = Int64(total)
                        t.updatedAt = Date().timeIntervalSince1970
                        self.update(t, throttled: true)
                    }
                }
                if isCancelledOrPaused(taskID) || failedCount >= 3 {
                    // 取消组内剩余任务
                    group.cancelAll()
                    break
                }
                enqueue()
            }
        }

        if isCancelledOrPaused(taskID) {
            // 保留已下分片供断点续传，不标 error
            var t = Database.shared.downloadTask(id: taskID) ?? task
            t.downloadedSize = Int64(completedCount)
            t.totalSize = Int64(total)
            t.updatedAt = Date().timeIntervalSince1970
            update(t)
            markPaused(taskID: taskID)
            return
        }

        guard completedCount == total else {
            fail(taskID: taskID, error: "\(max(failedCount, 1)) 个分片下载失败（已保留已完成分片，点重试继续）")
            return
        }

        // 合并为单个 .ts
        let outPath = task.destPath
        FileManager.default.createFile(atPath: outPath, contents: nil)
        guard let outHandle = FileHandle(forWritingAtPath: outPath) else {
            fail(taskID: taskID, error: "无法创建输出文件")
            return
        }
        var bytes: Int64 = 0
        do {
            for i in 0..<total {
                if isCancelledOrPaused(taskID) {
                    try? outHandle.close()
                    markPaused(taskID: taskID)
                    return
                }
                let data = try Data(contentsOf: segFile(i))
                try outHandle.write(contentsOf: data)
                bytes += Int64(data.count)
            }
            try outHandle.close()
        } catch {
            try? outHandle.close()
            fail(taskID: taskID, error: "合并文件失败")
            return
        }

        try? fm.removeItem(at: tmpDir)
        var done = Database.shared.downloadTask(id: taskID) ?? task
        done.status = "done"
        done.downloadedSize = bytes
        done.totalSize = bytes
        done.updatedAt = Date().timeIntervalSince1970
        update(done)
        clearActive(taskID: taskID)
    }

    private func resolveSegments(from playlist: String, baseURL: URL, headers: [String: String], depth: Int) async -> [URL]? {
        guard depth < 3 else { return nil }
        let lines = playlist.components(separatedBy: CharacterSet.newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        // 检查加密：AES-128 片段拼出来不能直接播，明确报错而不是假装成功
        if lines.contains(where: { $0.hasPrefix("#EXT-X-KEY:") && !$0.contains("METHOD=NONE") }) {
            return nil
        }

        // 主清单：引用子 m3u8
        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }) {
            for line in lines where !line.hasPrefix("#") {
                guard let subURL = URL(string: line, relativeTo: baseURL)?.absoluteURL else { continue }
                guard let subText = await fetchText(url: subURL.absoluteString, headers: headers) else { continue }
                if let segs = await resolveSegments(from: subText, baseURL: subURL, headers: headers, depth: depth + 1),
                   !segs.isEmpty {
                    return segs
                }
            }
            return nil
        }

        var segments: [URL] = []
        for line in lines where !line.hasPrefix("#") {
            if let url = URL(string: line, relativeTo: baseURL)?.absoluteURL {
                segments.append(url)
            }
        }
        return segments
    }

    private func fetchText(url: String, headers: [String: String]) async -> String? {
        guard let request = makeRequest(urlString: url, headers: headers) else { return nil }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 0) else { return nil }
            return String(data: data, encoding: .utf8)
        } catch { return nil }
    }

    private func clearActive(taskID: String) {
        setActiveTask(nil, for: taskID)
    }

    private func fail(taskID: String, error: String) {
        if let current = Database.shared.downloadTask(id: taskID) {
            // 已被暂停或已完成的任务不覆盖状态
            guard current.status != "paused", current.status != "done" else {
                clearActive(taskID: taskID)
                return
            }
            var t = current
            t.status = "error"
            t.errorText = error
            t.updatedAt = Date().timeIntervalSince1970
            update(t)
        }
        clearActive(taskID: taskID)
    }
}

// MARK: - 流式整包下载器（下载到临时文件，避免整包 Data 占内存）

private final class StreamDownloadRunner: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = StreamDownloadRunner()

    private let lock = NSLock()
    private var contexts: [Int: Context] = [:]
    private var nextKey: Int = 1

    enum Result {
        case success(Int64)
        case cancelled
        case failure(String)
    }

    private final class Context {
        let dest: URL
        var continuation: CheckedContinuation<Result, Never>?
        let onProgress: (Int64, Int64) -> Void
        var session: URLSession?
        var copiedOK = false

        init(dest: URL, continuation: CheckedContinuation<Result, Never>, onProgress: @escaping (Int64, Int64) -> Void) {
            self.dest = dest
            self.continuation = continuation
            self.onProgress = onProgress
        }
    }

    func run(request: URLRequest,
             destination: URL,
             onProgress: @escaping (Int64, Int64) -> Void) async -> Result {
        let key = lock.withLock {
            let k = nextKey
            nextKey += 1
            return k
        }
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result, Never>) in
                let ctx = Context(dest: destination, continuation: continuation, onProgress: onProgress)
                let config = URLSessionConfiguration.default
                config.timeoutIntervalForResource = 7200
                let session = URLSession(configuration: config, delegate: self, delegateQueue: OperationQueue())
                let task = session.downloadTask(with: request)
                lock.withLock {
                    ctx.session = session
                    contexts[key] = ctx
                    // 用 taskDescription 存 key，避免 taskIdentifier 跨 session 冲突
                    task.taskDescription = "zflo-stream-\(key)"
                }
                task.resume()
                // 防止在 continuation 注册前就被取消导致漏取消
                if Task.isCancelled { cancel(key: key) }
            }
        }, onCancel: {
            self.cancel(key: key)
        })
    }

    private func cancel(key: Int) {
        lock.lock()
        let ctx = contexts[key]
        lock.unlock()
        if let session = ctx?.session {
            session.invalidateAndCancel()
        }
    }

    private func key(of task: URLSessionTask) -> Int? {
        guard let desc = task.taskDescription, desc.hasPrefix("zflo-stream-") else { return nil }
        return Int(desc.dropFirst("zflo-stream-".count))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let k = key(of: downloadTask) else { return }
        lock.lock()
        let ctx = contexts[k]
        lock.unlock()
        guard let ctx else { return }

        var ok = false
        do {
            try? FileManager.default.removeItem(at: ctx.dest)
            try FileManager.default.copyItem(at: location, to: ctx.dest)
            ok = true
        } catch {
            finish(key: k, result: .failure("保存临时文件失败"))
            return
        }
        if ok {
            lock.lock()
            ctx.copiedOK = true
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let k = key(of: downloadTask) else { return }
        lock.lock()
        let cb = contexts[k]?.onProgress
        lock.unlock()
        cb?(totalBytesWritten, max(0, totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let k = key(of: task) else { return }
        if let error {
            let code = (error as NSError).code
            finish(key: k, result: code == NSURLErrorCancelled ? .cancelled : .failure(error.localizedDescription))
            return
        }
        lock.lock()
        let ctx = contexts[k]
        let ok = ctx?.copiedOK ?? false
        lock.unlock()
        if ok {
            let size = Int64((try? FileManager.default.attributesOfItem(atPath: ctx!.dest.path)[.size] as? Int64) ?? 0)
            finish(key: k, result: .success(size))
        } else {
            finish(key: k, result: .failure("下载未完成"))
        }
    }

    private func finish(key: Int, result: Result) {
        lock.lock()
        let ctx = contexts.removeValue(forKey: key)
        lock.unlock()
        guard let ctx, let cont = ctx.continuation else { return }
        ctx.continuation = nil
        ctx.session?.finishTasksAndInvalidate()
        cont.resume(returning: result)
    }
}
