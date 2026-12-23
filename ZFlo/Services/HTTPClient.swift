import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 统一网络客户端：源抓取 / 订阅 / 网页解析 / 封面代理共用。
///
/// 支持在「源管理偏好」里配置 HTTP / SOCKS5 代理：iOS 端独立运行时，
/// 很多采集站与 GitHub raw 需要走代理才能访问。代理变更后会自动重建 session。
final class HTTPClient {
    static let shared = HTTPClient()

    static let defaultUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    static let desktopUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    struct Response {
        var data: Data
        var status: Int
        var headers: [String: String]
        var finalURL: URL?
    }

    enum HTTPError: Error, LocalizedError {
        case invalidURL(String)
        case status(Int)
        case notHTTP

        var errorDescription: String? {
            switch self {
            case .invalidURL(let url): return "无效地址：\(url)"
            case .status(let code): return "HTTP \(code)"
            case .notHTTP: return "响应不是 HTTP"
            }
        }
    }

    private let lock = NSLock()
    private var session: URLSession
    private var sessionKey: String = ""

    private init() {
        session = URLSession(configuration: .ephemeral)
        // 留空：第一次 currentSession() 一定会按当前代理配置重建，
        // 否则启动时已启用代理会被初始 session 绕过。
        sessionKey = ""
    }

    // MARK: - 代理配置

    private func proxyKey() -> String {
        let d = UserDefaults.standard
        guard d.bool(forKey: "zflo.sourceProxyEnabled") else { return "off" }
        let type = d.string(forKey: "zflo.sourceProxyType") ?? "http"
        let host = d.string(forKey: "zflo.sourceProxyHost") ?? ""
        let rawPort = d.integer(forKey: "zflo.sourceProxyPort")
        let port = rawPort > 0 ? rawPort : 7890
        let user = d.string(forKey: "zflo.sourceProxyUser") ?? ""
        let pass = d.string(forKey: "zflo.sourceProxyPass") ?? ""
        return "\(type)|\(host)|\(port)|\(user)|\(pass)"
    }

    private func proxyDictionary() -> [AnyHashable: Any]? {
        let d = UserDefaults.standard
        guard d.bool(forKey: "zflo.sourceProxyEnabled") else { return nil }
        let type = (d.string(forKey: "zflo.sourceProxyType") ?? "http").lowercased()
        let host = (d.string(forKey: "zflo.sourceProxyHost") ?? "").trimmingCharacters(in: .whitespaces)
        let rawPort = d.integer(forKey: "zflo.sourceProxyPort")
        let port = rawPort > 0 ? rawPort : 7890
        guard !host.isEmpty, port > 0, port <= 65535 else { return nil }
        let user = d.string(forKey: "zflo.sourceProxyUser") ?? ""
        let pass = d.string(forKey: "zflo.sourceProxyPass") ?? ""

        if type == "socks5" || type == "socks" {
            var dict: [AnyHashable: Any] = [
                "SOCKSEnable": 1,
                "SOCKSProxy": host,
                "SOCKSPort": port
            ]
            if !user.isEmpty { dict["SOCKSUser"] = user }
            if !pass.isEmpty { dict["SOCKSPassword"] = pass }
            return dict
        }

        var dict: [AnyHashable: Any] = [
            "HTTPEnable": 1,
            "HTTPProxy": host,
            "HTTPPort": port,
            "HTTPSEnable": 1,
            "HTTPSProxy": host,
            "HTTPSPort": port
        ]
        if !user.isEmpty {
            dict["HTTPProxyUsername"] = user
            dict["HTTPSProxyUsername"] = user
        }
        if !pass.isEmpty {
            dict["HTTPProxyPassword"] = pass
            dict["HTTPSProxyPassword"] = pass
        }
        return dict
    }

    private func currentSession() -> URLSession {
        let key = proxyKey()
        lock.lock()
        defer { lock.unlock() }
        if key != sessionKey {
            session.invalidateAndCancel()
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 90
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            if let proxy = proxyDictionary() {
                config.connectionProxyDictionary = proxy
            }
            session = URLSession(configuration: config)
            sessionKey = key
        }
        return session
    }

    // MARK: - 请求

    func request(url: String,
                 headers: [String: String] = [:],
                 timeout: TimeInterval = 8,
                 method: String = "GET",
                 body: Data? = nil,
                 userAgent: String? = nil,
                 referer: String? = nil) async throws -> Response {
        let raw = url.trimmingCharacters(in: .whitespacesAndNewlines)
        var parsed: URL?
        if let u = URL(string: raw) {
            parsed = u
        } else if let encoded = raw.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) {
            parsed = URL(string: encoded)
        }
        guard let target = parsed, target.scheme != nil else {
            throw HTTPError.invalidURL(url)
        }

        var req = URLRequest(url: target)
        req.httpMethod = method
        req.timeoutInterval = timeout

        let headerUA = headers.first { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame }?.value
        req.setValue(userAgent ?? headerUA ?? Self.desktopUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")

        let headerReferer = headers.first { $0.key.caseInsensitiveCompare("Referer") == .orderedSame }?.value
        if let referer, !referer.isEmpty {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        } else if let headerReferer, !headerReferer.isEmpty {
            req.setValue(headerReferer, forHTTPHeaderField: "Referer")
        }
        for (k, v) in headers {
            if k.caseInsensitiveCompare("User-Agent") == .orderedSame { continue }
            if k.caseInsensitiveCompare("Referer") == .orderedSame { continue }
            req.setValue(v, forHTTPHeaderField: k)
        }
        if let body {
            req.httpBody = body
            if req.value(forHTTPHeaderField: "Content-Type") == nil {
                req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            }
        }

        let (data, response) = try await currentSession().data(for: req)
        guard let http = response as? HTTPURLResponse else { throw HTTPError.notHTTP }
        var responseHeaders: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let key = k as? String, let value = v as? String {
                responseHeaders[key] = value
            }
        }
        return Response(data: data, status: http.statusCode, headers: responseHeaders, finalURL: http.url)
    }

    /// 拉取文本：非 2xx 显式失败（防止把 403/404 防护页当源内容解析）
    func text(url: String,
              headers: [String: String] = [:],
              timeout: TimeInterval = 8,
              referer: String? = nil) async throws -> String {
        let resp = try await request(url: url, headers: headers, timeout: timeout, referer: referer)
        guard (200..<300).contains(resp.status) else { throw HTTPError.status(resp.status) }
        return SourceParser.decodeText(resp.data)
    }

    /// 代理连通性测试：返回（是否成功、耗时毫秒、出口 IP、错误）
    func testProxy(timeout: TimeInterval = 8) async -> (ok: Bool, latencyMs: Int, ip: String?, error: String?) {
        let started = Date()
        do {
            let resp = try await request(url: "https://api.ipify.org?format=json", timeout: timeout)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            guard (200..<300).contains(resp.status) else {
                return (false, ms, nil, "HTTP \(resp.status)")
            }
            let text = String(data: resp.data, encoding: .utf8) ?? ""
            let ip = SourceParser.regexFirst(#""ip"\s*:\s*"([^"]+)""#, in: text)
            return (true, ms, ip, nil)
        } catch {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            return (false, ms, nil, error.localizedDescription)
        }
    }
}

extension SourceParser {
    /// 正则取第一个捕获组（HTTPClient 测试代理用）
    static func regexFirst(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }
}
