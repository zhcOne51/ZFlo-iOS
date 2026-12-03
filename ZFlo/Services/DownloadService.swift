import Foundation
import GRDB

/// 下载服务：直链分片 + HLS 分段下载 + 断点续传
/// 对标 desktop downloader（MultiSegmentDownloader / HlsParallelDownloader / DownloadResumer）
final class DownloadService: NSObject, ObservableObject {
    static let shared = DownloadService()

    @Published var tasks: [DownloadTask] = []

    private var activeTasks: [String: Task<Void, Never>] = [:]
    private let concurrencyLimit = 4

    private override init() {
        super.init()
        tasks = (try? Database.shared.dbQueue.read { db in try DownloadTask.fetchAll(db) }) ?? []
    }

    // MARK: - 任务管理

    func addDirect(url: String, name: String, referer: String?, headers: [String: String]? = nil) {
        let dest = FileSystem.downloadsDir.appendingPathComponent(sanitize(name))
        let task = DownloadTask(
            id: UUID().uuidString,
            name: name,
            url: url,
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
        let dest = FileSystem.downloadsDir.appendingPathComponent(sanitize(name))
        let task = DownloadTask(
            id: UUID().uuidString,
            name: name,
            url: url,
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
        guard activeTasks[taskID] == nil,
              let task = tasks.first(where: { $0.id == taskID }) else { return }
        var t = task
        t.status = "running"
        update(t)

        let job = Task { [weak self] in
            guard let self else { return }
            if t.kind == "hls" {
                await self.downloadHLS(taskID: taskID)
            } else {
                await self.downloadDirect(taskID: taskID)
            }
        }
        activeTasks[taskID] = job
    }

    func pause(taskID: String) {
        activeTasks[taskID]?.cancel()
        activeTasks[taskID] = nil
        if var t = tasks.first(where: { $0.id == taskID }) {
            t.status = "paused"
            update(t)
        }
    }

    func remove(taskID: String) {
        activeTasks[taskID]?.cancel()
        activeTasks[taskID] = nil
        if let t = tasks.first(where: { $0.id == taskID }) {
            try? FileManager.default.removeItem(atPath: t.destPath)
        }
        try? Database.shared.dbQueue.write { db in
            try DownloadTask.filter(Column("id") == taskID).deleteAll(db)
        }
        reload()
    }

    private func update(_ task: DownloadTask) {
        try? Database.shared.dbQueue.write { db in try task.upsert(db) }
        reload()
    }

    private func sanitize(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|")
        var n = name.components(separatedBy: invalid).joined(separator: "_")
        if n.isEmpty { n = "video" }
        if !n.contains(".") { n += ".mp4" }
        return n
    }

    // MARK: - 直链分片下载（Range 并发，断点续传）

    private func downloadDirect(taskID: String) async {
        guard var task = tasks.first(where: { $0.id == taskID }) else { return }
        var headers = task.headers
        if let referer = task.referer { headers["Referer"] = referer }

        // 探测总大小 + Range 支持
        var request = URLRequest(url: URL(string: task.url)!)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse {
                let total = http.value(forHTTPHeaderField: "Content-Range")
                    .flatMap { $0.split(separator: "/").last.map(String.init) }
                    .flatMap { Int64($0) }
                task.totalSize = total ?? 0
                update(task)
            }
        } catch {
            fail(taskID: taskID, error: "无法探测文件大小")
            return
        }

        let fm = FileManager.default
        if !fm.fileExists(atPath: task.destPath) {
            fm.createFile(atPath: task.destPath, contents: nil)
        }
        guard let handle = FileHandle(forWritingAtPath: task.destPath) else {
            fail(taskID: taskID, error: "无法创建文件")
            return
        }

        let total = task.totalSize
        if total <= 0 {
            // 不支持 Range：单线程整包下载
            await downloadWhole(taskID: taskID, task: task, headers: headers)
            return
        }

        // 从磁盘实际大小恢复
        let existing = (try? fm.attributesOfItem(atPath: task.destPath)[.size] as? Int64) ?? 0
        let chunkSize: Int64 = 1_048_576 // 1MB 分片
        var offset = existing
        let end = total

        var completed = false
        while offset < end && !Task.isCancelled {
            let chunkEnd = min(offset + chunkSize, end)
            let range = "bytes=\(offset)-\(chunkEnd - 1)"
            var req = URLRequest(url: URL(string: task.url)!)
            req.setValue(range, forHTTPHeaderField: "Range")
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                let httpResp = response as? HTTPURLResponse
                guard let httpResp, (200...299).contains(httpResp.statusCode) || httpResp.statusCode == 206 else {
                    fail(taskID: taskID, error: "HTTP \(httpResp?.statusCode ?? 0)")
                    return
                }
                try handle.seek(toOffset: UInt64(offset))
                try handle.write(contentsOf: data)
                offset += Int64(data.count)

                var t = task
                t.downloadedSize = offset
                t.updatedAt = Date().timeIntervalSince1970
                update(t)
            } catch {
                if Task.isCancelled {
                    var t = task
                    t.status = "paused"
                    update(t)
                    return
                }
                fail(taskID: taskID, error: error.localizedDescription)
                return
            }
        }
        try? handle.close()
        completed = offset >= end
        if completed {
            var t = task
            t.status = "done"
            t.downloadedSize = end
            t.updatedAt = Date().timeIntervalSince1970
            update(t)
        }
        clearActive(taskID: taskID)
    }

    private func clearActive(taskID: String) {
        if Thread.isMainThread {
            activeTasks[taskID] = nil
        } else {
            DispatchQueue.main.async { [weak self] in self?.activeTasks[taskID] = nil }
        }
    }

    private func downloadWhole(taskID: String, task: DownloadTask, headers: [String: String]) async {
        var request = URLRequest(url: URL(string: task.url)!)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                fail(taskID: taskID, error: "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
                return
            }
            try data.write(to: URL(fileURLWithPath: task.destPath))
            var t = task
            t.status = "done"
            t.downloadedSize = Int64(data.count)
            t.totalSize = Int64(data.count)
            t.updatedAt = Date().timeIntervalSince1970
            update(t)
        } catch {
            fail(taskID: taskID, error: error.localizedDescription)
        }
        clearActive(taskID: taskID)
    }

    // MARK: - HLS 下载（拉 m3u8 → 并发分段 → 合并）

    private func downloadHLS(taskID: String) async {
        guard var task = tasks.first(where: { $0.id == taskID }) else { return }
        let baseURL = URL(string: task.url)!

        // 1. 拉主 m3u8
        var headers = task.headers
        if let referer = task.referer { headers["Referer"] = referer }
        guard let playlist = await fetchText(url: task.url, headers: headers),
              !playlist.isEmpty else {
            fail(taskID: taskID, error: "无法获取 m3u8 清单")
            return
        }

        // 2. 解析分段（支持主清单直接列段 / 引用子清单）
        let segments = parseSegments(from: playlist, baseURL: baseURL)
        guard !segments.isEmpty else {
            fail(taskID: taskID, error: "清单中没有分片")
            return
        }

        // 3. 并发下载分段到临时目录（信号量限 4 并发）
        let tmpDir = FileSystem.downloadsDir.appendingPathComponent("\(task.id)-segs")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        var failures = 0
        let semaphore = DispatchSemaphore(value: concurrencyLimit)

        await withTaskGroup(of: Bool.self) { group in
            for (i, seg) in segments.enumerated() {
                group.addTask {
                    semaphore.wait()
                    defer { semaphore.signal() }
                    var req = URLRequest(url: seg)
                    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
                    do {
                        let (data, _) = try await URLSession.shared.data(for: req)
                        try data.write(to: tmpDir.appendingPathComponent("\(i).ts"))
                        return true
                    } catch {
                        return false
                    }
                }
            }
            for await success in group where !success {
                failures += 1
            }
        }
        guard failures == 0 else {
            fail(taskID: taskID, error: "\(failures) 个分片下载失败")
            try? FileManager.default.removeItem(at: tmpDir)
            return
        }

        // 4. 顺序合并为单个 .ts 文件
        let outPath = task.destPath
        let mergedURL = URL(fileURLWithPath: outPath)
        FileManager.default.createFile(atPath: outPath, contents: nil)
        guard let outHandle = FileHandle(forWritingAtPath: outPath) else {
            fail(taskID: taskID, error: "无法创建输出文件")
            return
        }
        var total: Int64 = 0
        for i in 0..<segments.count {
            let segPath = tmpDir.appendingPathComponent("\(i).ts")
            if let data = try? Data(contentsOf: segPath) {
                try? outHandle.write(contentsOf: data)
                total += Int64(data.count)
            }
        }
        try? outHandle.close()
        try? FileManager.default.removeItem(at: tmpDir)

        task = Database.shared.downloadTask(id: taskID) ?? task
        task.status = "done"
        task.downloadedSize = total
        task.totalSize = total
        task.updatedAt = Date().timeIntervalSince1970
        update(task)
        clearActive(taskID: taskID)
    }

    /// 解析 m3u8 分片 URL（对齐 FfmpegHlsDownloader / HlsSegmentDownloader）
    private func parseSegments(from playlist: String, baseURL: URL) -> [URL] {
        let lines = playlist.components(separatedBy: CharacterSet.newlines)
        var segments: [URL] = []
        var seen = Set<String>()

        // 先看是否引用子清单（VOD 多码率）
        var masterPlaylist = false
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF") || line.hasPrefix("#EXT-X-MEDIA") {
                masterPlaylist = true
                break
            }
        }
        if masterPlaylist {
            // 取第一个子清单递归
            for line in lines where !line.hasPrefix("#") && !line.isEmpty {
                if let subURL = URL(string: line, relativeTo: baseURL)?.absoluteURL {
                    if let subText = fetchTextSync(url: subURL.absoluteString, headers: [:]),
                       let subSegments = parseSegmentsSync(from: subText, baseURL: subURL) {
                        segments = subSegments
                        break
                    }
                }
            }
            return segments
        }

        for line in lines where !line.hasPrefix("#") && !line.isEmpty {
            if let url = URL(string: line, relativeTo: baseURL)?.absoluteURL {
                let key = url.absoluteString
                if !seen.contains(key) {
                    seen.insert(key)
                    segments.append(url)
                }
            }
        }
        return segments
    }

    private func parseSegmentsSync(from playlist: String, baseURL: URL) -> [URL]? {
        var segments: [URL] = []
        for line in playlist.components(separatedBy: CharacterSet.newlines) where !line.hasPrefix("#") && !line.isEmpty {
            if let url = URL(string: line, relativeTo: baseURL)?.absoluteURL {
                segments.append(url)
            }
        }
        return segments.isEmpty ? nil : segments
    }

    private func fetchText(url: String, headers: [String: String]) async -> String? {
        guard let u = URL(string: url) else { return nil }
        var request = URLRequest(url: u)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            return String(data: data, encoding: .utf8)
        } catch { return nil }
    }

    private func fetchTextSync(url: String, headers: [String: String]) -> String? {
        let semaphore = DispatchSemaphore(value: 0)
        var result: String?
        var request = URLRequest(url: URL(string: url)!)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        URLSession.shared.dataTask(with: request) { data, _, _ in
            if let data { result = String(data: data, encoding: .utf8) }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 20)
        return result
    }

    private func fail(taskID: String, error: String) {
        if var t = tasks.first(where: { $0.id == taskID }) {
            t.status = "error"
            t.errorText = error
            update(t)
        }
        clearActive(taskID: taskID)
    }
}
