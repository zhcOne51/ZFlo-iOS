import SwiftUI
import UIKit
#if canImport(MobileVLCKit)
import MobileVLCKit
#elseif canImport(VLCKit)
import VLCKit
#endif
import AVFoundation

/// 全屏播放器
/// 顶栏：收起（mini 播放条）+ 标题 + 收藏 + 工具
/// 底栏：进度条（当前/总时长）+ 上一集/快退10秒/播放/快进10秒/下一集 + 倍速
/// 手势：单击显隐 / 双击左右±10s / 横滑 seek / 竖滑左音量右亮度
/// 工具：原生 sheet（音量/静音/画面比例/截图/音轨/字幕/播放列表/停止播放）
struct PlayerView: View {
    @ObservedObject var presentation: PlayerPresentation
    var closeOnDisappear: Bool = false
    var onMinimize: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var favorites = FavoriteService.shared

    @State private var controlsVisible = true
    @State private var controlsTimer: DispatchWorkItem?
    @State private var hud: PlayerHUD?
    @State private var hudTimer: DispatchWorkItem?
    @State private var dragAxis: DragAxis?
    @State private var dragStartTime: Double = 0
    @State private var dragStartVolume: Double = 0.7
    @State private var dragStartBrightness: Double = UIScreen.main.brightness
    @State private var initialBrightness: Double = UIScreen.main.brightness
    @State private var seekPreview: Double?
    @State private var speedMenuOpen = false
    @State private var showingTools = false
    @State private var scrubbing = false

    private enum DragAxis { case horizontal, vertical }
    private let speedRates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2, 2.5, 3]

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // VLC 视频层
            VLCVideoViewRepresentable(player: presentation.engine)
                .ignoresSafeArea()

            // 透明手势层：必须盖在 VLC 的 UIView 上，否则播放后点击会被吞掉
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .gesture(tapGesture)
                .gesture(dragGesture)

            // 控制隐藏且暂停时的居中播放/重播按钮（控制可见时底栏已有播放键，避免重复）
            if showCenterPlay {
                centerPlayButton
            }

            if let hud {
                hudView(hud)
            }

            // 加载态（对齐 .p-loading）
            if presentation.engine.isBuffering && presentation.engine.errorMessage == nil {
                loadingView
            }

            // 错误态
            if let err = presentation.engine.errorMessage {
                errorView(err)
            }

            // 控制层
            if controlsVisible {
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    bottomBar
                }
                .transition(.opacity)
            }

            // 倍速菜单
            if speedMenuOpen {
                speedMenuOverlay
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            initialBrightness = UIScreen.main.brightness
            presentation.startPlayback()
            UIApplication.shared.isIdleTimerDisabled = true
            controlsVisible = true
            scheduleAutoHide()
        }
        .onChange(of: presentation.isPlaying) { _, playing in
            if playing {
                scheduleAutoHide()
            } else {
                cancelAutoHide()
                withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = true }
            }
        }
        .onChange(of: showingTools) { _, open in
            if open { cancelAutoHide() } else { scheduleAutoHide() }
        }
        .onChange(of: speedMenuOpen) { _, open in
            if open { cancelAutoHide() } else { scheduleAutoHide() }
        }
        .onChange(of: scrubbing) { _, dragging in
            if dragging { cancelAutoHide() } else { scheduleAutoHide() }
        }
        .sheet(isPresented: $showingTools) {
            PlayerToolsSheet(presentation: presentation, onClosePlayback: {
                closePlayer()
            })
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .preferredColorScheme(.dark)
        }
        .onDisappear {
            cancelAutoHide()
            cancelHUD()
            UIScreen.main.brightness = initialBrightness
            UIApplication.shared.isIdleTimerDisabled = false
            if closeOnDisappear {
                presentation.close()
            } else if !presentation.isClosed {
                presentation.engine.saveProgress()
            }
        }
    }

    // MARK: - 顶栏

    private var topBar: some View {
        HStack(spacing: 8) {
            glassButton(icon: "chevron.down", size: 36, fontSize: 15, label: "收起") {
                minimizePlayer()
            }
            Text(presentation.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
            glassButton(
                icon: favorites.isFavorite(presentation.currentVideo) ? "star.fill" : "star",
                size: 36,
                fontSize: 15,
                tint: favorites.isFavorite(presentation.currentVideo) ? .favorite : .white,
                label: "收藏"
            ) {
                toggleFavorite()
            }
            glassButton(icon: "ellipsis", size: 36, fontSize: 16, label: "更多") {
                withAnimation(.easeOut(duration: 0.15)) { speedMenuOpen = false }
                showingTools = true
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 28)
        .background(
            LinearGradient(colors: [Color.black.opacity(0.55), .clear],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
        )
    }

    // MARK: - 底栏

    private var bottomBar: some View {
        VStack(spacing: 8) {
            PlayerProgressBar(
                time: presentation.displayTime,
                duration: presentation.engine.duration,
                onSeek: { target in
                    presentation.seek(to: target)
                    showHUD(icon: "arrow.left.and.right",
                            text: "\(timeText(target)) / \(Formatters.duration(presentation.engine.duration))",
                            duration: 0.7)
                },
                onScrubbingChanged: { value in
                    scrubbing = value
                }
            )

            ZStack {
                HStack(spacing: 6) {
                    if presentation.queue.count > 1 {
                        glassButton(icon: "backward.end.fill", size: 34, fontSize: 14, label: "上一集") {
                            presentation.previousOrRestart()
                            scheduleAutoHide()
                        }
                    }
                    glassButton(icon: "gobackward.10", size: 38, fontSize: 18, label: "快退 10 秒") {
                        seek(by: -10)
                    }
                    playPauseButton
                    glassButton(icon: "goforward.10", size: 38, fontSize: 18, label: "快进 10 秒") {
                        seek(by: 10)
                    }
                    if presentation.queue.count > 1 {
                        glassButton(icon: "forward.end.fill", size: 34, fontSize: 14, label: "下一集") {
                            presentation.next()
                            scheduleAutoHide()
                        }
                    }
                }
                HStack {
                    Spacer()
                    speedButton
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 28)
        .padding(.bottom, 8)
        .background(
            LinearGradient(colors: [.clear, Color.black.opacity(0.78)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private var playPauseButton: some View {
        Button {
            presentation.toggle()
            scheduleAutoHide()
        } label: {
            Image(systemName: playIcon)
                .font(.system(size: 21, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 50, height: 50)
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(presentation.isPlaying ? "暂停" : (presentation.engine.isEnded ? "重播" : "播放"))
    }

    private var playIcon: String {
        if presentation.engine.isEnded { return "arrow.counterclockwise" }
        return presentation.isPlaying ? "pause.fill" : "play.fill"
    }

    private var speedButton: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) {
                speedMenuOpen.toggle()
            }
        } label: {
            Text(rateLabel)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundColor(.white)
                .frame(minWidth: 46, minHeight: 36)
                .padding(.horizontal, 4)
                .glassEffect(.regular.interactive(), in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("播放速度 \(rateLabel)")
    }

    private var rateLabel: String {
        rateLabel(for: presentation.engine.playbackRate)
    }

    private func rateLabel(for rate: Float) -> String {
        rate == floor(rate) ? "\(Int(rate))x" : String(format: "%gx", rate)
    }

    // MARK: - 居中播放 / 重播

    private var showCenterPlay: Bool {
        !presentation.isPlaying
            && !presentation.engine.isBuffering
            && presentation.engine.errorMessage == nil
            && !controlsVisible
    }

    private var centerPlayButton: some View {
        Button {
            presentation.toggle()
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = true }
            scheduleAutoHide()
        } label: {
            Image(systemName: presentation.engine.isEnded ? "arrow.counterclockwise" : "play.fill")
                .font(.system(size: 25, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 64, height: 64)
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(presentation.engine.isEnded ? "重播" : "播放")
    }

    // MARK: - 加载 / 错误

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .tint(.white)
                .scaleEffect(1.3)
            Text("正在加载…")
                .font(.system(size: 14))
                .foregroundColor(.white)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.35))
        .allowsHitTesting(false)
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 32))
                .foregroundColor(.yellow)
            Text(message)
                .font(.callout)
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("重试") { presentation.retry() }
                    .buttonStyle(.bordered)
                    .tint(.white)
                Button("关闭") { closePlayer() }
                    .buttonStyle(.borderedProminent)
                    .tint(.accent)
            }
        }
        .padding(24)
        .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal, 24)
    }

    // MARK: - HUD

    private func hudView(_ hud: PlayerHUD) -> some View {
        HStack(spacing: 8) {
            Image(systemName: hud.icon)
                .font(.system(size: 15, weight: .semibold))
            Text(hud.text)
                .font(.system(size: 14, weight: .medium).monospacedDigit())
        }
        .foregroundColor(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private func showHUD(icon: String, text: String, duration: Double = 0.8) {
        hudTimer?.cancel()
        hud = PlayerHUD(icon: icon, text: text)
        let work = DispatchWorkItem { hud = nil }
        hudTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func cancelHUD() {
        hudTimer?.cancel()
        hudTimer = nil
        hud = nil
    }

    // MARK: - 倍速菜单

    private var speedMenuOverlay: some View {
        ZStack(alignment: .bottomTrailing) {
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.15)) { speedMenuOpen = false }
                }

            // 2 列网格：横屏高度只有 ~390pt，8 行竖排会顶出屏幕
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 0), GridItem(.flexible(), spacing: 0)], spacing: 0) {
                ForEach(speedRates, id: \.self) { rate in
                    let selected = presentation.engine.playbackRate == rate
                    Button {
                        presentation.setRate(rate)
                        withAnimation(.easeOut(duration: 0.15)) { speedMenuOpen = false }
                        showHUD(icon: "speedometer", text: "倍速 \(rateLabel(for: rate))", duration: 0.7)
                    } label: {
                        HStack(spacing: 3) {
                            Text(rateLabel(for: rate))
                                .font(.system(size: 14, weight: selected ? .semibold : .regular))
                            if selected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                        }
                        .foregroundColor(selected ? .accent : .white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                        .background(selected ? Color.white.opacity(0.08) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(width: 156)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .rect(cornerRadius: 18))
            .padding(.trailing, 16)
            .padding(.bottom, 148)
            .transition(.scale(scale: 0.92, anchor: .bottomTrailing).combined(with: .opacity))
        }
        .transition(.opacity)
    }

    // MARK: - 手势

    private var tapGesture: some Gesture {
        SpatialTapGesture(count: 2)
            .exclusively(before: SpatialTapGesture(count: 1))
            .onEnded { value in
                switch value {
                case .first(let tap):
                    handleDoubleTap(at: tap.location)
                case .second:
                    toggleControls()
                }
            }
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                if dragAxis == nil {
                    let dx = value.translation.width
                    let dy = value.translation.height
                    guard abs(dx) > 12 || abs(dy) > 12 else { return }
                    dragAxis = abs(dx) > abs(dy) * 1.4 ? .horizontal : .vertical
                    dragStartTime = presentation.displayTime
                    dragStartVolume = presentation.engine.volume
                    dragStartBrightness = UIScreen.main.brightness
                    cancelAutoHide()
                    speedMenuOpen = false
                }
                guard let axis = dragAxis else { return }
                let width = max(1, UIScreen.main.bounds.width)

                switch axis {
                case .horizontal:
                    // 横滑只更新预览，松手才 seek：连续驱动 VLC 会卡死
                    let duration = presentation.engine.duration
                    var target = max(0, dragStartTime + Double(value.translation.width) / Double(width) * 120)
                    if duration > 1 { target = min(target, max(0, duration - 0.5)) }
                    seekPreview = target
                    showHUD(icon: "arrow.left.and.right",
                            text: "\(timeText(target)) / \(Formatters.duration(duration > 0 ? duration : nil))",
                            duration: 10)
                case .vertical:
                    let dy = Double(value.translation.height)
                    if value.location.x < width / 2 {
                        let newVolume = min(1, max(0, dragStartVolume - dy / 600))
                        presentation.setVolume(newVolume)
                        showHUD(icon: newVolume <= 0.001 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                text: "音量 \(Int(newVolume * 100))%",
                                duration: 10)
                    } else {
                        let newBrightness = min(1, max(0, dragStartBrightness - dy / 600))
                        UIScreen.main.brightness = newBrightness
                        showHUD(icon: "sun.max.fill",
                                text: "亮度 \(Int(newBrightness * 100))%",
                                duration: 10)
                    }
                }
            }
            .onEnded { _ in
                if dragAxis == .horizontal, let target = seekPreview {
                    presentation.seek(to: target)
                }
                dragAxis = nil
                seekPreview = nil
                if let current = hud {
                    showHUD(icon: current.icon, text: current.text, duration: 0.6)
                }
                scheduleAutoHide()
            }
    }

    private func handleDoubleTap(at location: CGPoint) {
        let width = max(1, UIScreen.main.bounds.width)
        if location.x < width * 0.33 {
            seek(by: -10)
        } else if location.x > width * 0.66 {
            seek(by: 10)
        } else {
            presentation.toggle()
            scheduleAutoHide()
        }
    }

    private func seek(by delta: Double) {
        let duration = presentation.engine.duration
        var target = max(0, presentation.displayTime + delta)
        if duration > 1 { target = min(target, max(0, duration - 0.5)) }
        presentation.seek(to: target)
        let icon = delta >= 0 ? "goforward.10" : "gobackward.10"
        let action = delta >= 0 ? "快进 \(Int(abs(delta))) 秒" : "快退 \(Int(abs(delta))) 秒"
        showHUD(icon: icon,
                text: duration > 0 ? "\(action) · \(timeText(target))" : action,
                duration: 0.8)
        scheduleAutoHide()
    }

    private func timeText(_ value: Double) -> String {
        value <= 0 ? "00:00" : Formatters.duration(value)
    }

    // MARK: - 控制显隐 / 收藏 / 退出

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) { controlsVisible.toggle() }
        if controlsVisible {
            scheduleAutoHide()
        } else {
            cancelAutoHide()
            speedMenuOpen = false
        }
    }

    private func scheduleAutoHide() {
        controlsTimer?.cancel()
        guard presentation.isPlaying, !showingTools, !speedMenuOpen, !scrubbing, dragAxis == nil else { return }
        let work = DispatchWorkItem {
            guard presentation.isPlaying, !showingTools, !speedMenuOpen, !scrubbing, dragAxis == nil else { return }
            withAnimation(.easeInOut(duration: 0.25)) { controlsVisible = false }
        }
        controlsTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    }

    private func cancelAutoHide() {
        controlsTimer?.cancel()
        controlsTimer = nil
    }

    private func toggleFavorite() {
        let video = presentation.currentVideo
        favorites.toggle(video)
        let on = favorites.isFavorite(video)
        showHUD(icon: on ? "star.fill" : "star", text: on ? "已收藏" : "已取消收藏", duration: 0.8)
    }

    private func glassButton(icon: String,
                             size: CGFloat = 40,
                             fontSize: CGFloat = 17,
                             tint: Color = .white,
                             label: String? = nil,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: fontSize, weight: .medium))
                .foregroundColor(tint)
                .frame(width: size, height: size)
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label ?? icon)
    }

    private func minimizePlayer() {
        cancelAutoHide()
        cancelHUD()
        if let onMinimize {
            onMinimize()
        } else {
            presentation.handleMinimize()
            dismiss()
        }
    }

    private func closePlayer() {
        cancelAutoHide()
        cancelHUD()
        if let onClose {
            onClose()
        } else {
            presentation.close()
            dismiss()
        }
    }
}

// MARK: - HUD 模型

struct PlayerHUD: Equatable {
    let icon: String
    let text: String
}

// MARK: - 进度条（时间标签 + 拖动预览；松手才 seek）

struct PlayerProgressBar: View {
    let time: Double
    let duration: Double
    var onSeek: (Double) -> Void
    var onScrubbingChanged: (Bool) -> Void = { _ in }

    @State private var dragging = false
    @State private var dragTime: Double = 0

    private var total: Double { max(duration, 1) }
    private var canSeek: Bool { duration > 1 }
    private var displayTime: Double {
        if dragging { return dragTime }
        if time.isFinite, time > 0 { return min(time, total) }
        return 0
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text(timeText(displayTime))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundColor(.white.opacity(0.92))
                Spacer()
                Text(duration > 0 ? Formatters.duration(duration) : "--:--")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundColor(.white.opacity(0.7))
            }

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let pct = min(1, max(0, displayTime / total))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.22))
                        .frame(height: 4)
                    Capsule()
                        .fill(Color.accent)
                        .frame(width: width * pct, height: 4)
                    Circle()
                        .fill(Color.white)
                        .frame(width: dragging ? 16 : 12, height: dragging ? 16 : 12)
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .position(x: width * pct, y: geo.size.height / 2)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard canSeek else { return }
                            if !dragging {
                                dragging = true
                                onScrubbingChanged(true)
                            }
                            let x = min(max(0, value.location.x), width)
                            dragTime = Double(x / width) * total
                        }
                        .onEnded { value in
                            guard canSeek else { return }
                            let x = min(max(0, value.location.x), width)
                            let target = Double(x / width) * total
                            dragTime = target
                            dragging = false
                            onScrubbingChanged(false)
                            onSeek(target)
                        }
                )
                .allowsHitTesting(canSeek)
            }
            .frame(height: 24)
        }
    }

    private func timeText(_ value: Double) -> String {
        value <= 0 ? "00:00" : Formatters.duration(value)
    }
}

// MARK: - 播放设置 Sheet

struct PlayerToolsSheet: View {
    @ObservedObject var presentation: PlayerPresentation
    var onClosePlayback: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var snapshotMessage: String?

    private struct AspectOption: Identifiable {
        let id: String
        let label: String
    }

    private let aspectOptions: [AspectOption] = [
        AspectOption(id: "auto", label: "自动"),
        AspectOption(id: "16:9", label: "16:9"),
        AspectOption(id: "4:3", label: "4:3"),
        AspectOption(id: "fill", label: "填充")
    ]

    var body: some View {
        NavigationStack {
            List {
                Section("播放") {
                    HStack(spacing: 12) {
                        Image(systemName: presentation.engine.isMuted || presentation.engine.volume <= 0.001
                              ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .foregroundColor(.textSecondary)
                            .frame(width: 22)
                        Slider(value: Binding(
                            get: { presentation.engine.volume },
                            set: { presentation.setVolume($0) }
                        ), in: 0...1)
                        Button {
                            presentation.toggleMute()
                        } label: {
                            Text(presentation.engine.isMuted ? "取消静音" : "静音")
                                .font(.system(size: 13))
                        }
                        .buttonStyle(.borderless)
                    }

                    Picker("画面比例", selection: Binding(
                        get: { presentation.aspectMode },
                        set: { presentation.setAspectMode($0) }
                    )) {
                        ForEach(aspectOptions) { option in
                            Text(option.label).tag(option.id)
                        }
                    }

                    Button {
                        captureSnapshot()
                    } label: {
                        HStack {
                            Label("截图保存到相册", systemImage: "camera")
                            Spacer()
                            if let snapshotMessage {
                                Text(snapshotMessage)
                                    .font(.caption)
                                    .foregroundColor(.textSecondary)
                            }
                        }
                    }
                }

                Section("音轨") {
                    if presentation.engine.audioTracks.isEmpty {
                        Text("无可用音轨")
                            .font(.caption)
                            .foregroundColor(.textSecondary)
                    } else {
                        ForEach(presentation.engine.audioTracks, id: \.index) { track in
                            selectableRow(title: track.name,
                                          selected: presentation.engine.currentAudioIndex == track.index) {
                                presentation.engine.setAudioTrack(index: track.index)
                            }
                        }
                    }
                }

                Section("字幕") {
                    selectableRow(title: "关闭",
                                  selected: presentation.engine.currentSubtitleIndex == -1) {
                        presentation.engine.setSubtitleTrack(index: -1)
                    }
                    if presentation.engine.subtitleTracks.isEmpty {
                        Text("无可用字幕")
                            .font(.caption)
                            .foregroundColor(.textSecondary)
                    } else {
                        ForEach(presentation.engine.subtitleTracks, id: \.index) { track in
                            selectableRow(title: track.name,
                                          selected: presentation.engine.currentSubtitleIndex == track.index) {
                                presentation.engine.setSubtitleTrack(index: track.index)
                            }
                        }
                    }
                }

                Section("播放列表（\(presentation.queue.count)）") {
                    ForEach(Array(presentation.queue.enumerated()), id: \.element.id) { index, item in
                        selectableRow(title: item.name,
                                      selected: index == presentation.currentQueueIndex) {
                            presentation.playAt(index: index)
                            dismiss()
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            onClosePlayback()
                        }
                    } label: {
                        Label("停止播放并退出", systemImage: "stop.fill")
                    }
                }
            }
            .navigationTitle("播放设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func selectableRow(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if selected {
                    Image(systemName: "checkmark")
                }
            }
            .foregroundColor(selected ? .accent : .textPrimary)
            .font(.system(size: 14, weight: selected ? .semibold : .regular))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func captureSnapshot() {
        snapshotMessage = "处理中…"
        presentation.captureSnapshot { ok in
            snapshotMessage = ok ? "已保存" : "失败"
        }
    }
}

// MARK: - VLC 视频视图（UIViewRepresentable）

final class VLCVideoContainerView: UIView {
    var onSizeChange: ((CGSize) -> Void)?
    private var lastSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width > 0, size.height > 0, size != lastSize else { return }
        lastSize = size
        onSizeChange?(size)
    }
}

struct VLCVideoViewRepresentable: UIViewRepresentable {
    let player: PlayerEngine

    func makeUIView(context: Context) -> VLCVideoContainerView {
        let view = VLCVideoContainerView(frame: .zero)
        view.backgroundColor = .black
        view.onSizeChange = { [weak player] size in
            DispatchQueue.main.async {
                player?.updateViewSize(size)
            }
        }
        player.mediaPlayer.drawable = view
        return view
    }

    func updateUIView(_ uiView: VLCVideoContainerView, context: Context) {
        // 每 0.5s 进度刷新都会触发 updateUIView；重复 setDrawable 会重建视频输出，
        // 导致播放卡顿/黑屏，只在 drawable 变化时赋值。
        if (player.mediaPlayer.drawable as? UIView) !== uiView {
            player.mediaPlayer.drawable = uiView
        }
    }
}
