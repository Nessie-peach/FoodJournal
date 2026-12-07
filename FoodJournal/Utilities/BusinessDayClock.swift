import Foundation

/// 业务日时钟（R1）：跨 04:00 时让界面知道「该换日了」。
///
/// 背景：`@Query` 的 `#Predicate` 在 View 的 `init` 里用 `Date.now` 计算区间，
/// 页面长时间停留在前台（或后台挂起后回前台）跨过 04:00 时，列表仍会查询旧区间。
/// 这里提供两个纯函数：算出下一个 04:00（供定时器等待），以及判断两个时刻是否同一业务日。
enum BusinessDayClock {
    /// 下一个业务日边界（严格大于 `now` 的下一个 04:00）。
    /// - 03:59 → 当天 04:00
    /// - 04:00 → 次日 04:00
    /// - 23:59 → 次日 04:00
    static func nextBoundary(after now: Date, calendar: Calendar = .current) -> Date {
        let dayStart = calendar.startOfDay(for: now)
        let todayBoundary = calendar.date(
            byAdding: .hour, value: LogicalDay.boundaryHour, to: dayStart
        ) ?? dayStart
        if now < todayBoundary { return todayBoundary }
        return calendar.date(byAdding: .day, value: 1, to: todayBoundary) ?? todayBoundary
    }

    /// 两个时刻是否属于同一业务日（04:00 分界）
    static func isSameBusinessDay(
        _ a: Date, _ b: Date, calendar: Calendar = .current
    ) -> Bool {
        LogicalDay.businessDay(of: a, calendar: calendar)
            == LogicalDay.businessDay(of: b, calendar: calendar)
    }

    /// 距离下一个业务日边界的等待时长（秒，至少 1 秒，避免 0 时长空转）
    static func secondsUntilNextBoundary(
        after now: Date, calendar: Calendar = .current
    ) -> TimeInterval {
        max(1, nextBoundary(after: now, calendar: calendar).timeIntervalSince(now) + 1)
    }
}
