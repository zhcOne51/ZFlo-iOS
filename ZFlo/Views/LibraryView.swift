import SwiftUI
import UIKit

/// 媒体库主页：全部 / 最近 / 文件夹 / 片源
struct LibraryView: View {
    @EnvironmentObject var appState: AppState
    @State private var videos: [VideoFile] = []
    @State private var loading = true
    @State private var searchText = ""
    @State private var segment: LibrarySegment = .all
    @State private var showingImport = false
    @State private var showingSearch = false
    @State private var folderTree: [VideoLibraryService.CategoryNode] = []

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
                    HStack(spacing: 16) {
                        Button { showingSearch = true } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        Button { showingImport = true } label: {
                            Image(systemName: "plus")
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showingImport) { ImportPicker(onImport: importFiles) }
        .sheet(isPresented: $showingSearch) {
            SearchView(videos: videos)
        }
        .onAppear(perform: reload)
    }

    @ViewBuilder
    private var content: some View {
        if loading {
            SkeletonGrid()
        } else if segment == .all {
            VideoGrid(videos: displayVideos, onPlay: play)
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
            ForEach(folderTree, id: \.id) { node in
                FolderRow(node: node, videos: videos, onPlay: play)
            }
        }
        .listStyle(.insetGrouped)
    }

    @ViewBuilder private var sourceVideosList: some View {
        let sources = Database.shared.allSources()
        if sources.isEmpty {
            EmptyStateView(icon: "antenna.radiowaves.left.and.right",
                           title: "还没有片源",
                           subtitle: "去「片源」页添加订阅源",
                           actionTitle: "去添加") {
                appState.currentTab = .sources
            }
        } else {
            List {
                ForEach(sources.filter(\.enabled), id: \.id) { source in
                    Section(header: Text(source.name)) {
                        ForEach(Database.shared.sourceVideos(sourceId: source.id).prefix(30), id: \.id) { video in
                            Button { play(video) } label: {
                                SourceVideoRow(video: video)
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
                Database.shared.video(path: pos.networkUrl ?? pos.videoKey)
            }
    }

    private func reload() {
        loading = true
        Task.detached(priority: .userInitiated) {
            VideoLibraryService.shared.syncLibrary()
            let videos = Database.shared.allVideos()
            let tree = VideoLibraryService.shared.buildCategoryTree(videos: videos)
            DispatchQueue.main.async {
                self.videos = videos
                self.folderTree = tree
                self.loading = false
            }
        }
    }

    private func play(_ video: VideoFile) {
        let queue = VideoLibraryService.shared.queueFor(video: video, in: videos)
        let presentation = PlayerPresentation(video: video, queue: queue.isEmpty ? [video] : queue)
        appState.player = presentation
    }

    private func importFiles(url: URL, name: String) {
        // 入库并触发媒体信息探测（syncLibrary 会做）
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
        reload()
        // 后台补时长
        Task.detached(priority: .utility) {
            if let info = MediaInfoService.shared.probe(url: url) {
                var updated = Database.shared.video(path: url.path)
                if var updated {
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

struct FolderRow: View {
    let node: VideoLibraryService.CategoryNode
    let videos: [VideoFile]
    let onPlay: (VideoFile) -> Void
    @State private var expanded = false

    var body: some View {
        if node.children.isEmpty {
            Button {
                let folderVideos = videos.filter { $0.folderPath == node.path }
                if let first = folderVideos.first {
                    onPlay(first)
                }
            } label: {
                HStack {
                    Image(systemName: "folder")
                        .foregroundColor(Color.accent)
                    Text(node.name)
                    Spacer()
                    Text("\(node.count)")
                        .foregroundColor(.textSecondary)
                }
            }
        } else {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(node.children, id: \.id) { child in
                    FolderRow(node: child, videos: videos, onPlay: onPlay)
                }
            } label: {
                HStack {
                    Image(systemName: "folder")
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

struct SourceVideoRow: View {
    let video: VideoFile

    var body: some View {
        HStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.surfaceElevated)
                .frame(width: 44, height: 44)
                .overlay(
                    Image(systemName: video.isHls ? "hls" : "play.rectangle")
                        .foregroundColor(.textSecondary)
                )
            VStack(alignment: .leading, spacing: 2) {
                Text(video.name).font(.subheadline).lineLimit(1)
                if let remark = video.remarks, !remark.isEmpty {
                    Text(remark).font(.caption2).foregroundColor(.textSecondary)
                }
            }
            Spacer()
            if let label = video.resolutionLabel {
                Text(label)
                    .font(.caption2)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.surfaceElevated, in: Capsule())
                    .foregroundColor(.textSecondary)
            }
        }
    }
}

/// 文件导入（UIDocumentPicker）
struct ImportPicker: UIViewControllerRepresentable {
    let onImport: (URL, String) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie, .mpeg2Video, .data])
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: ImportPicker
        init(_ parent: ImportPicker) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            for url in urls {
                // 复制进沙盒（security-scoped 重启失效）
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                let name = url.lastPathComponent
                if let dest = FileSystem.importFile(from: url, originalName: name) {
                    parent.onImport(dest, name)
                }
            }
        }
    }
}
