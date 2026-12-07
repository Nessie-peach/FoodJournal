import XCTest
@testable import FoodJournal

/// BusinessDayClock（此前 0 覆盖）：下一个 04:00 与跨日判断。
final class BusinessDayClockTests: XCTestCase {

    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
        calendar.date(
            from: DateComponents(
                year: year, month: month, day: day, hour: hour, minute: minute, second: second
            )
        )!
    }

    // MARK: - nextBoundary

    /// 03:59 → 当天 04:00
    func testNextBoundaryAt0359IsSameDay0400() {
        let now = date(2026, 10, 2, 3, 59)
        XCTAssertEqual(
            BusinessDayClock.nextBoundary(after: now, calendar: calendar),
            date(2026, 10, 2, 4, 0)
        )
    }

    /// 04:00:00 整 → 次日 04:00（边界严格大于 now）
    func testNextBoundaryAt0400ExactlyIsNextDay0400() {
        let now = date(2026, 10, 2, 4, 0, 0)
        XCTAssertEqual(
            BusinessDayClock.nextBoundary(after: now, calendar: calendar),
            date(2026, 10, 3, 4, 0)
        )
    }

    /// 12:00 → 次日 04:00
    func testNextBoundaryAt1200IsNextDay0400() {
        let now = date(2026, 10, 2, 12, 0)
        XCTAssertEqual(
            BusinessDayClock.nextBoundary(after: now, calendar: calendar),
            date(2026, 10, 3, 4, 0)
        )
    }

    /// 23:59 → 次日 04:00
    func testNextBoundaryAt2359IsNextDay0400() {
        let now = date(2026, 10, 2, 23, 59)
        XCTAssertEqual(
            BusinessDayClock.nextBoundary(after: now, calendar: calendar),
            date(2026, 10, 3, 4, 0)
        )
    }

    /// 等待时长必须为正，且 now + 时长 ≈ 下一个边界（含 +1 秒补偿）
    func testSecondsUntilNextBoundaryIsPositiveAndLandsOnBoundary() {
        let now = date(2026, 10, 2, 3, 59, 30)
        let seconds = BusinessDayClock.secondsUntilNextBoundary(after: now, calendar: calendar)
        XCTAssertGreaterThan(seconds, 0)
        XCTAssertEqual(
            now.addingTimeInterval(seconds),
            BusinessDayClock.nextBoundary(after: now, calendar: calendar).addingTimeInterval(1)
        )
        // 最小 1 秒，避免 0 时长空转
        XCTAssertGreaterThanOrEqual(
            BusinessDayClock.secondsUntilNextBoundary(
                after: date(2026, 10, 2, 3, 59, 59),
                calendar: calendar
            ),
            1
        )
    }

    // MARK: - isSameBusinessDay

    /// 03:59 与 04:00 跨业务日
    func testIsSameBusinessDayFalseAcross0400Boundary() {
        XCTAssertFalse(
            BusinessDayClock.isSameBusinessDay(
                date(2026, 10, 2, 3, 59), date(2026, 10, 2, 4, 0),
                calendar: calendar
            )
        )
    }

    /// 04:00 与 23:59 同一业务日
    func testIsSameBusinessDayTrueWithinDay() {
        XCTAssertTrue(
            BusinessDayClock.isSameBusinessDay(
                date(2026, 10, 2, 4, 0), date(2026, 10, 2, 23, 59),
                calendar: calendar
            )
        )
    }

    /// 23:59 与次日 00:30 仍是同一业务日（凌晨归前一天）
    func testIsSameBusinessDayTrueAcrossMidnightBefore0400() {
        XCTAssertTrue(
            BusinessDayClock.isSameBusinessDay(
                date(2026, 10, 2, 23, 59), date(2026, 10, 3, 0, 30),
                calendar: calendar
            )
        )
    }

    /// 23:59 与次日 04:00 跨业务日
    func testIsSameBusinessDayFalseAcrossNextDay0400() {
        XCTAssertFalse(
            BusinessDayClock.isSameBusinessDay(
                date(2026, 10, 2, 23, 59), date(2026, 10, 3, 4, 0),
                calendar: calendar
            )
        )
    }
}