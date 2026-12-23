import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Combine

/// 媒体库主页（本地视频）：最近 / 全部 / 文件夹
/// 片源已独立成底部「片源」Tab，这里不再重复展示片源页。
/// 搜索入口统一放到 RootView 右下角独立按钮，不在本页工具栏重复。
struct LibraryView: View {
    @EnvironmentObject var appState: AppState
    @State private var videos: [VideoFile] = []
    @State private var recentVideos: [VideoFile] = []
    @State private var folderRoots: [LibraryFolder] = []
    @State private var loading = true
    @State private var segment: LibrarySegment = .recent
    @State private var sort: LibrarySort = .name
    @State private var showingImport = false
    @State private var showingFolderImport = false
    @State private var errorText: String?
    @State private var sourceReloadWork: DispatchWorkItem?
    @State private var showingStats = false

    enum LibrarySegment: String, CaseIterable {
        case recent = "最近"
        case all = "全部"
        case folders = "文件夹"
    }

    enum LibrarySort: String, CaseIterable {
        case name = "名称"
        case date = "添加时间"
        case duration = "时长"
        case size = "大小"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // 子 Tab 行（对齐 .vh-home-tabs）
                HStack {
                    Picker("", selection: $segment) {
                        ForEach(LibrarySegment.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 6)

                content
            }
            .background(Color.background.ignoresSafeArea())
            .navigationTitle("媒体库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingStats = true
                    } label: {
                        Image(systemName: "chart.bar.fill")
                    }
                    .accessibilityLabel("统计")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        if segment == .all {
                            Menu {
                                Picker("排序", selection: $sort) {
                                    ForEach(LibrarySort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                                }
                            } label: {
                                Label(sort.rawValue, systemImage: "arrow.up.arrow.down")
                                    .font(.caption)
                            }
                        }
                        Menu {
                            Button {
                                showingImport = true
                            } label: {
                                Label("导入视频文件", systemImage: "film")
                            }
                            Button {
                                showingFolderImport = true
                            } label: {
                                Label("导入文件夹", systemImage: "folder.badge.plus")
                            }
                        } label: {
                            Image(systemName: "plus")
                        }
                    }
                }
            }
        }
        .fileImporter(isPresented: $showingImport,
                      allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie, .data],
                      allowsMultipleSelection: true) { result in
            handleFileImport(result)
        }
        .fileImporter(isPresented: $showingFolderImport,
                      allowedContentTypes: [.folder],
                      allowsMultipleSelection: true) { result in
            handleFolderImport(result)
        }
        .alert("导入失败", isPresented: Binding(
            get: { errorText != nil },
            set: { if !$0 { errorText = nil } }
        )) {
            Button("好", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
        .onAppear(perform: reload)
        .onChange(of: appState.currentTab) { _, tab in
            if tab == .library { refreshVideosOnly() }
        }
        .onChange(of: appState.isPlayerPresented) { _, presented in
            if !presented { refreshVideosOnly() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .zfloPlaybackDidClose)) { _ in
            DispatchQueue.main.async { refreshVideosOnly() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .zfloSourceDidUpdate)) { _ in
            // 后台源刷新只重读视频表，不重复全库扫描（最近播放里的源视频名称/封面需要更新）
            // 批量刷新会连续发通知，防抖成一次
            sourceReloadWork?.cancel()
            let work = DispatchWorkItem {
                DispatchQueue.main.async { refreshVideosOnly() }
            }
            sourceReloadWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
        .fullScreenCover(isPresented: $showingStats) {
            StatsView(onClose: { showingStats = false })
                .environmentObject(appState)
        }
    }

    @ViewBuilder
    private var content: some View {
        // 只在首次还没有数据时显示骨架屏；切 Tab 回来重扫时保留现有列表和滚动位置
        if loading && videos.isEmpty {
            ScrollView { SkeletonGrid() }
        } else {
            // 三个子页全部常驻，用 opacity 切换：切换 tab 不销毁 ScrollView，
            // 滚动位置/已加载内容都保留（切走再切回来还是原来的画面）
            ZStack {
                recentPage.opacity(segment == .recent ? 1 : 0)
                    .allowsHitTesting(segment == .recent)
                allPage.opacity(segment == .all ? 1 : 0)
                    .allowsHitTesting(segment == .all)
                folderList.opacity(segment == .folders ? 1 : 0)
                    .allowsHitTesting(segment == .folders)
            }
        }
    }

    // MARK: - 最近（继续观看 + 最近播放网格）

    @ViewBuilder
    private var recentPage: some View {
        if recentVideos.isEmpty {
            EmptyStateView(icon: "clock",
                           title: "还没有播放记录",
                           subtitle: "播放过的视频会出现在这里",
                           actionTitle: "去看全部视频") {
                segment = .all
            }
        } else {
            GeometryReader { geo in
                ScrollView {
                    if !continueVideos.isEmpty {
                        // 继续观看横滑区（对齐 .vh-section / .vh-continue-scroll）
                        HStack(spacing: 8) {
                            Text("继续观看")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(.textPrimary)
                            Text("\(continueVideos.count) 个")
                                .font(.system(size: 13))
                                .foregroundColor(.textTertiary)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 4)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(continueVideos, id: \.id) { video in
                                    ContinueCard(video: video) { play(video) }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                        }
                    }

                    VideoGridContent(videos: recentVideos,
                                     width: geo.size.width,
                                     onPlay: play)
                }
                .refreshable { await refreshLibrary() }
            }
        }
    }

    // MARK: - 全部（本地视频网格）

    @ViewBuilder
    private var allPage: some View {
        if localVideos.isEmpty {
            EmptyStateView(icon: "film.stack",
                           title: "媒体库是空的",
                           subtitle: "从 Files 导入视频，或添加文件夹",
                           actionTitle: "导入视频") { showingImport = true }
        } else {
            VideoGrid(videos: localVideos,
                      onPlay: play,
                      onRefresh: { await refreshLibrary() })
        }
    }

    // MARK: - 文件夹

    private var folderList: some View {
        List {
            if !folderRoots.isEmpty {
                Section("已授权文件夹") {
                    ForEach(folderRoots) { folder in
                        NavigationLink {
                            FolderDetailView(path: folder.path,
                                             name: folder.name,
                                             folderID: folder.id,
                                             roots: libraryRoots)
                        } label: {
                            folderRow(icon: "folder.fill", name: folder.name,
                                      count: videos.filter { !$0.isSource && ($0.folderPath == folder.path || $0.folderPath.hasPrefix(folder.path + "/")) }.count)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                VideoLibraryService.shared.removeFolder(id: folder.id)
                                reload()
                            } label: {
                                Label("移除", systemImage: "folder.badge.minus")
                            }
                        }
                    }
                }
            }

            // 沙盒 Media 目录（导入的视频文件）：始终显示，避免用户以为导入没生效
            Section("应用内") {
                NavigationLink {
                    FolderDetailView(path: FileSystem.mediaDir.path,
                                     name: "已导入",
                                     folderID: nil,
                                     roots: libraryRoots)
                } label: {
                    folderRow(icon: "internaldrive.fill", name: "已导入",
                              count: videos.filter { !$0.isSource && $0.path.hasPrefix(FileSystem.mediaDir.path + "/") }.count)
                }
            }

            Section {
                Button {
                    showingFolderImport = true
                } label: {
                    Label("添加文件夹", systemImage: "folder.badge.plus")
                }
                if folderRoots.isEmpty {
                    Text("从 Files 选择整个视频文件夹，应用会记住访问权限；也可以直接导入视频文件。")
                        .font(.caption)
                        .foregroundColor(.textSecondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Color.background)
    }

    private func folderRow(icon: String, name: String, count: Int) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundColor(Color.accent)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.subheadline.weight(.medium))
                Text("\(count) 个视频")
                    .font(.caption2)
                    .foregroundColor(.textSecondary)
            }
            Spacer()
        }
    }

    // MARK: - 数据

    private var localVideos: [VideoFile] {
        let list = videos.filter { !$0.isSource }
        switch sort {
        case .name:
            return list.sorted { NaturalCompare.compare($0.name, $1.name) < 0 }
        case .date:
            return list.sorted { ($0.createdAt ?? 0) > ($1.createdAt ?? 0) }
        case .duration:
            return list.sorted { ($0.duration ?? 0) > ($1.duration ?? 0) }
        case .size:
            return list.sorted { $0.size > $1.size }
        }
    }

    /// 最近播放：读 positions 表并在已加载的视频表里回查（只读一次，缓存到 State）
    private func loadRecentVideos(from source: [VideoFile]? = nil) -> [VideoFile] {
        let all = source ?? videos
        var localByPath: [String: VideoFile] = [:]
        var sourceByURL: [String: VideoFile] = [:]
        for v in all {
            if v.isSource {
                if let url = v.networkUrl, sourceByURL[url] == nil { sourceByURL[url] = v }
            } else if localByPath[v.path] == nil {
                localByPath[v.path] = v
            }
        }
        let positions = Database.shared.allPositions().filter { $0.position > 10 }
        return positions
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(50)
            .compactMap { pos -> VideoFile? in
                if pos.isSource, let url = pos.networkUrl {
                    if let found = sourceByURL[url] { return found }
                    // 在线搜索结果不落库：从 positions 还原可播放条目，最近/继续观看仍能显示
                    return VideoFile(
                        id: pos.videoKey,
                        name: pos.name,
                        path: pos.videoKey,
                        size: 0,
                        extension: "",
                        folderPath: "在线播放",
                        thumbnail: pos.thumbnail,
                        sourceId: "online",
                        sourceName: "在线搜索",
                        sourceType: "vod",
                        networkUrl: url,
                        referer: pos.referer,
                        createdAt: pos.updatedAt,
                        lastPosition: pos.position,
                        duration: pos.duration
                    )
                }
                return localByPath[pos.networkUrl ?? pos.videoKey]
            }
    }

    /// 继续观看：与桌面端 continueWatching.ts 同口径：>10s、未看完，取前 5
    private var continueVideos: [VideoFile] {
        recentVideos.filter { video in
            guard let pos = video.lastPosition, let dur = video.duration else { return false }
            return pos > 10 && dur > 0 && pos < dur - 5
        }.prefix(5).map { $0 }
    }

    private var libraryRoots: [String] {
        [FileSystem.mediaDir.path] + folderRoots.map(\.path)
    }

    private func reload() {
        loading = true
        Task.detached(priority: .userInitiated) {
            VideoLibraryService.shared.syncLibrary()
            let all = Database.shared.allVideos()
            let recent = LibraryView.computeRecentVideos(from: all)
            let folders = FileSystem.loadFolders()
            DispatchQueue.main.async {
                self.videos = all
                self.recentVideos = recent
                self.folderRoots = folders
                self.loading = false
                // 有本地视频但没有播放记录时，默认展示「全部」，避免首屏一直停在空的「最近」
                if self.segment == .recent, self.recentVideos.isEmpty,
                   all.contains(where: { !$0.isSource }) {
                    self.segment = .all
                }
            }
        }
    }

    private func refreshVideosOnly() {
        // 后台读全表与最近播放记录（allPositions），避免播放器关闭/源更新时主线程查库卡顿
        Task.detached(priority: .userInitiated) {
            let all = Database.shared.allVideos()
            let recent = LibraryView.computeRecentVideos(from: all)
            await MainActor.run {
                self.videos = all
                self.recentVideos = recent
            }
        }
    }

    private nonisolated static func computeRecentVideos(from all: [VideoFile]) -> [VideoFile] {
        var localByPath: [String: VideoFile] = [:]
        var sourceByURL: [String: VideoFile] = [:]
        for v in all {
            if v.isSource {
                if let url = v.networkUrl, sourceByURL[url] == nil { sourceByURL[url] = v }
            } else if localByPath[v.path] == nil {
                localByPath[v.path] = v
            }
        }
        let positions = Database.shared.allPositions().filter { $0.position > 10 }
        return positions
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(50)
            .compactMap { pos -> VideoFile? in
                if pos.isSource, let url = pos.networkUrl {
                    if let found = sourceByURL[url] { return found }
                    return VideoFile(
                        id: pos.videoKey,
                        name: pos.name,
                        path: pos.videoKey,
                        size: 0,
                        extension: "",
                        folderPath: "在线播放",
                        thumbnail: pos.thumbnail,
                        sourceId: "online",
                        sourceName: "在线搜索",
                        sourceType: "vod",
                        networkUrl: url,
                        referer: pos.referer,
                        createdAt: pos.updatedAt,
                        lastPosition: pos.position,
                        duration: pos.duration
                    )
                }
                return localByPath[pos.networkUrl ?? pos.videoKey]
            }
    }

    private func refreshLibrary() async {
        let (all, recent) = await Task.detached(priority: .userInitiated) {
            VideoLibraryService.shared.syncLibrary()
            let all = Database.shared.allVideos()
            let recent = LibraryView.computeRecentVideos(from: all)
            return (all, recent)
        }.value
        videos = all
        recentVideos = recent
    }

    private func play(_ video: VideoFile) {
        appState.play(video: video, in: videos)
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            Task.detached(priority: .userInitiated) {
                var imported: [(url: URL, name: String)] = []
                var failed = 0
                for url in urls {
                    let accessing = url.startAccessingSecurityScopedResource()
                    defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                    if let dest = FileSystem.importFile(from: url, originalName: url.lastPathComponent) {
                        imported.append((dest, url.lastPathComponent))
                    } else {
                        failed += 1
                    }
                }
                let importedSnapshot = imported
                let failedCount = failed
                // 导入后的视频入库与媒体信息探测都在后台执行，主线程只负责提示与刷新状态
                for item in importedSnapshot {
                    Database.shared.upsertVideo(Self.makeImportedVideo(url: item.url, name: item.name))
                }
                await MainActor.run {
                    if failedCount > 0 {
                        errorText = "\(failedCount) 个文件复制失败"
                    }
                    if !importedSnapshot.isEmpty { segment = .all }
                    reload()
                }
                for item in importedSnapshot {
                    if let info = await MediaInfoService.shared.probe(url: item.url),
                       var updated = Database.shared.video(path: item.url.path) {
                        updated.duration = info.duration
                        updated.width = info.width
                        updated.height = info.height
                        updated.codec = info.codec
                        updated.bitrate = info.bitrate
                        Database.shared.upsertVideo(updated)
                    }
                }
                await MainActor.run {
                    if !importedSnapshot.isEmpty { refreshVideosOnly() }
                }
            }
        case .failure(let error):
            errorText = error.localizedDescription
        }
    }

    private func handleFolderImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            Task.detached(priority: .userInitiated) {
                var failedNames: [String] = []
                for url in urls {
                    if FileSystem.addFolder(from: url) == nil {
                        let accessing = url.startAccessingSecurityScopedResource()
                        let count = FileSystem.copyFolderContents(from: url, folderName: url.lastPathComponent)
                        if accessing { url.stopAccessingSecurityScopedResource() }
                        if count == 0 { failedNames.append(url.lastPathComponent) }
                    }
                }
                let failedSnapshot = failedNames
                await MainActor.run {
                    if !failedSnapshot.isEmpty {
                        errorText = "无法读取文件夹：\(failedSnapshot.joined(separator: "、"))"
                    }
                    segment = .folders
                    reload()
                }
            }
        case .failure(let error):
            errorText = error.localizedDescription
        }
    }

    private nonisolated static func makeImportedVideo(url: URL, name: String) -> VideoFile {
        let folderPath = url.deletingLastPathComponent().path
        return VideoFile(
            id: url.path,
            name: url.deletingPathExtension().lastPathComponent,
            path: url.path,
            size: (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0,
            `extension`: "." + url.pathExtension,
            folderPath: folderPath,
            createdAt: Date().timeIntervalSince1970
        )
    }
}

// MARK: - 继续观看卡片（对齐 .vh-continue-card）

struct ContinueCard: View {
    let video: VideoFile
    let onPlay: () -> Void

    var body: some View {
        Button(action: onPlay) {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .bottom) {
                    VideoThumbnail(video: video)
                    if let pct = progressPct {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Color.progressTrack
                                Color.accent.frame(width: geo.size.width * pct)
                            }
                        }
                        .frame(height: 3)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    }
                }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .clipped()

                VStack(alignment: .leading, spacing: 2) {
                    Text(video.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.textPrimary)
                        .lineLimit(1)
                    Text("剩 \(Formatters.duration(remaining)) · \(Int((progressPct ?? 0) * 100))%")
                        .font(.system(size: 12))
                        .foregroundColor(.textTertiary)
                }
                .padding(EdgeInsets(top: 7, leading: 9, bottom: 9, trailing: 9))
            }
            .frame(width: 160)
            .background(Color.surface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var progressPct: Double? {
        guard let pos = video.lastPosition, let dur = video.duration, dur > 0 else { return nil }
        return min(1, max(0, pos / dur))
    }

    private var remaining: Double {
        max(0, (video.duration ?? 0) - (video.lastPosition ?? 0))
    }
}

// MARK: - 文件夹详情

struct FolderDetailView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let path: String
    let name: String
    let folderID: String?
    let roots: [String]

    @State private var directVideos: [VideoFile] = []
    @State private var allVideos: [VideoFile] = []
    @State private var subfolders: [VideoLibraryService.CategoryNode] = []

    var body: some View {
        List {
            if !subfolders.isEmpty {
                Section("文件夹") {
                    ForEach(subfolders, id: \.id) { node in
                        NavigationLink {
                            FolderDetailView(path: node.path,
                                             name: node.name,
                                             folderID: nil,
                                             roots: roots)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "folder.fill")
                                    .foregroundColor(Color.accent)
                                Text(node.name)
                                Spacer()
                                Text("\(node.count)")
                                    .foregroundColor(.textSecondary)
                            }
                        }
                    }
                }
            }

            if directVideos.isEmpty && subfolders.isEmpty {
                EmptyStateView(icon: "folder",
                               title: "文件夹是空的",
                               subtitle: "没有找到支持的视频文件")
                    .listRowBackground(Color.clear)
            } else if !directVideos.isEmpty {
                Section("视频（\(directVideos.count)）") {
                    ForEach(directVideos, id: \.id) { video in
                        Button {
                            play(video)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "play.rectangle.fill")
                                    .foregroundColor(Color.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(video.name).font(.subheadline).lineLimit(1)
                                    Text(Formatters.duration(video.duration))
                                        .font(.caption2)
                                        .foregroundColor(.textSecondary)
                                }
                                Spacer()
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Color.background)
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let folderID {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button(role: .destructive) {
                            VideoLibraryService.shared.removeFolder(id: folderID)
                            // 移除后书签失效，立刻返回上级
                            dismiss()
                        } label: {
                            Label("移除文件夹", systemImage: "folder.badge.minus")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .onAppear(perform: load)
        .onChange(of: appState.isPlayerPresented) { _, presented in
            if !presented { load() }
        }
    }

    private func load() {
        let folderPath = path
        let folderRoots = roots
        Task.detached(priority: .userInitiated) {
            let all = Database.shared.allVideos().filter { !$0.isSource }
            let scoped = VideoLibraryService.shared.videos(inFolder: folderPath, all: all)
            let direct = all.filter { $0.folderPath == folderPath }
                .sorted { NaturalCompare.compare($0.name, $1.name) < 0 }
            let subs = VideoLibraryService.shared.subfolders(of: folderPath, videos: all, roots: folderRoots)
            await MainActor.run {
                allVideos = scoped
                directVideos = direct
                subfolders = subs
            }
        }
    }

    private func play(_ video: VideoFile) {
        // 自动连播只在同目录内，不要跨子文件夹串到别的剧集
        let queue = VideoLibraryService.shared.queueFor(video: video, in: allVideos)
        appState.play(video: video, queue: queue.isEmpty ? [video] : queue)
    }
}
