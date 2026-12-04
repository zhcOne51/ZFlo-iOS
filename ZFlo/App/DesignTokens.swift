import SwiftUI

// 设计令牌：严格对齐手机网页版 src/main/mobile-web/src/styles/tokens.css（暗色）
// 网页版布局已定型，iOS 端照抄，不再自己发明样式。

extension Color {
    init(hex: UInt, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }

    // --vh-accent / danger / success / warning
    static let accent = Color(hex: 0x0A84FF)
    static let favorite = Color(hex: 0xFFD60A)
    static let success = Color(hex: 0x34C759)
    static let warning = Color(hex: 0xFF9500)
    static let danger = Color(hex: 0xFF3B30)

    // --vh-bg / --vh-bg-secondary / --vh-bg-tertiary
    static let background = Color(hex: 0x000000)
    static let surface = Color(hex: 0x1C1C1E)
    static let surfaceElevated = Color(hex: 0x2C2C2E)

    // --vh-text / --vh-text-secondary / --vh-text-tertiary
    static let textPrimary = Color(hex: 0xF5F5F7)
    static let textSecondary = Color(hex: 0xB0B0B5)
    static let textTertiary = Color(hex: 0x8E8E93)

    // --vh-separator: rgba(84, 84, 88, 0.4)
    static let separator = Color(hex: 0x545458, alpha: 0.4)

    // 角标底色：rgba(0, 0, 0, 0.72)；进度底轨：rgba(255, 255, 255, 0.25)
    static let badgeBackground = Color.black.opacity(0.72)
    static let progressTrack = Color.white.opacity(0.25)
}

extension CGFloat {
    // 卡片圆角 12（.vh-card border-radius）
    static let radiusCard: CGFloat = 12
    static let radiusSheet: CGFloat = 20
    static let radiusButton: CGFloat = 10
}

// 封面尺寸策略：与 .vh-card .thumb / .vh-scard-cover 一致 16:10，圆角 12
struct Thumb {
    static let ratio: CGFloat = 16.0 / 10.0
    static let corner: CGFloat = 12
}

// 网格：网页版 .vh-grid = 2 列、gap 12、padding 8/12/12；宽屏加列
struct GridSpec {
    static let gap: CGFloat = 12
    static let padding = EdgeInsets(top: 8, leading: 12, bottom: 12, trailing: 12)

    /// 按可用宽度决定列数，与 mobile-web 的 media query 对齐：
    /// <480 → 2 列；≥480 → 3 列；≥640 → 4 列；≥768 → 5 列
    static func columns(for width: CGFloat) -> Int {
        if width >= 768 { return 5 }
        if width >= 640 { return 4 }
        if width >= 480 { return 3 }
        return 2
    }
}
