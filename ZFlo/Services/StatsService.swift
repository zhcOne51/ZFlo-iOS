import Foundation

/// 观看统计记录：对齐 src/shared/stats.ts（recordWatchSession / computeWatchStatsSummary）
final class StatsService {
    static let shared = StatsService()

    /// 单次播放至少计入的秒数
    static let minWatchSeconds = 1.0

    /// 记录一次观看会话（对齐 recordWatchSession 的增量语义）
    func record(videoKey: String, name: String, watchSeconds: Double) {
        guard watchSeconds >= Self.minWatchSeconds else { return }
        var stats = Database.shared.loadStats()
        let now = Date().timeIntervalSince1970
        let dateKey = localDateKey()

        stats.videoWatchCount[videoKey, default: 0] += 1
        stats.videoWatchDuration[videoKey, default: 0] += watchSeconds
        stats.dailyStats[dateKey, default: 0] += watchSeconds
        // 月度单片（YYYY-MM|key）
        let monthKey = localMonthKey()
        stats.monthlyVideoWatch["\(monthKey)|\(videoKey)", default: 0] += watchSeconds
        stats.totalWatchTime += watchSeconds
        stats.lastUpdated = now
        Database.shared.saveStats(stats)
    }

    /// 本地时区日期键（YYYY-MM-DD，对齐 localDateKey：避免 UTC 凌晨记错天）
    func localDateKey(_ date: Date = Date()) -> String {
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    func localMonthKey(_ date: Date = Date()) -> String {
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", comps.year ?? 0, comps.month ?? 0)
    }
}
