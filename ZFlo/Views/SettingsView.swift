import SwiftUI
import UIKit
import Combine

/// 设置页：解析链接 / 源管理偏好 / 媒体库管理 / 关于
struct SettingsView: View {
    @State private var parseURL = ""
    @State private var parsing = false
    @State private var parseResult: [VideoExtractorService.ExtractedVideo] = []
    @State private var parseError: String?
    @State private var showingParser = false
    @State private var mediaCount = 0
    @State private var storageUsed = ""

    // 源管理偏好（持久化）
    @AppStorage("zflo.sourceConcurrency") private var sourceConcurrency = 4
    @AppStorage("zflo.sourceCacheEnabled") private var sourceCacheEnabled = true
    @AppStorage("zflo.sourceCacheTtl") private var sourceCacheTtl = 30

    var body: some View {
        NavigationStack {
            Form {
                Section("联网解析") {
                    TextField("粘贴视频页链接（B站/腾讯/Abyss…）", text: $parseURL)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                    Button {
                        showingParser = true
                    } label: {
                        HStack {
                            Text("解析并播放")
                            Spacer()
                            if parsing { ProgressView() }
                        }
                    }
                    .disabled(parseURL.isEmpty || parsing)
                }

                Section("源管理") {
                    Picker("并发请求数", selection: $sourceConcurrency) {
                        ForEach([2, 3, 4, 5, 6, 8], id: \.self) { Text("\($0)").tag($0) }
                    }
                    Toggle("启用源缓存", isOn: $sourceCacheEnabled)
                    Picker("缓存有效期", selection: $sourceCacheTtl) {
                        Text("5 分钟").tag(5)
                        Text("15 分钟").tag(15)
                        Text("30 分钟").tag(30)
                        Text("1 小时").tag(60)
                        Text("6 小时").tag(360)
                        Text("24 小时").tag(1440)
                    }
                    .disabled(!sourceCacheEnabled)
                }

                Section("媒体库") {
                    LabeledContent("视频数量", value: "\(mediaCount)")
                    LabeledContent("已用空间", value: storageUsed)
                    Button("重新扫描") {
                        Task.detached {
                            VideoLibraryService.shared.syncLibrary()
                            await MainActor.run { reloadStats() }
                        }
                    }
                }

                Section("关于") {
                    LabeledContent("版本", value: "1.0.0")
                    LabeledContent("格式支持", value: "MKV/AVI/FLV/RMVB/WEBM/TS + HLS")
                    Text("播放内核 VLCKit · 数据库 GRDB · 独立运行不依赖电脑")
                        .font(.caption)
                        .foregroundColor(.textSecondary)
                }
            }
            .navigationTitle("设置")
        }
        .sheet(isPresented: $showingParser) {
            ParserResultView(url: parseURL, videos: parseResult, error: parseError)
        }
        .onAppear {
            reloadStats()
        }
    }

    private func reloadStats() {
        mediaCount = Database.shared.allVideos().filter { !$0.isSource }.count
        let dir = FileSystem.mediaDir
        let size = (try? FileManager.default.attributesOfItem(atPath: dir.path)[.size] as? Int64) ?? 0
        storageUsed = Formatters.size(size)
    }
}

/// 解析结果弹窗：选择线路播放
struct ParserResultView: View {
    let url: String
    @State var videos: [VideoExtractorService.ExtractedVideo] = []
    @State var error: String?
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let error {
                    EmptyStateView(icon: "exclamationmark.triangle", title: "解析失败", subtitle: error)
                } else if videos.isEmpty {
                    EmptyStateView(icon: "magnifyingglass", title: "正在解析…", subtitle: "抓取页面中的可播放地址")
                } else {
                    List(videos, id: \.url) { video in
                        Button {
                            play(video)
                        } label: {
                            HStack {
                                Image(systemName: icon(for: video.type))
                                    .foregroundColor(Color.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(video.quality ?? video.type.uppercased())
                                        .font(.subheadline)
                                    Text(video.url)
                                        .font(.caption2)
                                        .foregroundColor(.textSecondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("解析结果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                if videos.isEmpty, error == nil {
                    parse()
                }
            }
        }
    }

    private func parse() {
        Task {
            let info = await VideoExtractorService.shared.extractFromUrl(url)
            await MainActor.run {
                if info.videos.isEmpty {
                    error = "没有找到可播放的视频流"
                } else {
                    videos = info.videos
                }
            }
        }
    }

    private func play(_ video: VideoExtractorService.ExtractedVideo) {
        // 构造源视频条目播放
        let source = SourceItem(
            id: "parse",
            name: "解析播放",
            type: "vod",
            url: url,
            group: "",
            createdAt: Date().timeIntervalSince1970,
            updatedAt: Date().timeIntervalSince1970
        )
        let vf = VideoFile(
            id: "parse:\(video.url)",
            name: video.quality ?? "解析结果",
            path: video.url,
            size: 0,
            `extension`: video.url.split(separator: "?").first.map { String($0).hasSuffix(".mp4") ? ".mp4" : ".m3u8" } ?? ".mp4",
            folderPath: "解析",
            sourceId: "parse",
            sourceName: "解析播放",
            sourceType: "vod",
            networkUrl: video.url,
            isHls: video.type == "hls",
            isDash: video.type == "dash",
            referer: video.headers["Referer"]
        )
        let presentation = PlayerPresentation(video: vf, queue: [vf])
        appState.player = presentation
        dismiss()
    }

    private func icon(for type: String) -> String {
        switch type {
        case "hls": return "hls"
        case "dash": return "square.stack.3d.up"
        default: return "play.rectangle"
        }
    }
}

extension Notification.Name {
    static let zfloPlayRequest = Notification.Name("zfloPlayRequest")
}

extension NotificationCenter {
    /// RootView 监听播放请求
    static func observePlayRequests(using appState: AppState) -> AnyCancellable {
        NotificationCenter.default.publisher(for: .zfloPlayRequest)
            .sink { note in
                if let presentation = note.object as? PlayerPresentation {
                    appState.player = presentation
                }
            }
    }
}
