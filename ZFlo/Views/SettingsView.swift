import SwiftUI
import UIKit

/// 设置页：解析链接 / 源管理偏好 / 媒体库管理 / 关于
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var parseURL = ""
    @State private var showingParser = false
    @State private var showingSourcePrefs = false
    @State private var showingDownloads = false
    @State private var mediaCount = 0
    @State private var storageUsed = ""

    @AppStorage("zflo.sourceConcurrency") private var sourceConcurrency = 4
    @AppStorage("zflo.sourceCacheEnabled") private var sourceCacheEnabled = true
    @AppStorage("zflo.sourceCacheTtl") private var sourceCacheTtl = 30

    var body: some View {
        NavigationStack {
            Form {
                Section("联网解析") {
                    TextField("粘贴视频页链接（B站/腾讯/Abyss…）", text: $parseURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        showingParser = true
                    } label: {
                        HStack {
                            Text("解析并播放")
                            Spacer()
                            Image(systemName: "arrow.up.right.square")
                                .foregroundColor(.textSecondary)
                        }
                    }
                    .disabled(parseURL.trimmingCharacters(in: .whitespaces).isEmpty)
                    Text("解析成功后可直接选择线路播放；解析失败会显示具体原因。")
                        .font(.caption)
                        .foregroundColor(.textSecondary)
                }

                Section("源管理") {
                    Button {
                        showingSourcePrefs = true
                    } label: {
                        HStack {
                            Label("源管理偏好", systemImage: "gearshape.2")
                            Spacer()
                            Text("并发 \(sourceConcurrency) · 缓存 \(sourceCacheEnabled ? "开" : "关")")
                                .font(.caption)
                                .foregroundColor(.textSecondary)
                        }
                    }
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
                    Button {
                        showingDownloads = true
                    } label: {
                        HStack {
                            Label("下载任务", systemImage: "arrow.down.circle")
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundColor(.textTertiary)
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
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .sheet(isPresented: $showingParser) {
            ParserResultView(url: parseURL.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        .sheet(isPresented: $showingSourcePrefs) {
            SourcePreferencesView()
        }
        .sheet(isPresented: $showingDownloads) {
            DownloadsView()
        }
        .onAppear(perform: reloadStats)
    }

    private func reloadStats() {
        Task.detached(priority: .userInitiated) {
            let count = Database.shared.allVideos().filter { !$0.isSource }.count
            // 目录占用统计会遍历整个文件系统，绝不能放主线程
            let size = FileSystem.directorySize(FileSystem.mediaDir)
            let text = Formatters.size(size)
            await MainActor.run {
                mediaCount = count
                storageUsed = text
            }
        }
    }
}

/// 解析结果弹窗：选择线路播放
struct ParserResultView: View {
    let url: String

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var appState: AppState
    @State private var videos: [VideoExtractorService.ExtractedVideo] = []
    @State private var error: String?
    @State private var loading = true

    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    VStack(spacing: 14) {
                        ProgressView()
                            .scaleEffect(1.3)
                        Text("正在解析页面…")
                            .font(.callout)
                            .foregroundColor(.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error {
                    EmptyStateView(icon: "exclamationmark.triangle",
                                   title: "解析失败",
                                   subtitle: error,
                                   actionTitle: "重试") {
                        Task { await parse() }
                    }
                } else if videos.isEmpty {
                    EmptyStateView(icon: "magnifyingglass",
                                   title: "没有找到可播放的视频流",
                                   subtitle: "页面可能需要登录、使用了加密播放器，或解析规则尚未覆盖")
                } else {
                    List(videos, id: \.url) { video in
                        Button {
                            play(video)
                        } label: {
                            HStack {
                                Image(systemName: icon(for: video.type))
                                    .foregroundColor(Color.accent)
                                    .frame(width: 26)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(video.quality ?? video.type.uppercased())
                                        .font(.subheadline)
                                    Text(video.url)
                                        .font(.caption2)
                                        .foregroundColor(.textSecondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: "play.circle.fill")
                                    .foregroundColor(Color.accent)
                            }
                        }
                        .contextMenu {
                            Button {
                                UIPasteboard.general.string = video.url
                            } label: {
                                Label("复制地址", systemImage: "doc.on.doc")
                            }
                            if let link = URL(string: video.url) {
                                Link(destination: link) {
                                    Label("在 Safari 打开", systemImage: "safari")
                                }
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
            .task {
                if videos.isEmpty, error == nil { await parse() }
            }
        }
    }

    private func parse() async {
        await MainActor.run {
            loading = true
            error = nil
            videos = []
        }
        let info = await VideoExtractorService.shared.extractFromUrl(url)
        await MainActor.run {
            loading = false
            if info.videos.isEmpty {
                error = "没有找到可播放的视频流。可能原因：页面需要登录、使用了加密播放器、或该站点尚未支持。"
            } else {
                videos = info.videos
            }
        }
    }

    private func play(_ video: VideoExtractorService.ExtractedVideo) {
        let kind = SourceParser.inferMediaUrlKind(video.url)
        let vf = VideoFile(
            id: "parse:\(video.url)",
            name: video.quality ?? "解析结果",
            path: video.url,
            size: 0,
            `extension`: kind.ext,
            folderPath: "解析",
            sourceId: "parse",
            sourceName: "解析播放",
            sourceType: "vod",
            networkUrl: video.url,
            isHls: video.type == "hls" || kind.isHls,
            isDash: video.type == "dash" || kind.isDash,
            referer: video.headers["Referer"],
            userAgent: video.headers["User-Agent"],
            createdAt: Date().timeIntervalSince1970
        )
        // 统一走全局播放器会话：收起为 mini 后仍在底部 mini 条继续播放
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            appState.play(video: vf, queue: [vf])
        }
    }

    private func icon(for type: String) -> String {
        switch type {
        case "hls": return "hls"
        case "dash": return "square.stack.3d.up"
        default: return "play.rectangle"
        }
    }
}
