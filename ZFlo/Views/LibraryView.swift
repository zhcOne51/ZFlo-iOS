import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Combine

/// 媒体库主页：全部 / 最近 / 文件夹 / 片源
struct LibraryView: View {
    @EnvironmentObject var appState: AppState
    @State private var videos: [VideoFile] = []
    @State private var sourceItems: [SourceItem] = []
    @State private var folderRoots: [LibraryFolder] = []
    @State private var loading = true
    @State private var searchText = ""
    @State private var segment: LibrarySegment = .all
    @State private var showingImport = false
    @State private var showingFolderImport = false
    @State private var showingSearch = false
    @State private var errorText: String?

    enum LibrarySegment: String, CaseIterable {
        case all = "全部"
        case recent = "最近"
        case folders = "文件夹"
        case sources = "片源"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $segment) {
                    ForEach(LibrarySegment.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                content
            }
            .navigationTitle("媒体库")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        Button { showingSearch = true } label: {
                            Image(systemName: "magnifyingglass")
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
            // 后台子源刷新只更新源列表，不重复全库扫描
            DispatchQueue.main.async {
                sourceItems = Database.shared.allSources().sorted { lhs, rhs in
                    if lhs.isSubscription != rhs.isSubscription { return lhs.isSubscription }
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if loading {
            SkeletonGrid()
        } else if segment == .all {
            if displayVideos.isEmpty {
                EmptyStateView(icon: "film.stack",
                               title: "媒体库是空的",
                               subtitle: "从 Files 导入视频，或添加文件夹",
                               actionTitle: "导入视频") { showingImport = true }
            } else {
                VideoGrid(videos: displayVideos, onPlay: play)
            }
        } else if segment == .recent {
            let recent = recentVideos
            if recent.isEmpty {
                EmptyStateView(icon: "clock", title: "还没有播放记录", subtitle: "播放过的视频会出现在这里")
            } else {
                VideoGrid(videos: recent, onPlay: play)
            }
        } else if segment == .folders {
            folderList
        } else {
            sourceVideosList
        }
    }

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
                            HStack(spacing: 12) {
                                Image(systemName: "folder.fill")
                                    .foregroundColor(Color.accent)
                                    .font(.title3)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(folder.name).font(.subheadline.weight(.medium))
                                    Text("\(videos.filter { !$0.isSource && ($0.folderPath == folder.path || $0.folderPath.hasPrefix(folder.path + "/")) }.count) 个视频")
                                        .font(.caption2)
                                        .foregroundColor(.textSecondary)
                                }
                                Spacer()
                            }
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
                    HStack(spacing: 12) {
                        Image(systemName: "internaldrive.fill")
                            .foregroundColor(.textSecondary)
                            .font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("已导入").font(.subheadline.weight(.medium))
                            Text("\(videos.filter { !$0.isSource && $0.path.hasPrefix(FileSystem.mediaDir.path + "/") }.count) 个视频")
                                .font(.caption2)
                                .foregroundColor(.textSecondary)
                        }
                        Spacer()
                    }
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
    }

    @ViewBuilder
    private var sourceVideosList: some View {
        if sourceItems.isEmpty {
            EmptyStateView(icon: "antenna.radiowaves.left.and.right",
                           title: "还没有片源",
                           subtitle: "去「片源」页添加订阅源或采集接口",
                           actionTitle: "去添加") {
                appState.currentTab = .sources
            }
        } else {
            List {
                ForEach(sourceItems) { source in
                    NavigationLink {
                        SourceDetailView(source: source)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: source.isSubscription ? "square.stack.3d.up.fill" :
                                    (source.type == "live" ? "dot.radiowaves.left.and.right" : "film.stack"))
                                .foregroundColor(source.enabled ? Color.accent : .textTertiary)
                                .font(.title3)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.name).font(.subheadline.weight(.medium))
                                HStack(spacing: 6) {
                                    Text(source.isSubscription ? "订阅 · \(source.itemCount) 个子源" :
                                            (source.type == "live" ? "直播" : "点播") + " · \(source.itemCount) 条")
                                        .font(.caption2)
                                        .foregroundColor(.textSecondary)
                                    if let err = source.lastError, source.status == "error" {
                                        Text(err).font(.caption2).foregroundColor(.danger).lineLimit(1)
                                    }
                                }
                            }
                            Spacer()
                            if !source.enabled {
                                Text("已禁用").font(.caption2).foregroundColor(.textTertiary)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
    }

    private var displayVideos: [VideoFile] {
        videos.filter { !$0.isSource }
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

    private var libraryRoots: [String] {
        [FileSystem.mediaDir.path] + folderRoots.map(\.path)
    }

    private func reload() {
        loading = true
        Task.detached(priority: .userInitiated) {
            VideoLibraryService.shared.syncLibrary()
            let all = Database.shared.allVideos()
            let sources = Database.shared.allSources().sorted { lhs, rhs in
                if lhs.isSubscription != rhs.isSubscription { return lhs.isSubscription }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            let folders = FileSystem.loadFolders()
            DispatchQueue.main.async {
                self.videos = all
                self.folderRoots = folders
                self.sourceItems = sources
                self.loading = false
            }
        }
    }

    private func play(_ video: VideoFile) {
        let queue = VideoLibraryService.shared.queueFor(video: video, in: videos)
        let presentation = PlayerPresentation(video: video, queue: queue.isEmpty ? [video] : queue)
        appState.player = presentation
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            // 复制大文件可能几 GB：必须离开主线程，否则会卡死甚至触发 watchdog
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
                        // 书签不可用：退化为复制进 Media（保留子目录结构）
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

// MARK: - 文件夹详情

struct FolderDetailView: View {
    @Environment(\.dismiss) private var dismiss
    let path: String
    let name: String
    let folderID: String?
    let roots: [String]

    @State private var directVideos: [VideoFile] = []
    @State private var allVideos: [VideoFile] = []
    @State private var subfolders: [VideoLibraryService.CategoryNode] = []
    @State private var player: PlayerPresentation?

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
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let folderID {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button(role: .destructive) {
                            VideoLibraryService.shared.removeFolder(id: folderID)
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
        .fullScreenCover(item: $player) { presentation in
            PlayerView(presentation: presentation, closeOnDisappear: true)
        }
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
        player = PlayerPresentation(video: video, queue: queue.isEmpty ? [video] : queue)
    }
}
