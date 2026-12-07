import XCTest
@testable import FoodJournal

/// B1/B2 回归：业务日区间必须以「业务日锚点（00:00）」为唯一输入。
///
/// 若实现对锚点再调一次 `LogicalDay.businessDay(of:)`，锚点 hour = 0 会命中
/// 「< 04:00 回退一天」，区间整体前移一天：04:00 之后录入/生成的记录全部落在
/// 区间外（今日列表看不到），统计日粒度也会显示前一天。
final class TodayQueryRangeTests: XCTestCase {

    /// 固定时区，避免测试机时区影响 04:00 边界断言
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        calendar.locale = Locale(identifier: "zh_CN")
        return calendar
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(
            from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
        )!
    }

    // MARK: - B1：今日列表区间不变量

    /// 遍历 2026-10-02 的每个时分（24 × 2）：任一时刻所属业务日的查询区间
    /// 都必须包含该时刻本身，且边界恒为 [锚点日 04:00, 次日 04:00)。
    ///
    /// 这条测试直接对准旧 Bug：锚点 10/2 00:00 再走 businessDay(of:) → 10/1 00:00，
    /// 区间变成 [10/1 04:00, 10/2 04:00)，10/2 12:00 等时刻全部不在区间内。
    func testTodayQueryRangeContainsEveryInstantOfItsBusinessDay() {
        for hour in 0...23 {
            for minute in [0, 59] {
                let instant = date(2026, 10, 2, hour, minute)
                let anchor = LogicalDay.businessDay(of: instant, calendar: calendar)
                let range = LogicalDay.todayQueryRange(anchor: anchor, calendar: calendar)
                let expectedStart = calendar.date(byAdding: .hour, value: 4, to: anchor)!
                let expectedEnd = calendar.date(byAdding: .day, value: 1, to: expectedStart)!

                XCTAssertTrue(
                    range.contains(instant),
                    "业务日区间必须包含业务日内任意时刻（\(hour):\(minute)）"
                )
                XCTAssertEqual(
                    range.lowerBound, expectedStart,
                    "区间下界必须是锚点日 04:00（\(hour):\(minute)）"
                )
                XCTAssertEqual(
                    range.upperBound, expectedEnd,
                    "区间上界必须是次日 04:00（\(hour):\(minute)）"
                )
            }
        }
    }

    /// 4 个显式边界：03:59 / 04:00 / 12:00 / 23:59
    func testTodayQueryRangeExplicitBoundaries() {
        // 03:59 仍属前一业务日：区间 [10/1 04:00, 10/2 04:00)
        assertRange(
            forInstant: date(2026, 10, 2, 3, 59),
            businessDayAnchor: date(2026, 10, 1, 0),
            start: date(2026, 10, 1, 4, 0),
            end: date(2026, 10, 2, 4, 0)
        )
        // 04:00 起属当天：区间 [10/2 04:00, 10/3 04:00)，下界含
        assertRange(
            forInstant: date(2026, 10, 2, 4, 0),
            businessDayAnchor: date(2026, 10, 2, 0),
            start: date(2026, 10, 2, 4, 0),
            end: date(2026, 10, 3, 4, 0)
        )
        assertRange(
            forInstant: date(2026, 10, 2, 12, 0),
            businessDayAnchor: date(2026, 10, 2, 0),
            start: date(2026, 10, 2, 4, 0),
            end: date(2026, 10, 3, 4, 0)
        )
        assertRange(
            forInstant: date(2026, 10, 2, 23, 59),
            businessDayAnchor: date(2026, 10, 2, 0),
            start: date(2026, 10, 2, 4, 0),
            end: date(2026, 10, 3, 4, 0)
        )
    }

    /// 直接验证契约：锚点 00:00 不会被二次换算（旧逻辑把它变成前一天）
    func testTodayQueryRangeDoesNotShiftAnchorBackOneDay() {
        let anchor = date(2026, 10, 2, 0)
        let range = LogicalDay.todayQueryRange(anchor: anchor, calendar: calendar)
        XCTAssertEqual(range.lowerBound, date(2026, 10, 2, 4))
        XCTAssertEqual(range.upperBound, date(2026, 10, 3, 4))
        XCTAssertFalse(range.contains(date(2026, 10, 1, 12)), "不能覆盖前一业务日中午")
        XCTAssertTrue(range.contains(date(2026, 10, 2, 17)), "必须覆盖当天 17:00 录入的餐")
    }

    /// 任务 6 场景固定化：12-07 17:00 录入一餐，必须在今日区间内
    func testMealRecordedAt1700IsInsideTodayQueryRange() {
        let now = date(2026, 12, 7, 17, 0)
        let anchor = LogicalDay.businessDay(of: now, calendar: calendar)
        let range = LogicalDay.todayQueryRange(anchor: anchor, calendar: calendar)
        XCTAssertEqual(range.lowerBound, date(2026, 12, 7, 4, 0))
        XCTAssertEqual(range.upperBound, date(2026, 12, 8, 4, 0))
        XCTAssertTrue(range.contains(now))
    }

    // MARK: - B2：统计页日粒度

    /// 选中「今天 00:00」作为锚点：`.day` 区间必须覆盖当天 12:00，
    /// 且不覆盖前一天 12:00。
    func testStatsDayRangeTreatsAnchorAsBusinessDayAnchor() {
        let anchor = date(2026, 10, 2, 0, 0)
        let range = StatsAggregation.dateRange(for: .day, anchor: anchor, calendar: calendar)

        XCTAssertEqual(range.start, date(2026, 10, 2, 4, 0))
        XCTAssertEqual(range.end, date(2026, 10, 3, 4, 0))
        XCTAssertEqual(range.days, [anchor])

        let todayNoon = date(2026, 10, 2, 12, 0)
        let yesterdayNoon = date(2026, 10, 1, 12, 0)
        XCTAssertTrue(todayNoon >= range.start && todayNoon < range.end, "必须覆盖当天 12:00")
        XCTAssertFalse(yesterdayNoon >= range.start && yesterdayNoon < range.end, "不能覆盖前一天 12:00")
    }

    /// DatePicker 可能返回带时分的时间（例如 10/2 15:30）：仍按该日历日的业务日取区间
    func testStatsDayRangeNormalizesAnchorWithTimeComponents() {
        let anchor = date(2026, 10, 2, 15, 30)
        let range = StatsAggregation.dateRange(for: .day, anchor: anchor, calendar: calendar)
        XCTAssertEqual(range.start, date(2026, 10, 2, 4, 0))
        XCTAssertEqual(range.end, date(2026, 10, 3, 4, 0))
        XCTAssertEqual(range.days, [date(2026, 10, 2, 0, 0)])
    }

    /// `canStepForward` 在锚点语义下不能把「今天」误判为可继续前进
    func testStatsCanStepForwardUsesRangeStartNotBusinessDayOfAnchor() {
        let todayAnchor = date(2026, 10, 2, 0, 0)
        let yesterdayAnchor = date(2026, 10, 1, 0, 0)
        let now = date(2026, 10, 2, 12, 0)
        XCTAssertFalse(
            StatsAggregation.canStepForward(
                from: todayAnchor, granularity: .day, calendar: calendar, now: now
            )
        )
        XCTAssertTrue(
            StatsAggregation.canStepForward(
                from: yesterdayAnchor, granularity: .day, calendar: calendar, now: now
            )
        )
    }

    /// 周/月粒度「›」仍不能前进到未来区间（仅日粒度语义改动，不改周/月结果）
    func testStatsCanStepForwardWeekAndMonthDoNotAllowFuture() {
        let now = date(2026, 10, 7, 12, 0) // 周三
        XCTAssertFalse(
            StatsAggregation.canStepForward(
                from: date(2026, 10, 5, 0), granularity: .week, calendar: calendar, now: now
            ),
            "当前周不能再往后翻"
        )
        XCTAssertTrue(
            StatsAggregation.canStepForward(
                from: date(2026, 9, 28, 0), granularity: .week, calendar: calendar, now: now
            ),
            "上周可回到当前周"
        )
        XCTAssertFalse(
            StatsAggregation.canStepForward(
                from: date(2026, 10, 1, 0), granularity: .month, calendar: calendar, now: now
            ),
            "当前月不能再往后翻"
        )
        XCTAssertTrue(
            StatsAggregation.canStepForward(
                from: date(2026, 9, 1, 0), granularity: .month, calendar: calendar, now: now
            ),
            "上月可回到当前月"
        )
    }

    // MARK: - Helper

    private func assertRange(
        forInstant instant: Date,
        businessDayAnchor: Date,
        start: Date,
        end: Date,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let range = LogicalDay.todayQueryRange(anchor: businessDayAnchor, calendar: calendar)
        XCTAssertEqual(range.lowerBound, start, file: file, line: line)
        XCTAssertEqual(range.upperBound, end, file: file, line: line)
        XCTAssertTrue(range.contains(instant), file: file, line: line)
    }
}