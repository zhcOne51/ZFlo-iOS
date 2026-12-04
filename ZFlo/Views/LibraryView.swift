import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Combine

/// 媒体库主页：照抄手机网页版 HomeView.jsx
/// 子 Tab：最近 / 全部 / 文件夹 / 片源；顶部右侧排序；最近页带「继续观看」横滑区。
struct LibraryView: View {
    @EnvironmentObject var appState: AppState
    @State private var videos: [VideoFile] = []
    @State private var folderRoots: [LibraryFolder] = []
    @State private var loading = true
    @State private var segment: LibrarySegment = .recent
    @State private var sort: LibrarySort = .name
    @State private var showingImport = false
    @State private var showingFolderImport = false
    @State private var showingSearch = false
    @State private var errorText: String?

    enum LibrarySegment: String, CaseIterable {
        case recent = "最近"
        case all = "全部"
        case folders = "文件夹"
        case sources = "片源"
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
                .padding(.vertical, 8)

                content
            }
            .background(Color.background.ignoresSafeArea())
            .navigationTitle("ZFlo Player")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        Button { showingSearch = true } label: {
                            Image(systemName: "magnifyingglass")
                        }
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
        .sheet(isPresented: $showingSearch) {
            SearchView(videos: videos)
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
        .onReceive(NotificationCenter.default.publisher(for: .zfloSourceDidUpdate)) { _ in
            // 后台源刷新只重读视频表，不重复全库扫描
            DispatchQueue.main.async {
                videos = Database.shared.allVideos()
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if loading {
            ScrollView { SkeletonGrid() }
        } else {
            switch segment {
            case .recent:
                recentPage
            case .all:
                allPage
            case .folders:
                folderList
            case .sources:
                sourcePage
            }
        }
    }

    // MARK: - 最近（继续观看 + 最近播放网格）

    @ViewBuilder
    private var recentPage: some View {
        if recentVideos.isEmpty {
            EmptyStateView(icon: "clock", title: "还没有播放记录", subtitle: "播放过的视频会出现在这里")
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

                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: GridSpec.gap),
                                       count: GridSpec.columns(for: geo.size.width)),
                        spacing: GridSpec.gap
                    ) {
                        ForEach(recentVideos, id: \.id) { video in
                            Button { play(video) } label: {
                                VideoCard(video: video)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(GridSpec.padding)
                }
                .refreshable { await refreshLibrary() }
            }
        }
    }

    // MARK: - 全部（本地 + 片源混排网格）

    @ViewBuilder
    private var allPage: some View {
        if displayVideos.isEmpty {
            EmptyStateView(icon: "film.stack",
                           title: "媒体库是空的",
                           subtitle: "从 Files 导入视频，或添加文件夹",
                           actionTitle: "导入视频") { showingImport = true }
        } else {
            VideoGrid(videos: displayVideos, onPlay: play)
                .refreshable { await refreshLibrary() }
        }
    }

    // MARK: - 片源（并入媒体库的源视频）

    @ViewBuilder
    private var sourcePage: some View {
        if sourceVideos.isEmpty {
            EmptyStateView(icon: "antenna.radiowaves.left.and.right",
                           title: "还没有片源视频",
                           subtitle: "去「片源」页添加订阅源或采集接口，刷新后源视频会出现在这里",
                           actionTitle: "去添加") {
                appState.currentTab = .sources
            }
        } else {
            VideoGrid(videos: sourceVideos, onPlay: play)
                .refreshable { await refreshLibrary() }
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

    /// 全部 = 本地视频（按排序）+ 源视频（跨源去重后按加载顺序）
    private var displayVideos: [VideoFile] {
        localVideos + sourceVideos
    }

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

    private var sourceVideos: [VideoFile] {
        let list = videos.filter(\.isSource).sorted { lhs, rhs in
            let n1 = lhs.sourceName ?? "", n2 = rhs.sourceName ?? ""
            if n1 != n2 { return NaturalCompare.compare(n1, n2) < 0 }
            let b1 = lhs.sourceBatch ?? 0, b2 = rhs.sourceBatch ?? 0
            if b1 != b2 { return b1 < b2 }
            let o1 = lhs.sourceOrder ?? 0, o2 = rhs.sourceOrder ?? 0
            if o1 != o2 { return o1 < o2 }
            return NaturalCompare.compare(lhs.name, rhs.name) < 0
        }
        return SourceDedupe.dedupe(list)
    }

    private var recentVideos: [VideoFile] {
        let positions = Database.shared.allPositions().filter { $0.position > 10 }
        return positions
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(50)
            .compactMap { pos in
                if pos.isSource, let url = pos.networkUrl {
                    return Database.shared.video(networkUrl: url)
                }
                return Database.shared.video(path: pos.networkUrl ?? pos.videoKey)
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
            let folders = FileSystem.loadFolders()
            DispatchQueue.main.async {
                self.videos = all
                self.folderRoots = folders
                self.loading = false
            }
        }
    }

    private func refreshLibrary() async {
        await withCheckedContinuation { continuation in
            Task.detached(priority: .userInitiated) {
                VideoLibraryService.shared.syncLibrary()
                let all = Database.shared.allVideos()
                DispatchQueue.main.async {
                    self.videos = all
                    continuation.resume()
                }
            }
        }
    }

    private func play(_ video: VideoFile) {
        let queue = VideoLibraryService.shared.queueFor(video: video, in: videos)
        appState.player = PlayerPresentation(video: video, queue: queue.isEmpty ? [video] : queue)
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
                await MainActor.run {
                    for item in imported {
                        importFiles(url: item.url, name: item.name)
                    }
                    if failed > 0 {
                        errorText = "\(failed) 个文件复制失败"
                    }
                    reload()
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
                await MainActor.run {
                    if !failedNames.isEmpty {
                        errorText = "无法读取文件夹：\(failedNames.joined(separator: "、"))"
                    }
                    reload()
                }
            }
        case .failure(let error):
            errorText = error.localizedDescription
        }
    }

    private func importFiles(url: URL, name: String) {
        let folderPath = url.deletingLastPathComponent().path
        let video = VideoFile(
            id: url.path,
            name: url.deletingPathExtension().lastPathComponent,
            path: url.path,
            size: (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0,
            `extension`: "." + url.pathExtension,
            folderPath: folderPath,
            createdAt: Date().timeIntervalSince1970
        )
        Database.shared.upsertVideo(video)
        Task.detached(priority: .utility) {
            if let info = await MediaInfoService.shared.probe(url: url) {
                if var updated = Database.shared.video(path: url.path) {
                    updated.duration = info.duration
                    updated.width = info.width
                    updated.height = info.height
                    updated.codec = info.codec
                    Database.shared.upsertVideo(updated)
                }
            }
        }
    }
}

// MARK: - 继续观看卡片（对齐 .vh-continue-card）

struct ContinueCard: View {
    let video: VideoFile
    let onPlay: () -> Void
    @State private var thumb: UIImage?

    var body: some View {
        Button(action: onPlay) {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .bottom) {
                    Color.surfaceElevated
                    if let thumb {
                        Image(uiImage: thumb)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: "film")
                            .foregroundColor(.textTertiary.opacity(0.5))
                    }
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
        .task(id: video.id) {
            if video.isSource {
                guard let raw = CoverURL.absolute(video.thumbnail, base: video.networkUrl ?? video.path) else { return }
                thumb = await RemoteImageService.shared.image(for: raw, referer: video.referer)
            } else if let cached = ThumbnailService.shared.thumbURL(for: video) {
                thumb = UIImage(contentsOfFile: cached.path)
            } else {
                await withCheckedContinuation { continuation in
                    _ = ThumbnailService.shared.thumbnail(for: video) { url in
                        DispatchQueue.main.async {
                            if let url { thumb = UIImage(contentsOfFile: url.path) }
                            continuation.resume()
                        }
                    }
                }
            }
        }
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
    }

    private func load() {
        let all = Database.shared.allVideos().filter { !$0.isSource }
        allVideos = VideoLibraryService.shared.videos(inFolder: path, all: all)
        directVideos = all.filter { $0.folderPath == path }
            .sorted { NaturalCompare.compare($0.name, $1.name) < 0 }
        subfolders = VideoLibraryService.shared.subfolders(of: path, videos: all, roots: roots)
    }

    private func play(_ video: VideoFile) {
        // 自动连播只在同目录内，不要跨子文件夹串到别的剧集
        let queue = VideoLibraryService.shared.queueFor(video: video, in: allVideos)
        appState.player = PlayerPresentation(video: video, queue: queue.isEmpty ? [video] : queue)
    }
}
