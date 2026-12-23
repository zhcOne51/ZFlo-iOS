import SwiftUI
import UIKit
#if canImport(MobileVLCKit)
import MobileVLCKit
#elseif canImport(VLCKit)
import VLCKit
#endif
import AVFoundation

/// 全屏播放器（iOS 26 原生 Liquid Glass 按钮 + UIKit 手势层，手势绝不抢按钮点击）
/// 顶栏：∨ 收起为 mini（后台继续播） · 标题 · 收藏 · ⋯ 播放设置 · × 停止并退出
/// 底栏：进度条（拖动预览）+ 时间/时长；上一集 · 快退10s · 播放/暂停 · 快进10s · 下一集 · 倍速
struct PlayerView: View {
    @ObservedObject var presentation: PlayerPresentation
    var closeOnDisappear: Bool = false
    var onMinimize: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var appState: AppState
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
    @AppStorage("zflo.playerDoubleTapSeekEnabled") private var doubleTapSeekEnabled = true
    /// 长按临时 2 倍速前的状态：松手后恢复原倍速与播放/暂停状态
    @State private var longPressSavedRate: Float? = nil
    @State private var longPressWasPlaying = false
    @State private var fullscreenMode: PlayerFullscreenMode = .autoRotate

    private enum DragAxis { case horizontal, vertical }
    private let speedRates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2, 2.5, 3]

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VLCVideoViewRepresentable(player: presentation.engine)
                .ignoresSafeArea()

            // UIKit 手势层：盖在视频上、控制层下方；触摸落在按钮(UIControl)上时直接放行
            PlayerGestureOverlay(
                onSingleTap: {
                    toggleControls()
                },
                onDoubleTap: { location in
                    handleDoubleTap(at: location)
                },
                onLongPressChange: { pressing in
                    handleLongPressSpeed(pressing)
                },
                onPanBegin: { location in
                    handlePanBegin(at: location)
                },
                onPanChange: { translation, location, viewSize in
                    handlePanChange(translation: translation, at: location, viewSize: viewSize)
                },
                onPanEnd: {
                    handlePanEnd()
                },
                doubleTapEnabled: doubleTapSeekEnabled,
                topBarHeight: 86,
                bottomBarHeight: 152,
                controlsAreVisible: controlsVisible
            )
            .ignoresSafeArea()

            // 暂停且隐藏控制栏时提供居中大播放键
            if !presentation.isPlaying && !presentation.engine.isBuffering
                && presentation.engine.errorMessage == nil && !controlsVisible {
                Button {
                    presentation.toggle()
                    showControlsTemporarily()
                } label: {
                    Image(systemName: presentation.engine.isEnded ? "arrow.counterclockwise" : "play.fill")
                        .font(.system(size: 28, weight: .bold))
                        .frame(width: 72, height: 72)
                        .contentShape(Circle())
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("继续播放")
            }

            if let hud {
                hudOverlayView(hud)
            }

            if presentation.engine.isBuffering && presentation.engine.errorMessage == nil {
                loadingView
                    .zIndex(1)
            }

            if let err = presentation.engine.errorMessage {
                errorView(err)
            }

            if controlsVisible {
                VStack(spacing: 0) {
                    topBar
                    Spacer(minLength: 0)
                    bottomBar
                }
                .transition(.opacity)
            }

            if speedMenuOpen {
                speedMenuOverlay
            }
        }
        .statusBarHidden(true)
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
        .onReceive(NotificationCenter.default.publisher(for: .zfloPlayerWindowVisibilityChanged)) { _ in
            if PlayerWindowController.shared.isVisible {
                controlsVisible = true
                scheduleAutoHide()
            } else {
                cancelAutoHide()
                cancelHUD()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .zfloFullscreenModeChanged)) { _ in
            fullscreenMode = PlayerWindowController.shared.fullscreenMode
        }
        .sheet(isPresented: $showingTools) {
            PlayerToolsSheet(presentation: presentation)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(.dark)
        }
        .onDisappear {
            restoreLongPressIfNeeded()
            cancelAutoHide()
            cancelHUD()
            // 窗口隐藏（收起 mini）也会触发 onDisappear：只在真正关闭会话时还原亮度和熄屏
            if presentation.isClosed {
                UIScreen.main.brightness = initialBrightness
                UIApplication.shared.isIdleTimerDisabled = false
            }
            if closeOnDisappear {
                presentation.close()
            } else if !presentation.isClosed {
                presentation.engine.saveProgress()
            }
        }
    }

    // MARK: - 顶栏

    private var topBar: some View {
        HStack(spacing: 10) {
            // ∨ 收起为 mini 播放条：后台继续播放，点底部 mini 条再展开
            Button {
                minimizePlayer()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 16, weight: .bold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("收起为小窗播放")

            Text(presentation.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)

            let fav = favorites.isFavorite(presentation.currentVideo)
            Button {
                toggleFavorite()
            } label: {
                Image(systemName: fav ? "star.fill" : "star")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(fav ? Color.favorite : Color.white)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel(fav ? "取消收藏" : "收藏")

            Button {
                speedMenuOpen = false
                showingTools = true
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .bold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("播放设置")

            // × 停止并彻底退出播放器（关闭 mini 条）
            Button {
                closePlayer()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("停止并退出播放")
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 24)
        .background(
            LinearGradient(colors: [Color.black.opacity(0.6), .clear],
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
                externalPreview: seekPreview,
                onSeek: { target in
                    presentation.seek(to: target)
                    showHUD(icon: "arrow.left.and.right",
                            text: "\(timeText(target)) / \(Formatters.duration(presentation.engine.duration))",
                            duration: 0.8)
                },
                onScrubbingChanged: { value in
                    scrubbing = value
                }
            )

            // 控制按钮行：纯 HStack（不再用 ZStack 叠放导致按钮互相遮挡）
            HStack(spacing: 10) {
                if presentation.queue.count > 1 {
                    glassIcon("backward.end.fill", label: "上一集") {
                        presentation.previousOrRestart()
                        scheduleAutoHide()
                    }
                }

                glassIcon("gobackward.10", label: "快退 10 秒") {
                    seek(by: -10)
                }

                // 播放 / 暂停：使用 prominent 玻璃突出主按钮
                Button {
                    presentation.toggle()
                    // 播放状态变化由 .onChange(of: presentation.isPlaying) 统一处理显隐
                    if presentation.engine.isPlaying { scheduleAutoHide() } else { cancelAutoHide() }
                } label: {
                    Image(systemName: playIcon)
                        .font(.system(size: 22, weight: .bold))
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
                .tint(Color.accent)
                .accessibilityLabel(presentation.isPlaying ? "暂停" : (presentation.engine.isEnded ? "重播" : "播放"))

                glassIcon("goforward.10", label: "快进 10 秒") {
                    seek(by: 10)
                }

                if presentation.queue.count > 1 {
                    glassIcon("forward.end.fill", label: "下一集") {
                        presentation.next()
                        scheduleAutoHide()
                    }
                }

                Spacer(minLength: 8)

                // 倍速胶囊按钮
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { speedMenuOpen.toggle() }
                } label: {
                    Text(rateLabel)
                        .font(.system(size: 14, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 24)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .accessibilityLabel("播放速度 \(rateLabel)")

                // 全屏按钮：横屏视频进入横屏全屏，竖屏视频进入竖屏全屏；再次点击退出全屏恢复自动旋转
                Button {
                    toggleFullscreenMode()
                } label: {
                    Image(systemName: isFullscreenLocked ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 16, weight: .bold))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel(isFullscreenLocked ? "退出全屏" : "全屏观看")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 24)
        .padding(.bottom, 10)
        .background(
            LinearGradient(colors: [.clear, Color.black.opacity(0.82)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private var playIcon: String {
        if presentation.engine.isEnded { return "arrow.counterclockwise" }
        return presentation.isPlaying ? "pause.fill" : "play.fill"
    }

    private var isFullscreenLocked: Bool {
        fullscreenMode != .autoRotate
    }

    private func toggleFullscreenMode() {
        speedMenuOpen = false
        if fullscreenMode != .autoRotate {
            PlayerWindowController.shared.exitFullscreen()
        } else {
            let size = presentation.engine.mediaPlayer.videoSize
            if size.width > 0, size.height > 0 {
                PlayerWindowController.shared.enterFullscreen(videoSize: size)
            } else {
                // 尺寸还没出来时按当前界面方向兜底（普通竖屏窗口下一般先按横屏处理，尺寸出来后自动纠正）
                PlayerWindowController.shared.enterFullscreen(videoSize: CGSize(width: 16, height: 9))
            }
        }
        scheduleAutoHide()
    }

    private var rateLabel: String {
        rateLabel(for: presentation.engine.playbackRate)
    }

    private func rateLabel(for rate: Float) -> String {
        rate == floor(rate) ? "\(Int(rate))x" : String(format: "%gx", rate)
    }

    private func glassIcon(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel(label)
    }

    // MARK: - 加载 / 错误

    private var loadingView: some View {
        VStack(spacing: 10) {
            ProgressView()
                .tint(.white)
                .scaleEffect(1.2)
            Text("加载中…")
                .font(.system(size: 13))
                .foregroundColor(.white.opacity(0.9))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .transition(.opacity)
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
                    .buttonStyle(.glass)
                Button("关闭") { closePlayer() }
                    .buttonStyle(.glassProminent)
            }
        }
        .padding(24)
        .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal, 24)
    }

    // MARK: - HUD

    private func hudOverlayView(_ hud: PlayerHUD) -> some View {
        VStack {
            if hud.placement == .top {
                hudView(hud).padding(.top, 88)
            } else {
                Spacer(minLength: 0)
                hudView(hud)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: hud.placement == .top ? .top : .center)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .zIndex(10)
    }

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
        .background(Color.black.opacity(0.6), in: Capsule())
        .allowsHitTesting(false)
    }

    private func showHUD(icon: String, text: String, duration: Double = 0.8, placement: PlayerHUD.Placement = .center) {
        hudTimer?.cancel()
        hud = PlayerHUD(icon: icon, text: text, placement: placement)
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

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 0), GridItem(.flexible(), spacing: 0)], spacing: 0) {
                ForEach(speedRates, id: \.self) { rate in
                    let selected = presentation.engine.playbackRate == rate
                    Button {
                        presentation.setRate(rate)
                        withAnimation(.easeOut(duration: 0.15)) { speedMenuOpen = false }
                        showHUD(icon: "speedometer", text: "倍速 \(rateLabel(for: rate))", duration: 0.7)
                    } label: {
                        HStack(spacing: 4) {
                            Text(rateLabel(for: rate))
                                .font(.system(size: 14, weight: selected ? .semibold : .regular))
                            if selected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                        }
                        .foregroundColor(selected ? .accent : .white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(selected ? Color.white.opacity(0.14) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(width: 164)
            .padding(.vertical, 6)
            .background(Color(white: 0.12).opacity(0.94), in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.14)))
            .padding(.trailing, 16)
            .padding(.bottom, 118)
        }
        .transition(.opacity)
    }

    // MARK: - 手势回调（UIKit 层派发）

    private func handleDoubleTap(at location: CGPoint) {
        guard doubleTapSeekEnabled else { return }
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

    private func handleLongPressSpeed(_ pressing: Bool) {
        if pressing {
            guard longPressSavedRate == nil else { return }
            longPressSavedRate = presentation.engine.playbackRate
            longPressWasPlaying = presentation.engine.isPlaying
            speedMenuOpen = false
            presentation.setRate(2.0)
            if !longPressWasPlaying {
                presentation.engine.resume()
            }
            cancelAutoHide()
            TopSpeedBadge.shared.show(text: "2倍速播放中", autoHideAfter: 1.0)
        } else if let saved = longPressSavedRate {
            longPressSavedRate = nil
            presentation.setRate(saved)
            if !longPressWasPlaying {
                presentation.engine.pause()
            }
            TopSpeedBadge.shared.dismissNow()
            scheduleAutoHide()
        }
    }

    private func restoreLongPressIfNeeded() {
        TopSpeedBadge.shared.dismissNow()
        guard let saved = longPressSavedRate else { return }
        longPressSavedRate = nil
        presentation.setRate(saved)
        if !longPressWasPlaying {
            presentation.engine.pause()
        }
    }

    private func handlePanBegin(at location: CGPoint) {
        // 若长按正在进行中，忽略横滑 seek 开始
        if longPressSavedRate != nil { return }
        dragAxis = nil
        speedMenuOpen = false
        cancelAutoHide()
    }

    private func handlePanChange(translation: CGSize, at location: CGPoint, viewSize: CGSize) {
        // 与网页端 PlayerView.jsx onTouchMove 完全一致的规则
        if dragAxis == nil {
            let dx = translation.width
            let dy = translation.height
            guard abs(dx) > 12 || abs(dy) > 12 else { return }
            if abs(dy) > 12, abs(dy) > abs(dx) * 1.5 {
                dragAxis = .vertical
            } else if abs(dx) > 12, abs(dx) > abs(dy) * 1.5 {
                dragAxis = .horizontal
            } else {
                return
            }
            dragStartTime = presentation.displayTime
            dragStartVolume = presentation.engine.volume
            dragStartBrightness = UIScreen.main.brightness
            cancelAutoHide()
        }
        guard let axis = dragAxis else { return }
        let width = max(1, viewSize.width > 10 ? viewSize.width : max(viewSize.height, UIScreen.main.bounds.width))
        let height = max(1, viewSize.height > 10 ? viewSize.height : UIScreen.main.bounds.height)

        switch axis {
        case .horizontal:
            let duration = presentation.engine.duration
            let sw = max(200, width)
            // 网页端公式：span = max(dur / 4, 30)，滑满一屏宽度 = 快进总时长的 1/4（最少 30 秒）
            let span = max(duration / 4, 30)
            let rate = span / sw
            var target = max(0, dragStartTime + Double(translation.width) * rate)
            if duration > 1 { target = min(target, max(0, duration - 0.5)) }
            seekPreview = target
            let diffSec = Int(abs(target - dragStartTime).rounded())
            showHUD(icon: target >= dragStartTime ? "goforward" : "gobackward",
                    text: "\(Formatters.duration(target)) / \(Formatters.duration(duration > 0 ? duration : nil)) (\(diffSec)s)",
                    duration: 10, placement: .top)
        case .vertical:
            // 网页端：左半屏亮度、右半屏音量；纵向滑满 70% 屏高 = 0→100% 变化
            let dy = Double(translation.height)
            let delta = -dy / max(1.0, Double(height) * 0.7)
            if location.x < width / 2 {
                let newBrightness = min(1, max(0.05, dragStartBrightness + delta))
                UIScreen.main.brightness = newBrightness
                showHUD(icon: "sun.max.fill",
                        text: "亮度 \(Int(newBrightness * 100))%",
                        duration: 10, placement: .top)
            } else {
                let newVolume = min(1, max(0, dragStartVolume + delta))
                presentation.setVolume(newVolume)
                showHUD(icon: newVolume <= 0.001 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                        text: "音量 \(Int(newVolume * 100))%",
                        duration: 10, placement: .top)
            }
        }
    }

    private func handlePanEnd() {
        if dragAxis == .horizontal, let target = seekPreview {
            seekPreview = nil
            presentation.seek(to: target)
            cancelHUD()
            scheduleAutoHide()
        } else {
            seekPreview = nil
            if hud != nil { cancelHUD() }
            scheduleAutoHide()
        }
        dragAxis = nil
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

    private func showControlsTemporarily() {
        withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = true }
        scheduleAutoHide()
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
        scheduleAutoHide()
    }

    private func minimizePlayer() {
        restoreLongPressIfNeeded()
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
        restoreLongPressIfNeeded()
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
    enum Placement { case center, top }
    let icon: String
    let text: String
    var placement: Placement = .center
}

/// 长按倍速顶部原生角标：直接挂在当前前台 window 上，绝对定位于屏幕顶部居中（不受 SwiftUI ZStack 布局影响）
final class TopSpeedBadge {
    static let shared = TopSpeedBadge()
    private var container: UIView?
    private var hideWork: DispatchWorkItem?

    func show(text: String, autoHideAfter: TimeInterval) {
        DispatchQueue.main.async {
            self.hideWork?.cancel()
            self.container?.removeFromSuperview()
            self.container = nil

            guard let window = self.targetWindow() else { return }
            let width: CGFloat = 160
            let height: CGFloat = 38
            let screenW = window.bounds.width
            // 屏幕上方：紧贴顶部安全区下沿（若控制栏可见也位于顶栏下沿附近的最上方区域，但此处直接放顶部 18pt 处最醒目）
            let topY = max(window.safeAreaInsets.top, 20) + 10
            let box = UIView(frame: CGRect(x: (screenW - width) / 2, y: topY, width: width, height: height))
            box.backgroundColor = UIColor.black.withAlphaComponent(0.72)
            box.layer.cornerRadius = height / 2
            box.clipsToBounds = true
            box.isUserInteractionEnabled = false

            let icon = UIImageView(image: UIImage(systemName: "forward.fill"))
            icon.tintColor = .white
            icon.contentMode = .scaleAspectFit
            icon.frame = CGRect(x: 22, y: 11, width: 16, height: 16)
            box.addSubview(icon)

            let label = UILabel(frame: CGRect(x: 44, y: 0, width: width - 48, height: height))
            label.text = text
            label.textColor = .white
            label.font = .systemFont(ofSize: 14, weight: .medium)
            label.textAlignment = .left
            box.addSubview(label)

            box.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleBottomMargin]
            window.addSubview(box)
            window.bringSubviewToFront(box)
            self.container = box

            let work = DispatchWorkItem { [weak self] in
                self?.dismissNow()
            }
            self.hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + autoHideAfter, execute: work)
        }
    }

    func dismissNow() {
        hideWork?.cancel()
        hideWork = nil
        container?.removeFromSuperview()
        container = nil
    }

    private func targetWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        // 优先取播放器 VC 所在的 window（前台全屏模态 window）
        for scene in scenes where scene.activationState == .foregroundActive {
            if let key = scene.windows.first(where: { $0.isKeyWindow }), key.rootViewController != nil {
                return key
            }
        }
        for scene in scenes {
            if let visible = scene.windows.last(where: { !$0.isHidden }), visible.rootViewController != nil {
                return visible
            }
        }
        return nil
    }
}

// MARK: - UIKit 手势识别层（核心：绝不拦截 UIButton / UIControl 的触摸）

final class PlayerGestureUIView: UIView, UIGestureRecognizerDelegate {
    var onSingleTap: (() -> Void)?
    var onDoubleTap: ((CGPoint) -> Void)?
    var onLongPressChange: ((Bool) -> Void)?
    var onPanBegin: ((CGPoint) -> Void)?
    var onPanChange: ((CGSize, CGPoint, CGSize) -> Void)?
    var onPanEnd: (() -> Void)?

    private lazy var singleTap: UITapGestureRecognizer = {
        let g = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        g.numberOfTapsRequired = 1
        g.delegate = self
        return g
    }()

    private lazy var doubleTap: UITapGestureRecognizer = {
        let g = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        g.numberOfTapsRequired = 2
        g.delegate = self
        return g
    }()

    private lazy var longPress: UILongPressGestureRecognizer = {
        let g = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        g.minimumPressDuration = 0.35
        g.allowableMovement = 12
        g.numberOfTouchesRequired = 1
        g.cancelsTouchesInView = true
        g.delegate = self
        return g
    }()

    private lazy var pan: UIPanGestureRecognizer = {
        let g = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        g.minimumNumberOfTouches = 1
        g.maximumNumberOfTouches = 1
        g.delegate = self
        return g
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        singleTap.require(toFail: doubleTap)
        // pan 绝不能 require(toFail: doubleTap)：否则横滑必须等手指抬起才触发，seek 失效
        addGestureRecognizer(singleTap)
        addGestureRecognizer(doubleTap)
        addGestureRecognizer(longPress)
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func handleSingleTap(_ g: UITapGestureRecognizer) {
        onSingleTap?()
    }

    @objc private func handleDoubleTap(_ g: UITapGestureRecognizer) {
        onDoubleTap?(g.location(in: self))
    }

    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began:
            // 取消可能已开始的 pan / 待触发的 tap，防止松手时误触发暂停切换或误 seek
            singleTap.isEnabled = false; singleTap.isEnabled = true
            doubleTap.isEnabled = false; doubleTap.isEnabled = true
            pan.isEnabled = false; pan.isEnabled = true
            onPanEnd?()
            onLongPressChange?(true)
        case .ended, .cancelled, .failed:
            onLongPressChange?(false)
        default:
            break
        }
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            // 长按期间不响应滑动手势
            if longPress.state == .began || longPress.state == .changed { return }
            onPanBegin?(g.location(in: self))
        case .changed:
            guard longPress.state != .began && longPress.state != .changed else { return }
            let t = g.translation(in: self)
            onPanChange?(CGSize(width: t.x, height: t.y), g.location(in: self), bounds.size)
        case .ended, .cancelled, .failed:
            onPanEnd?()
        default:
            break
        }
    }

    var doubleTapEnabled: Bool = true

    // MARK: UIGestureRecognizerDelegate

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === doubleTap { return doubleTapEnabled }
        return true
    }

    /// 顶栏/底栏控制区高度：控制栏可见时这些区域内的触摸绝不交给画面手势
    var topBarHeight: CGFloat = 0
    var bottomBarHeight: CGFloat = 0
    var controlsAreVisible: Bool = true

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        return true
    }

    /// 长按与 pan 可同时识别（长按触发时会立即取消 pan），tap 与长按互斥交给手势状态管理
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        let pair = [gestureRecognizer, otherGestureRecognizer]
        if pair.contains(where: { $0 is UILongPressGestureRecognizer }) &&
            pair.contains(where: { $0 is UIPanGestureRecognizer }) {
            return true
        }
        return false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let view = touch.view, view !== self else {
            // touch.view === self 时也要检查是否落在顶/底控制栏坐标内
            let loc = touch.location(in: self)
            if controlsAreVisible, loc.y < topBarHeight || loc.y > bounds.height - bottomBarHeight {
                return false
            }
            return true
        }
        // 非本手势层视图：只接受画面区域且不是 UIControl 的触摸
        var cur: UIView? = view
        while let v = cur {
            if v is UIControl { return false }
            if v === self { break }
            cur = v.superview
        }
        let loc = touch.location(in: self)
        if controlsAreVisible, loc.y < topBarHeight || loc.y > bounds.height - bottomBarHeight {
            return false
        }
        return loc.y >= (controlsAreVisible ? topBarHeight : 0) && loc.y <= bounds.height - (controlsAreVisible ? bottomBarHeight : 0)
    }
}

struct PlayerGestureOverlay: UIViewRepresentable {
    var onSingleTap: () -> Void
    var onDoubleTap: (CGPoint) -> Void
    var onLongPressChange: ((Bool) -> Void)? = nil
    var onPanBegin: (CGPoint) -> Void
    var onPanChange: (CGSize, CGPoint, CGSize) -> Void
    var onPanEnd: () -> Void
    var doubleTapEnabled: Bool = true
    var topBarHeight: CGFloat = 0
    var bottomBarHeight: CGFloat = 0
    var controlsAreVisible: Bool = false

    func makeUIView(context: Context) -> PlayerGestureUIView {
        let v = PlayerGestureUIView(frame: .zero)
        update(v)
        return v
    }

    func updateUIView(_ uiView: PlayerGestureUIView, context: Context) {
        update(uiView)
    }

    private func update(_ v: PlayerGestureUIView) {
        v.onSingleTap = onSingleTap
        v.onDoubleTap = onDoubleTap
        v.onLongPressChange = onLongPressChange
        v.onPanBegin = onPanBegin
        v.onPanChange = onPanChange
        v.onPanEnd = onPanEnd
        v.doubleTapEnabled = doubleTapEnabled
        v.topBarHeight = topBarHeight
        v.bottomBarHeight = bottomBarHeight
        v.controlsAreVisible = controlsAreVisible
    }
}

// MARK: - 进度条（UISlider 包装：拖动只预览、松手 seek；原生 UIControl 不与画面手势冲突）

struct PlayerProgressBar: View {
    let time: Double
    let duration: Double
    var externalPreview: Double? = nil
    var onSeek: (Double) -> Void
    var onScrubbingChanged: (Bool) -> Void = { _ in }

    @State private var previewTime: Double?

    private var shownTime: Double { previewTime ?? externalPreview ?? max(0, time) }

    var body: some View {
        VStack(spacing: 2) {
            ProgressSliderRepresentable(
                value: min(max(shownTime, 0), max(duration, 1)),
                maximum: max(duration, 1),
                enabled: duration > 1,
                onEditingChanged: { editing in
                    onScrubbingChanged(editing)
                    if !editing, let target = previewTime {
                        // 松手后保留预览值直到引擎时间追到目标附近才交接（杜绝提前清空导致进度条跳回旧位置乱闪）
                        schedulePreviewRelease(expected: target)
                    }
                },
                onValueChanged: { value, isFinal in
                    if isFinal {
                        onSeek(value)
                    } else {
                        previewTime = value
                    }
                }
            )
            .frame(height: 28)

            HStack {
                Text(timeText(shownTime))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundColor(.white.opacity(0.92))
                Spacer()
                Text(duration > 0 ? Formatters.duration(duration) : "--:--")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundColor(.white.opacity(0.7))
            }
        }
    }

    @State private var releaseToken = 0

    private func schedulePreviewRelease(expected: Double) {
        releaseToken += 1
        let token = releaseToken
        pollRelease(expected: expected, token: token, elapsed: 0)
    }

    private func pollRelease(expected: Double, token: Int, elapsed: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard token == releaseToken, previewTime != nil else { return }
            // 引擎显示时间已进入目标 ±1.5 秒范围即平滑交接；最多保留 6 秒兜底
            if abs(time - expected) <= 1.5 || elapsed >= 6.0 {
                previewTime = nil
            } else {
                pollRelease(expected: expected, token: token, elapsed: elapsed + 0.15)
            }
        }
    }

    private func timeText(_ value: Double) -> String {
        value <= 0 ? "00:00" : Formatters.duration(value)
    }
}

/// 支持点击轨道任意位置直接跳转的进度条（完全接管触摸，不受系统 UISlider 滑块吸附干扰）
final class TapSeekSlider: UIControl {
    var minimumValue: Float = 0
    var maximumValue: Float = 1
    var value: Float = 0
    var minimumTrackTintColor: UIColor = .systemBlue
    var maximumTrackTintColor: UIColor = UIColor.white.withAlphaComponent(0.25)
    private let trackView = UIView()
    private let fillView = UIView()
    private let thumbView = UIView()
    private(set) var isTrackingTouch = false
    var onScrubChanged: ((Float, Bool) -> Void)? // (value, isFinal)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        trackView.backgroundColor = maximumTrackTintColor
        fillView.backgroundColor = minimumTrackTintColor
        thumbView.backgroundColor = .white
        addSubview(trackView)
        addSubview(fillView)
        addSubview(thumbView)
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = bounds.height
        let w = bounds.width
        let trackH: CGFloat = 3
        let thumbD: CGFloat = isTrackingTouch ? 16 : 13
        let trackY = (h - trackH) / 2
        let ratio = CGFloat(max(0, min(1, (value - minimumValue) / max(0.0001, maximumValue - minimumValue))))
        let thumbX = max(0, min(w, ratio * w))
        trackView.frame = CGRect(x: 0, y: trackY, width: w, height: trackH)
        trackView.layer.cornerRadius = trackH / 2
        fillView.frame = CGRect(x: 0, y: trackY, width: thumbX, height: trackH)
        fillView.layer.cornerRadius = trackH / 2
        thumbView.frame = CGRect(x: thumbX - thumbD / 2, y: (h - thumbD) / 2, width: thumbD, height: thumbD)
        thumbView.layer.cornerRadius = thumbD / 2
    }

    func updateValue(_ newValue: Float) { value = newValue; setNeedsLayout() }
    func setValue(_ newValue: Float, animated: Bool) { value = newValue; setNeedsLayout() }

    private func valueForTouch(_ touch: UITouch) -> Float {
        let x = touch.location(in: self).x
        let ratio = max(0, min(1, x / max(1, bounds.width)))
        return minimumValue + Float(ratio) * (maximumValue - minimumValue)
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        isTrackingTouch = true
        let v = valueForTouch(touch)
        value = v
        setNeedsLayout()
        onScrubChanged?(v, false)
        sendActions(for: .valueChanged)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let v = valueForTouch(touch)
        value = v
        setNeedsLayout()
        onScrubChanged?(v, false)
        sendActions(for: .valueChanged)
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        isTrackingTouch = false
        let v = touch.map { valueForTouch($0) } ?? value
        value = v
        setNeedsLayout()
        onScrubChanged?(v, true)
        sendActions(for: .valueChanged)
    }

    override func cancelTracking(with event: UIEvent?) {
        isTrackingTouch = false
        setNeedsLayout()
    }
}

struct ProgressSliderRepresentable: UIViewRepresentable {
    let value: Double
    let maximum: Double
    let enabled: Bool
    var onEditingChanged: (Bool) -> Void
    var onValueChanged: (Double, Bool) -> Void

    final class Coordinator: NSObject {
        var onEditing: (Bool) -> Void = { _ in }
        var onValue: (Double, Bool) -> Void = { _, _ in }
        var _isDragging = false

        func scrub(_ v: Float, final: Bool) {
            if !final {
                // 拖动过程中只回调预览，松手时一并触发 editing(false)
            } else {
                onEditing(false)
            }
            onValue(Double(v), final)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> TapSeekSlider {
        let s = TapSeekSlider()
        context.coordinator.onEditing = onEditingChanged
        context.coordinator.onValue = onValueChanged
        let c = context.coordinator
        s.onScrubChanged = { v, isFinal in
            if !isFinal && !c._isDragging {
                c._isDragging = true
                c.onEditing(true)
            }
            c.scrub(v, final: isFinal)
            if isFinal { c._isDragging = false }
        }
        return s
    }

    func updateUIView(_ uiView: TapSeekSlider, context: Context) {
        context.coordinator.onEditing = onEditingChanged
        context.coordinator.onValue = onValueChanged
        uiView.maximumValue = Float(max(maximum, 1))
        uiView.isEnabled = enabled
        if !uiView.isTrackingTouch {
            uiView.setValue(Float(min(max(value, 0), max(maximum, 1))), animated: false)
        }
    }
}

// MARK: - 播放设置 Sheet

struct PlayerToolsSheet: View {
    @ObservedObject var presentation: PlayerPresentation
    @AppStorage("zflo.playerDoubleTapSeekEnabled") private var doubleTapSeekEnabled = true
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
                    Toggle("双击屏幕左右快进 / 快退 10 秒", isOn: $doubleTapSeekEnabled)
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
        // 每个 PlayerEngine 复用同一个承载视图：窗口 hide/show 不重建 drawable，避免黑屏
        if let existing = player.currentDrawableView() as? VLCVideoContainerView {
            player.attachDrawable(existing)
            return existing
        }
        let view = VLCVideoContainerView(frame: .zero)
        view.backgroundColor = .black
        view.onSizeChange = { [weak player] size in
            DispatchQueue.main.async {
                player?.updateViewSize(size)
            }
        }
        player.attachDrawable(view)
        return view
    }

    func updateUIView(_ uiView: VLCVideoContainerView, context: Context) {
        if (player.mediaPlayer.drawable as? UIView) !== uiView {
            player.mediaPlayer.drawable = uiView
        }
    }
}
