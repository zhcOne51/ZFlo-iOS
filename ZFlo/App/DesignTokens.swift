import SwiftUI

// 设计令牌：对齐桌面端 src/main/mobile-web/src/styles/tokens.css 的色板与圆角

extension Color {
    init(hex: UInt, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }

    static let background = Color(hex: 0x0A0A0E)
    static let surface = Color(hex: 0x141418)
    static let surfaceElevated = Color(hex: 0x1C1C24)
    static let accent = Color(hex: 0x5AC8FA)
    static let favorite = Color(hex: 0xFFD60A)
    static let success = Color(hex: 0x30D158)
    static let warning = Color(hex: 0xFF9F0A)
    static let danger = Color(hex: 0xFF453A)
    static let textPrimary = Color(hex: 0xF2F2F7)
    static let textSecondary = Color(hex: 0x9898A4)
    static let textTertiary = Color(hex: 0x63636E)
}

extension CGFloat {
    static let radiusCard: CGFloat = 16
    static let radiusSheet: CGFloat = 20
    static let radiusButton: CGFloat = 10
}

// 缩略图尺寸策略：网格卡片 16:9
struct Thumb {
    static let ratio: CGFloat = 16.0 / 9.0
    static let corner: CGFloat = 12
}
