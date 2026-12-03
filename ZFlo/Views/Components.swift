import SwiftUI

// 通用组件：视频卡片 / 网格 / 空态 / 骨架屏

struct VideoCard: View {
    let video: VideoFile
    @State private var thumb: UIImage?
    @State private var loadingThumb = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: Thumb.corner)
                    .fill(.clear)
                if let thumb {
                    Image(uiImage: thumb)
                        .resizable()
                        .aspectRatio(Thumb.ratio, contentMode: .fill)
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: Thumb.corner))
                } else {
                    Image(systemName: "film")
                        .font(.title2)
                        .foregroundColor(.textTertiary)
                }
                // 来源角标
                if video.isSource {
                    VStack {
                        HStack {
                            Spacer()
                            Text(video.sourceName ?? "源")
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.accent.opacity(0.85), in: Capsule())
                                .foregroundColor(.black)
                        }
                        Spacer()
                    }
                    .padding(6)
                }
            }
            .aspectRatio(Thumb.ratio, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .glassEffect(.regular, in: .rect(cornerRadius: Thumb.corner))

            Text(video.name)
                .font(.caption)
                .foregroundColor(.textPrimary)
                .lineLimit(1)

            // 续播进度条
            if let pos = video.lastPosition, let dur = video.duration, dur > 0, pos > 10 {
                ProgressView(value: min(1, pos / dur))
                    .tint(Color.accent)
                    .scaleEffect(x: 1, y: 0.5)
            }
        }
        .onAppear { loadThumb() }
    }

    private func loadThumb() {
        guard !loadingThumb else { return }
        loadingThumb = true
        if let cached = ThumbnailService.shared.thumbURL(for: video) {
            thumb = UIImage(contentsOfFile: cached.path)
            loadingThumb = false
            return
        }
        ThumbnailService.shared.thumbnail(for: video) { url in
            DispatchQueue.main.async {
                if let url { thumb = UIImage(contentsOfFile: url.path) }
                loadingThumb = false
            }
        }
    }
}

struct VideoGrid: View {
    let videos: [VideoFile]
    let onPlay: (VideoFile) -> Void
    let columns = [GridItem(.adaptive(minimum: 110, maximum: 180), spacing: 12)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(videos, id: \.id) { video in
                    Button { onPlay(video) } label: {
                        VideoCard(video: video)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(12)
        }
    }
}

struct EmptyStateView: View {
    let icon: String
    let title: String
    let subtitle: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 44))
                .foregroundColor(.textTertiary)
                .padding(24)
                .glassEffect(.regular, in: .circle)
            Text(title)
                .font(.headline)
                .foregroundColor(.textPrimary)
            Text(subtitle)
                .font(.callout)
                .foregroundColor(.textSecondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.accent)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SkeletonCard: View {
    @State private var shimmer = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RoundedRectangle(cornerRadius: Thumb.corner)
                .fill(Color.surfaceElevated)
                .aspectRatio(Thumb.ratio, contentMode: .fit)
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.surfaceElevated)
                .frame(height: 12)
                .frame(maxWidth: .infinity)
        }
        .opacity(shimmer ? 0.4 : 1)
        .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: shimmer)
        .onAppear { shimmer = true }
    }
}

struct SkeletonGrid: View {
    let count = 12
    let columns = [GridItem(.adaptive(minimum: 110, maximum: 180), spacing: 12)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 14) {
            ForEach(0..<count, id: \.self) { _ in SkeletonCard() }
        }
        .padding(12)
    }
}

// 格式化工具
enum Formatters {
    static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "--:--" }
        let s = Int(seconds)
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
        return String(format: "%02d:%02d", m, sec)
    }

    static func size(_ bytes: Int64) -> String {
        let b = Double(bytes)
        if b >= 1_073_741_824 { return String(format: "%.1f GB", b / 1_073_741_824) }
        if b >= 1_048_576 { return String(format: "%.1f MB", b / 1_048_576) }
        if b >= 1024 { return String(format: "%.0f KB", b / 1024) }
        return "\(bytes) B"
    }

    static func date(_ timestamp: Double?) -> String {
        guard let timestamp, timestamp > 0 else { return "" }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date(timeIntervalSince1970: timestamp))
    }
}
