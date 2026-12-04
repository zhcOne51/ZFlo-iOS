import SwiftUI
import UIKit
#if canImport(MobileVLCKit)
import MobileVLCKit
#elseif canImport(VLCKit)
import VLCKit
#endif
import AVFoundation

/// 全屏播放器：布局照抄手机网页版 PlayerView.jsx + app.css
/// 顶栏：返回箭头 + 标题（渐变背景）
/// 底栏：进度轨道（缓冲/已播/圆点）→ 左时间 / 中(快退·播放·快进) / 右(倍速·工具·横屏)
/// 工具面板：静音/画面比例/截图/音轨/字幕/播放列表/设置；倍速弹菜单
/// 手势：单击显隐 / 双击左右±10s / 横滑 seek / 竖滑左音量右亮度
struct PlayerView: View {
    @ObservedObject var presentation: PlayerPresentation
    var closeOnDisappear: Bool = false
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) var dismiss

    @State private var controlsVisible = true
    @State private var controlsTimer: DispatchWorkItem?
    @State private var volume: Double = 0.7
    @State private var brightness: Double = UIScreen.main.brightness
    @State private var seekingFlash = false
    @State private var dragAxis: DragAxis?
    @State private var dragStartTime: Double = 0
    @State private var dragStartVolume: Double = 0.7
    @State private var dragStartBrightness: Double = UIScreen.main.brightness
    @State private var seekPreview: Double?
    @State private var lastSeekAt: TimeInterval = 0
    @State private var speedMenuOpen = false
    @State private var toolsPanelOpen = false
    @State private var activeTool: Tool?
    @State private var muted = false
    @State private var scrubbing = false
    @State private var scrubTime: Double = 0

    private enum DragAxis { case horizontal, vertical }
    private enum Tool { case audio, subtitle, queue, aspect, settings }

    private let speedRates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2, 2.5, 3]
    private let aspectOptions = [("auto", "自动"), ("16:9", "16:9"), ("4:3", "4:3"), ("fill", "填充")]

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
                .allowsHitTesting(true)

            // 暂停时的居中播放按钮（液态玻璃圆形）
            if !presentation.isPlaying && !presentation.engine.isBuffering && presentation.engine.errorMessage == nil {
                Button {
                    presentation.toggle()
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 28))
                        .foregroundColor(.white)
                        .frame(width: 68, height: 68)
                        .glassEffect(.regular.interactive(), in: .circle)
                }
            }

            // seek 闪显（对齐 .gesture-hint）
            if seekingFlash {
                VStack {
                    Spacer()
                    Text("\(Formatters.duration(seekPreview ?? presentation.displayTime)) / \(Formatters.duration(presentation.engine.duration))")
                        .font(.title3.monospacedDigit())
                        .foregroundColor(.white)
                        .padding(.horizontal, 20).padding(.vertical, 10)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 20))
                    Spacer().frame(height: 120)
                }
                .allowsHitTesting(false)
            }

            // 加载态（对齐 .p-loading）
            if presentation.engine.isBuffering {
                VStack(spacing: 12) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.3)
                    Text("正在加载…")
                        .font(.system(size: 14))
                        .foregroundColor(.white)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.4))
                .allowsHitTesting(false)
            }

            // 错误态
            if let err = presentation.engine.errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundColor(.yellow)
                    Text(err)
                        .font(.callout)
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("重试") { presentation.retry() }
                            .buttonStyle(.bordered)
                        Button("关闭") { closePlayer() }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding()
            }

            // 控制层（对齐 .p-header / .p-controls，显隐带过渡）
            if controlsVisible {
                VStack {
                    topBar
                    Spacer()
                    bottomBar
                }
                .transition(.opacity)
            }

            // 倍速菜单（对齐 .speed-menu）
            if speedMenuOpen {
                speedMenu
            }

            // 工具面板（对齐 .tools-panel）
            if toolsPanelOpen {
                toolsPanel
            }
        }
        .statusBarHidden(controlsVisible)
        .onAppear {
            presentation.startPlayback()
            presentation.engine.mediaPlayer.audio?.volume = Int32(volume * 100)
            scheduleHide()
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onChange(of: presentation.engine.isPlaying) { _, playing in
            if playing {
                scheduleHide()
            } else {
                controlsTimer?.cancel()
                withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = true }
            }
        }
        .onChange(of: presentation.aspectMode) { _, mode in
            presentation.engine.setAspectMode(mode)
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            if closeOnDisappear {
                presentation.close()
            }
        }
    }

    // MARK: - 顶栏（对齐 .p-header：返回箭头 + 标题，顶部黑色渐变）

    private var topBar: some View {
        HStack(spacing: 4) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            Text(presentation.title)
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.white)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
            Button {
                if let img = presentation.engine.snapshot() {
                    UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                }
            } label: {
                Image(systemName: "camera")
                    .font(.system(size: 16))
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            Button { closePlayer() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16))
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 24)
        .background(
            LinearGradient(colors: [Color.black.opacity(0.45), .clear],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
        )
    }

    // MARK: - 底栏（对齐 .p-controls：进度轨道 + prow 三段）

    private var bottomBar: some View {
        VStack(spacing: 6) {
            // 进度轨道（对齐 .pbar：4px 轨道 + accent 已播 + 圆点）
            GeometryReader { geo in
                let total = max(1, presentation.engine.duration)
                let progress = scrubbing ? scrubTime : presentation.displayTime
                let pct = min(1, max(0, progress / total))
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.25)).frame(height: 4)
                    Capsule().fill(Color.accent).frame(width: geo.size.width * pct, height: 4)
                    Circle()
                        .fill(Color.accent)
                        .frame(width: 14, height: 14)
                        .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                        .offset(x: geo.size.width * pct - 7)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            // 拖动只更新预览时间，不驱动 VLC：连续 seek 会把播放器卡死
                            scrubbing = true
                            let x = min(max(0, value.location.x), geo.size.width)
                            scrubTime = Double(x / geo.size.width) * total
                        }
                        .onEnded { value in
                            let x = min(max(0, value.location.x), geo.size.width)
                            let target = Double(x / geo.size.width) * total
                            scrubTime = target
                            presentation.engine.seek(to: target)
                            // 松手后短暂保持预览值，等 VLC 应用新位置再回到实时进度
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                scrubbing = false
                            }
                        }
                )
            }
            .frame(height: 28)
            .padding(.horizontal, 2)

            // prow：左时间 / 中(快退·播放·快进) / 右(倍速·工具·横屏)
            HStack {
                Text("\(Formatters.duration(presentation.displayTime)) / \(Formatters.duration(presentation.engine.duration))")
                    .font(.system(size: 13).monospacedDigit())
                    .foregroundColor(.white.opacity(0.9))
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 6) {
                    Button { seekBy(-10) } label: {
                        Image(systemName: "gobackward.10")
                            .font(.system(size: 20))
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                    Button {
                        presentation.toggle()
                        controlsVisible = true
                        scheduleHide()
                    } label: {
                        Image(systemName: presentation.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 24))
                            .foregroundColor(.white)
                            .frame(width: 52, height: 52)
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                    Button { seekBy(10) } label: {
                        Image(systemName: "goforward.10")
                            .font(.system(size: 20))
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                }

                HStack(spacing: 6) {
                    Button {
                        speedMenuOpen.toggle()
                        toolsPanelOpen = false
                        activeTool = nil
                    } label: {
                        Text(rateLabel)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(minWidth: 44, minHeight: 36)
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    Button {
                        toolsPanelOpen.toggle()
                        activeTool = nil
                        speedMenuOpen = false
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 18))
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 24)
        .padding(.bottom, 12)
        .background(
            LinearGradient(colors: [.clear, Color.black.opacity(0.6)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private var rateLabel: String {
        let r = presentation.engine.playbackRate
        return r == floor(r) ? "\(Int(r))x" : String(format: "%gx", r)
    }

    // MARK: - 倍速菜单（对齐 .speed-menu）

    private var speedMenu: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                VStack(spacing: 0) {
                    ForEach(speedRates, id: \.self) { rate in
                        Button {
                            presentation.engine.setRate(rate)
                            speedMenuOpen = false
                        } label: {
                            Text(rate == floor(rate) ? "\(Int(rate))x" : String(format: "%gx", rate))
                                .font(.system(size: 14, weight: presentation.engine.playbackRate == rate ? .semibold : .regular))
                                .foregroundColor(presentation.engine.playbackRate == rate ? .accent : .white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(presentation.engine.playbackRate == rate ? Color.white.opacity(0.08) : .clear)
                        }
                    }
                }
                .frame(width: 96)
                .glassEffect(.regular, in: .rect(cornerRadius: 16))
                .padding(.trailing, 16)
                .padding(.bottom, 104)
            }
        }
        .background(Color.clear.contentShape(Rectangle()).onTapGesture { speedMenuOpen = false })
    }

    // MARK: - 工具面板（对齐 .tools-panel）

    private var toolsPanel: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                VStack(spacing: 0) {
                    // 标题栏
                    HStack {
                        if activeTool != nil {
                            Button { activeTool = nil } label: {
                                Image(systemName: "chevron.left")
                                    .foregroundColor(.white)
                                    .frame(width: 38, height: 38)
                            }
                        }
                        Text(toolTitle)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            toolsPanelOpen = false
                            activeTool = nil
                        } label: {
                            Image(systemName: "xmark")
                                .foregroundColor(.white)
                                .frame(width: 38, height: 38)
                        }
                    }
                    .padding(.horizontal, 6)
                    .frame(minHeight: 46)

                    Divider().background(Color.white.opacity(0.08))

                    ScrollView {
                        if let tool = activeTool {
                            toolDetail(tool)
                        } else {
                            toolRoot
                        }
                    }
                    .frame(maxHeight: 320)
                }
                .frame(width: 300)
                .glassEffect(.regular, in: .rect(cornerRadius: 22))
                .padding(.trailing, 12)
                .padding(.bottom, 108)
            }
        }
        .background(Color.clear.contentShape(Rectangle()).onTapGesture {
            toolsPanelOpen = false
            activeTool = nil
        })
    }

    private var toolTitle: String {
        switch activeTool {
        case .none: return "播放工具"
        case .audio: return "音轨"
        case .subtitle: return "字幕"
        case .queue: return "播放列表"
        case .aspect: return "画面比例"
        case .settings: return "播放设置"
        }
    }

    // 工具面板根（对齐 .tools-grid + .tools-sections）
    private var toolRoot: some View {
        VStack(spacing: 0) {
            // 三列快捷瓦片
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 6) {
                toolTile(icon: muted ? "speaker.slash" : "speaker.wave.2", title: muted ? "取消静音" : "静音") {
                    muted.toggle()
                    presentation.engine.mediaPlayer.audio?.volume = muted ? 0 : Int32(volume * 100)
                }
                toolTile(icon: "camera", title: "截图") {
                    if let img = presentation.engine.snapshot() {
                        UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                    }
                }
                toolTile(icon: "aspectratio", title: "画面比例") { activeTool = .aspect }
            }
            .padding(8)

            toolRow(icon: "captions.bubble", title: "字幕") { activeTool = .subtitle }
            toolRow(icon: "speaker.wave.2", title: "音轨") { activeTool = .audio }
            toolRow(icon: "list.bullet", title: "播放列表") { activeTool = .queue }
            toolRow(icon: "gearshape", title: "播放设置") { activeTool = .settings }
        }
    }

    @ViewBuilder
    private func toolDetail(_ tool: Tool) -> some View {
        switch tool {
        case .audio:
            ForEach(presentation.engine.audioTracks, id: \.index) { track in
                selectableRow(title: track.name, selected: presentation.engine.currentAudioIndex == track.index) {
                    presentation.engine.setAudioTrack(index: track.index)
                }
            }
            if presentation.engine.audioTracks.isEmpty {
                Text("无可用音轨").foregroundColor(.white.opacity(0.5)).font(.caption).padding()
            }
        case .subtitle:
            selectableRow(title: "关闭", selected: presentation.engine.currentSubtitleIndex == -1) {
                presentation.engine.setSubtitleTrack(index: -1)
            }
            ForEach(presentation.engine.subtitleTracks, id: \.index) { track in
                selectableRow(title: track.name, selected: presentation.engine.currentSubtitleIndex == track.index) {
                    presentation.engine.setSubtitleTrack(index: track.index)
                }
            }
        case .queue:
            ForEach(Array(presentation.queue.enumerated()), id: \.element.id) { index, item in
                selectableRow(title: item.name, selected: index == presentation.currentQueueIndex) {
                    presentation.playAt(index: index)
                    toolsPanelOpen = false
                }
            }
        case .aspect:
            ForEach(aspectOptions, id: \.0) { key, label in
                selectableRow(title: label, selected: presentation.aspectMode == key) {
                    presentation.aspectMode = key
                }
            }
        case .settings:
            VStack(alignment: .leading, spacing: 10) {
                Text("双击快进/后退：±10 秒")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.7))
                Text("横滑：快进退；竖滑：左音量 / 右亮度")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.7))
                Text("倍速：点底栏右侧 \(rateLabel)")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.7))
            }
            .padding()
        }
    }

    private func toolTile(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 20))
                Text(title).font(.system(size: 11))
            }
            .foregroundColor(.white.opacity(0.94))
            .frame(maxWidth: .infinity, minHeight: 62)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private func toolRow(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                Text(title).frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.system(size: 12))
            }
            .foregroundColor(.white)
            .font(.system(size: 14))
            .padding(.horizontal, 8)
            .frame(minHeight: 40)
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
            .foregroundColor(selected ? .accent : .white)
            .font(.system(size: 14, weight: selected ? .semibold : .regular))
            .padding(.horizontal, 10)
            .frame(minHeight: 38)
            .background(selected ? Color.white.opacity(0.08) : .clear)
        }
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
                    dragStartVolume = volume
                    dragStartBrightness = UIScreen.main.brightness
                    lastSeekAt = 0
                }
                guard let axis = dragAxis else { return }
                let width = max(1, UIScreen.main.bounds.width)

                switch axis {
                case .horizontal:
                    // 横滑只更新预览，松手才 seek：连续驱动 VLC 会卡死+弹回
                    let target = max(0, dragStartTime + Double(value.translation.width) / Double(width) * 120)
                    seekPreview = target
                    seekingFlash = true
                case .vertical:
                    let dy = Double(value.translation.height)
                    if value.location.x < width / 2 {
                        volume = min(1, max(0, dragStartVolume - dy / 600))
                        presentation.engine.mediaPlayer.audio?.volume = Int32(volume * 100)
                    } else {
                        brightness = min(1, max(0, dragStartBrightness - dy / 600))
                        UIScreen.main.brightness = brightness
                    }
                }
                scheduleHide()
            }
            .onEnded { _ in
                if dragAxis == .horizontal, let target = seekPreview {
                    presentation.engine.seek(to: target)
                }
                dragAxis = nil
                seekPreview = nil
                lastSeekAt = 0
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { seekingFlash = false }
                scheduleHide()
            }
    }

    private func closePlayer() {
        presentation.close()
        onClose?()
        dismiss()
    }

    private func handleDoubleTap(at location: CGPoint) {
        let width = max(1, UIScreen.main.bounds.width)
        controlsVisible = true
        if location.x < width * 0.33 {
            seekBy(-10)
        } else if location.x > width * 0.66 {
            seekBy(10)
        } else {
            presentation.toggle()
        }
        scheduleHide()
    }

    private func seekBy(_ delta: Double) {
        presentation.engine.seekRelative(delta)
        seekingFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { seekingFlash = false }
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) { controlsVisible.toggle() }
        if controlsVisible {
            scheduleHide()
        } else {
            controlsTimer?.cancel()
            speedMenuOpen = false
            toolsPanelOpen = false
            activeTool = nil
        }
    }

    private func scheduleHide() {
        controlsTimer?.cancel()
        guard presentation.engine.isPlaying else { return }
        let work = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.3)) { self.controlsVisible = false }
        }
        controlsTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }
}

// MARK: - VLC 视频视图（UIViewRepresentable）

struct VLCVideoViewRepresentable: UIViewRepresentable {
    let player: PlayerEngine

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .black
        player.mediaPlayer.drawable = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        // 每 0.5s 进度刷新都会触发 updateUIView；重复 setDrawable 会重建视频输出，
        // 导致播放卡顿/黑屏，只在 drawable 变化时赋值。
        if (player.mediaPlayer.drawable as? UIView) !== uiView {
            player.mediaPlayer.drawable = uiView
        }
    }
}
