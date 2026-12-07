import Foundation

/// 业务日（逻辑日）口径：全 App 唯一的「某日」时间边界来源。
///
/// 定义：**业务日 D** = 自然日 D 的 04:00 至 D+1 的 03:59（半开区间 [D 04:00, D+1 04:00)）。
/// 用户常在凌晨进食，因此 00:00–04:00 的记录/小记/建议归属**前一个业务日**：
/// - 10/1 00:30 吃的一餐 → 归属 9/30 业务日
/// - 04:00 之后「今天」切换到新业务日
///
/// 口径约定：
/// - 饮食记录、小记、AI 建议：按业务日归属（`businessDay` / `businessDayRange`）
/// - 健康快照（DailyHealthSnapshot）：Garmin/HealthKit 按自然日聚合，无法按 04:00 切分，
///   因此快照仍以自然日为 key 存取；业务日与快照的换算用 `burnSnapshotDay`（方案 A：
///   凌晨窗口取前一自然日消耗，卡片注明「消耗截至 24:00」）
/// - 全部经由 `Calendar.current` 计算，跟随用户时区与夏令时
enum LogicalDay {
    /// 业务日分界小时：每天 04:00 切换到新业务日
    static let boundaryHour = 4

    /// 该时刻所属业务日的**日历日锚点**（当天 00:00）。
    /// 04:00 之前 → 前一自然日锚点；04:00 起 → 当天锚点。
    /// 分组、显示日期均使用此锚点。
    static func businessDay(of date: Date, calendar: Calendar = .current) -> Date {
        let dayStart = calendar.startOfDay(for: date)
        let hour = calendar.component(.hour, from: date)
        guard hour < boundaryHour else { return dayStart }
        return calendar.date(byAdding: .day, value: -1, to: dayStart) ?? dayStart
    }

    /// 业务日半开区间 [start, end)：start = 锚点日 04:00，end = 次日 04:00（不含）。
    /// 入参为业务日内**任一时刻**（04:00 前归前一业务日）。
    static func businessDayRange(
        of date: Date, calendar: Calendar = .current
    ) -> (start: Date, end: Date) {
        businessDayRange(forAnchor: businessDay(of: date, calendar: calendar), calendar: calendar)
    }

    /// 业务日**锚点**（00:00）→ 该业务日半开区间 [锚点日 04:00, 次日 04:00)。
    /// 与 `businessDayRange(of:)` 对「该业务日内任一时刻」的结果完全一致；
    /// 供已持有锚点的调用方直接换算——若对锚点再调 `businessDayRange(of:)`，
    /// 锚点 00:00 的 hour < 4 会被二次减一天，导致取数偏移到前一业务日。
    static func businessDayRange(
        forAnchor anchor: Date, calendar: Calendar = .current
    ) -> (start: Date, end: Date) {
        let start = calendar.date(
            byAdding: .hour, value: boundaryHour, to: calendar.startOfDay(for: anchor)
        ) ?? calendar.startOfDay(for: anchor)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start
        return (start, end)
    }

    /// 今日列表的查询区间 [锚点日 04:00, 次日 04:00)——全 App 唯一实现。
    ///
    /// - Parameter anchor: **业务日锚点**（该业务日日历日 00:00），不是「时刻」。
    ///   契约与 `ContentView.businessDayAnchor` 一致；视图的 `@Query` 必须只通过本函数取区间，
    ///   不得再自行做日期算术。
    /// - 内部只把锚点归一到 00:00，**不会**再调用 `businessDay(of:)`：锚点 hour = 0 会命中
    ///   「< 04:00 回退一天」，把区间整体前移到前一业务日，新录入的记录就落在区间外（B1）。
    static func todayQueryRange(
        anchor: Date, calendar: Calendar = .current
    ) -> Range<Date> {
        let range = businessDayRange(forAnchor: anchor, calendar: calendar)
        return range.start..<range.end
    }

    /// 自然日半开区间 [锚点日 00:00, 次日 00:00)，供按自然日 key 存取的快照查询使用
    /// （DailyHealthSnapshot 由 HealthKit/Garmin 按自然日聚合，不能按 04:00 切分）。
    static func calendarDayRange(
        forAnchor anchor: Date, calendar: Calendar = .current
    ) -> Range<Date> {
        let start = calendar.startOfDay(for: anchor)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start
        return start..<end
    }

    /// 当前是否处于凌晨窗口（自然日 00:00–04:00，即业务日尚未切换）。
    static func isInLateNightWindow(now: Date, calendar: Calendar = .current) -> Bool {
        calendar.component(.hour, from: now) < boundaryHour
    }

    /// 前一自然日的 00:00 锚点（凌晨消耗口径用）。
    static func previousCalendarDay(of date: Date, calendar: Calendar = .current) -> Date {
        let dayStart = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: -1, to: dayStart) ?? dayStart
    }

    /// 缺口卡「今日消耗」应取哪个自然日的快照（方案 A，纯函数便于单测）：
    /// 凌晨窗口（00:00–04:00）取**前一自然日**（消耗数据截至 24:00，与当前显示的
    /// 业务日饮食归属一致）；04:00 之后取当日。
    /// 返回值为自然日 00:00 锚点（快照按此 key 存取）。
    static func burnSnapshotDay(for date: Date, calendar: Calendar = .current) -> Date {
        guard isInLateNightWindow(now: date, calendar: calendar) else {
            return calendar.startOfDay(for: date)
        }
        return previousCalendarDay(of: date, calendar: calendar)
    }

    /// 历史页补记录的预设日期（纯函数便于单测）：
    /// 默认把当前时刻的**时分秒**拼到目标业务日锚点上（如 10/2 15:00 补录 9/30 → 9/30 15:00）；
    /// **边界补丁**：若当前时分 < 04:00（拼上后会归属到目标日的前一天），
    /// 改用目标业务日 **12:00**（如 10/2 01:30 补录 9/30 → 9/30 12:00）。
    /// 04:00 整不触发补丁（归属已落在目标日当天）。
    static func backfillPresetDate(
        targetDay: Date, now: Date, calendar: Calendar = .current
    ) -> Date {
        let hour = calendar.component(.hour, from: now)
        guard hour >= boundaryHour else {
            return calendar.date(bySettingHour: 12, minute: 0, second: 0, of: targetDay) ?? targetDay
        }
        var offset = DateComponents()
        offset.hour = hour
        offset.minute = calendar.component(.minute, from: now)
        offset.second = calendar.component(.second, from: now)
        let dayStart = calendar.startOfDay(for: targetDay)
        return calendar.date(byAdding: offset, to: dayStart) ?? dayStart
    }
}
