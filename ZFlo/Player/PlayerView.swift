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
    @State private var gestureBasis: Double = 0
    @State private var lastDragX: CGFloat = 0
    @State private var seekingFlash = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // VLC 视频层（单击显隐 / 双击快进，用 exclusive 避免双击误触单击）
            VLCVideoViewRepresentable(player: presentation.engine)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .gesture(
                    TapGesture(count: 2).onEnded { doubleTap() }
                        .exclusively(before: TapGesture(count: 1).onEnded { toggleControls() })
                )
                .gesture(dragGesture)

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
                                Int(presentation.engine.currentTime) / 60, Int(presentation.engine.currentTime) % 60,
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
                Button { presentation.toggle() } label: {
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

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                scheduleHide()
                if lastDragX == 0 { lastDragX = value.translation.width; return }
                let deltaX = value.translation.width - lastDragX
                lastDragX = value.translation.width

                // 左右滑 seek（宽手势，>20px 才触发）
                if abs(value.translation.width) > abs(value.translation.height) * 1.5 {
                    let seekDelta = Double(deltaX) / UIScreen.main.bounds.width * 120
                    presentation.engine.seekRelative(seekDelta)
                    seekingFlash = true
                } else if abs(value.translation.height) > abs(value.translation.width) * 1.5 {
                    // 上下滑音量/亮度：左半屏音量，右半屏亮度
                    let deltaY = value.translation.height
                    if value.location.x < UIScreen.main.bounds.width / 2 {
                        volume = min(1, max(0, 0.7 - deltaY / 600))
                        presentation.engine.mediaPlayer.audio?.volume = Int32(volume * 100)
                    } else {
                        brightness = min(1, max(0, UIScreen.main.brightness - deltaY / 600))
                        UIScreen.main.brightness = brightness
                    }
                }
            }
            .onEnded { _ in
                lastDragX = 0
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { seekingFlash = false }
                scheduleHide()
            }
    }

    private func closePlayer() {
        presentation.close()
        onClose?()
        dismiss()
    }

    private func doubleTap() {
        // 双击：快进 10s（简化；左右侧区分见 dragGesture）
        presentation.engine.seekRelative(10)
        seekingFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { seekingFlash = false }
        scheduleHide()
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) { controlsVisible.toggle() }
        if controlsVisible { scheduleHide() }
    }

    private func scheduleHide() {
        controlsTimer?.cancel()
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

