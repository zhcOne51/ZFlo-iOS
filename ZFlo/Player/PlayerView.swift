import SwiftUI
import UIKit
#if canImport(MobileVLCKit)
import MobileVLCKit
#elseif canImport(VLCKit)
import VLCKit
#endif
import AVFoundation

/// 全屏播放器（SwiftUI + VLCKit 渲染）
/// 手势：点击显隐控制条 / 双击左右快进后退 / 上下滑音量亮度 / 左右滑 seek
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

    private enum DragAxis { case horizontal, vertical }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // VLC 视频层
            VLCVideoViewRepresentable(player: presentation.engine)
                .ignoresSafeArea()

            // 透明手势层：必须盖在 VLC 的 UIView 上，否则播放后点击会被
            // UIViewRepresentable 吞掉，控制条无法再次调出。
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .gesture(tapGesture)
                .gesture(dragGesture)
                .allowsHitTesting(true)

            // 加载态
            if presentation.engine.isBuffering {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.4)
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

            // seek 闪显
            if seekingFlash {
                VStack {
                    Spacer()
                    Text(String(format: "%02d:%02d / %02d:%02d",
                                Int(seekPreview ?? presentation.engine.currentTime) / 60,
                                Int(seekPreview ?? presentation.engine.currentTime) % 60,
                                Int(presentation.engine.duration) / 60, Int(presentation.engine.duration) % 60))
                        .font(.title3.monospacedDigit())
                        .padding(.horizontal, 20).padding(.vertical, 10)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 20))
                    Spacer().frame(height: 120)
                }
            }

            // 控制层
            if controlsVisible {
                controlsOverlay
            }
        }
        .statusBarHidden(controlsVisible)
        .onAppear {
            presentation.startPlayback()
            presentation.engine.mediaPlayer.audio?.volume = Int32(volume * 100)
            scheduleHide()
            // 防止息屏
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
        .onDisappear {
            // 只停止息屏保护；收起全屏时继续在 mini 播放条播放，
            // 真正结束播放由顶部关闭按钮 / mini bar 关闭按钮触发。
            UIApplication.shared.isIdleTimerDisabled = false
            if closeOnDisappear {
                presentation.close()
            }
        }
    }

    // MARK: - 控制层

    private var controlsOverlay: some View {
        VStack {
            topBar
            Spacer()
            bottomBar
        }
        .transition(.opacity)
    }

    private var topBar: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.title2)
                    .foregroundColor(.white)
                    .padding(10)
                    .background(.black.opacity(0.5), in: Circle())
            }
            Text(presentation.title)
                .font(.headline)
                .foregroundColor(.white)
                .lineLimit(1)
            Spacer()
            Button {
                if let img = presentation.engine.snapshot() {
                    saveSnapshot(img)
                }
            } label: {
                Image(systemName: "camera")
                    .foregroundColor(.white)
                    .padding(10)
            }
            Button {
                closePlayer()
            } label: {
                Image(systemName: "xmark")
                    .foregroundColor(.white)
                    .padding(10)
            }
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            // 进度条
            Slider(value: Binding(
                get: { presentation.engine.duration > 0 ? presentation.engine.currentTime / presentation.engine.duration : 0 },
                set: { newVal in
                    presentation.engine.seek(to: newVal * presentation.engine.duration)
                    presentation.updateNowPlaying()
                }
            ))
            .tint(.white)

            HStack {
                Text(timeString(presentation.engine.currentTime))
                Spacer()
                Text(timeString(presentation.engine.duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundColor(.white.opacity(0.8))

            HStack(spacing: 30) {
                Button { presentation.previous() } label: {
                    Image(systemName: "backward.end.fill").font(.title2)
                }
                Button { presentation.engine.seekRelative(-10) } label: {
                    Image(systemName: "gobackward.10").font(.title2)
                }
                Button {
                    presentation.toggle()
                    controlsVisible = true
                    scheduleHide()
                } label: {
                    Image(systemName: presentation.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 44))
                }
                Button { presentation.engine.seekRelative(10) } label: {
                    Image(systemName: "goforward.10").font(.title2)
                }
                Button { presentation.next() } label: {
                    Image(systemName: "forward.end.fill").font(.title2)
                }
            }
            .foregroundColor(.white)

            // 倍速
            HStack {
                ForEach([0.5, 1.0, 1.5, 2.0], id: \.self) { rate in
                    Button {
                        presentation.engine.setRate(Float(rate))
                    } label: {
                        Text("\(rate, specifier: "%.1f")x")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(
                                presentation.engine.playbackRate == Float(rate)
                                    ? Color.accent.opacity(0.4)
                                    : Color.white.opacity(0.15),
                                in: Capsule()
                            )
                    }
                }
            }
            .foregroundColor(.white)

            // 音轨/字幕
            HStack(spacing: 24) {
                if !presentation.engine.audioTracks.isEmpty {
                    Menu {
                        ForEach(presentation.engine.audioTracks, id: \.index) { track in
                            Button(track.name) {
                                presentation.engine.setAudioTrack(index: track.index)
                            }
                        }
                    } label: {
                        Label("音轨", systemImage: "speaker.wave.2")
                    }
                }
                if !presentation.engine.subtitleTracks.isEmpty {
                    Menu {
                        Button("关闭") {
                            presentation.engine.setSubtitleTrack(index: -1)
                        }
                        ForEach(presentation.engine.subtitleTracks, id: \.index) { track in
                            Button(track.name) {
                                presentation.engine.setSubtitleTrack(index: track.index)
                            }
                        }
                    } label: {
                        Label("字幕", systemImage: "captions.bubble")
                    }
                }
            }
            .font(.footnote)
            .foregroundColor(.white)
        }
        .padding(.horizontal)
        .padding(.bottom, 20)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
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
                    dragStartTime = presentation.engine.currentTime
                    dragStartVolume = volume
                    dragStartBrightness = UIScreen.main.brightness
                    lastSeekAt = 0
                }
                guard let axis = dragAxis else { return }
                let width = max(1, UIScreen.main.bounds.width)

                switch axis {
                case .horizontal:
                    let target = max(0, dragStartTime + Double(value.translation.width) / Double(width) * 120)
                    seekPreview = target
                    seekingFlash = true
                    let now = Date().timeIntervalSince1970
                    if now - lastSeekAt > 0.18 {
                        lastSeekAt = now
                        presentation.engine.seek(to: target)
                    }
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
        }
    }

    private func scheduleHide() {
        controlsTimer?.cancel()
        // 暂停/缓冲中不自动隐藏，避免用户找不到控制条
        guard presentation.engine.isPlaying else { return }
        let work = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.3)) { self.controlsVisible = false }
        }
        controlsTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    // MARK: - 截图保存

    private func saveSnapshot(_ image: UIImage) {
        UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
    }

    private func timeString(_ seconds: Double) -> String {
        let s = Int(seconds)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

// MARK: - VLC 视频视图（UIViewRepresentable）

struct VLCVideoViewRepresentable: UIViewRepresentable {
    let player: PlayerEngine

    func makeUIView(context: Context) -> UIView {
        // VLC 渲染视图直接作为 drawable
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

