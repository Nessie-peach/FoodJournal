import XCTest
import SwiftData
@testable import FoodJournal

// MARK: - B4：Garmin 同步的失败语义

/// 「当天确实没有数据」不等于「失败」；部分成功不是整体失败；
/// 免密重登只针对真正的鉴权失败（401/403 / token 失效）。
/// 若把 `syncRecent` 改回「无数据也 append failures、任何首日无值都重登」，
/// 本组用例将失败。
@MainActor
final class GarminSyncServiceTests: XCTestCase {

    // MARK: - 可注入的假实现

    @MainActor
    private final class MockFetcher: GarminDataFetching {
        enum Response {
            case data(GarminDailyData)
            case failure(Error)
        }

        private var queued: [Response]
        private(set) var fetchedDates: [Date] = []

        init(_ queued: [Response]) {
            self.queued = queued
        }

        func fetchDaily(date: Date) async throws -> GarminDailyData {
            fetchedDates.append(date)
            guard !queued.isEmpty else { return GarminDailyData() }
            switch queued.removeFirst() {
            case .data(let data):
                return data
            case .failure(let error):
                throw error
            }
        }
    }

    @MainActor
    private final class MockSession: GarminSessionProviding {
        var isLoggedIn = true
        var reloginSucceeds = false
        private(set) var reloginCount = 0

        func reloginIfPossible() async -> Bool {
            reloginCount += 1
            return reloginSucceeds
        }
    }

    // MARK: - 1. 所有天都无数据

    func testAllDaysWithoutDataAreNotFailures() async throws {
        let container = try TestSupport.makeContainer()
        let context = ModelContext(container)
        let fetcher = MockFetcher(Array(repeating: .data(GarminDailyData()), count: 3))
        let session = MockSession()
        let service = GarminSyncService(dataClient: fetcher, session: session)

        let outcome = await service.syncRecent(days: 3, context: context)

        XCTAssertEqual(outcome.daysWritten, 0)
        XCTAssertEqual(outcome.noDataDays, 3, "无数据的天数应独立计数")
        XCTAssertTrue(
            outcome.failures.isEmpty,
            "无数据不得进入 failures：SyncCoordinator 只在 failures 非空时记失败并累加熔断计数"
        )
        XCTAssertEqual(session.reloginCount, 0, "无数据不得触发免密重登")
        XCTAssertTrue(
            try context.fetch(FetchDescriptor<DailyHealthSnapshot>()).isEmpty,
            "无数据不应写入空快照"
        )
    }

    // MARK: - 2. 部分成功 + 部分无数据

    func testPartialSuccessIsNotTreatedAsFailure() async throws {
        let container = try TestSupport.makeContainer()
        let context = ModelContext(container)

        var withValues = GarminDailyData()
        withValues.hrvLastNightAvg = 42
        var withValuesAndEndpointError = GarminDailyData()
        withValuesAndEndpointError.steps = 8000
        withValuesAndEndpointError.errors = ["HRV: 网络连接失败，请检查网络后重试。"] // 端点级错误，但当天有字段落库

        let fetcher = MockFetcher([
            .data(withValues),
            .data(GarminDailyData()),
            .data(withValuesAndEndpointError),
        ])
        let session = MockSession()
        let service = GarminSyncService(dataClient: fetcher, session: session)

        let outcome = await service.syncRecent(days: 3, context: context)

        XCTAssertEqual(outcome.daysWritten, 2)
        XCTAssertEqual(outcome.noDataDays, 1)
        XCTAssertTrue(
            outcome.failures.isEmpty,
            "至少一天成功写入时不得判为整体失败（否则会误触发熔断）"
        )
        XCTAssertEqual(outcome.warnings.count, 1, "部分端点错误只作为提示保留")
    }

    // MARK: - 3. 真实鉴权失败

    func testAuthFailureIsCountedAsFailure() async throws {
        let container = try TestSupport.makeContainer()
        let context = ModelContext(container)
        let fetcher = MockFetcher(Array(
            repeating: .failure(GarminAuthError.other("数据请求失败（HTTP 401）")), count: 2
        ))
        let session = MockSession()
        session.reloginSucceeds = false
        let service = GarminSyncService(dataClient: fetcher, session: session)

        let outcome = await service.syncRecent(days: 2, context: context)

        XCTAssertEqual(outcome.daysWritten, 0)
        XCTAssertEqual(outcome.noDataDays, 0)
        XCTAssertEqual(outcome.failures.count, 2, "全部天都因鉴权失败时才计入 failures")
        XCTAssertEqual(session.reloginCount, 1, "鉴权失败应尝试免密重登，且只尝试一次")
        XCTAssertEqual(fetcher.fetchedDates.count, 2, "重登失败时不重试，每天只请求一次")
    }

    // MARK: - 4. 网络错误不触发重登

    func testNetworkFailureDoesNotTriggerRelogin() async throws {
        let container = try TestSupport.makeContainer()
        let context = ModelContext(container)
        let fetcher = MockFetcher(Array(
            repeating: .failure(GarminAuthError.network("请求超时")), count: 2
        ))
        let session = MockSession()
        let service = GarminSyncService(dataClient: fetcher, session: session)

        let outcome = await service.syncRecent(days: 2, context: context)

        XCTAssertEqual(outcome.failures.count, 2, "真实网络错误应计入 failures")
        XCTAssertEqual(session.reloginCount, 0, "网络错误不得触发免密重登")
    }

    // MARK: - 5. 端点 404 视为「当天无记录」

    func testMissingRecordErrorsCountAsNoData() async throws {
        let container = try TestSupport.makeContainer()
        let context = ModelContext(container)
        var empty = GarminDailyData()
        empty.errors = [
            "HRV: Garmin 请求遇到未知问题。（数据请求失败（HTTP 404））",
            "睡眠: Garmin 请求遇到未知问题。（数据请求失败（HTTP 404））",
        ]
        let fetcher = MockFetcher(Array(repeating: .data(empty), count: 2))
        let session = MockSession()
        let service = GarminSyncService(dataClient: fetcher, session: session)

        let outcome = await service.syncRecent(days: 2, context: context)

        XCTAssertEqual(outcome.noDataDays, 2, "端点 404 说明该日没有记录，应算无数据")
        XCTAssertTrue(outcome.failures.isEmpty)
        XCTAssertEqual(session.reloginCount, 0)
    }

    // MARK: - 6. 鉴权重登成功后重试该天

    func testReloginRetriesFailedDayAfterAuthFailure() async throws {
        let container = try TestSupport.makeContainer()
        let context = ModelContext(container)
        var ok = GarminDailyData()
        ok.steps = 5000
        let fetcher = MockFetcher([
            .failure(GarminAuthError.notLoggedIn),
            .data(ok),
            .data(ok),
        ])
        let session = MockSession()
        session.reloginSucceeds = true
        let service = GarminSyncService(dataClient: fetcher, session: session)

        let outcome = await service.syncRecent(days: 2, context: context)

        XCTAssertEqual(outcome.daysWritten, 2, "重登后重试成功的天也要计入写入")
        XCTAssertTrue(outcome.failures.isEmpty)
        XCTAssertEqual(session.reloginCount, 1)
        XCTAssertEqual(fetcher.fetchedDates.count, 3, "只对首次鉴权失败的那一天重试一次")
    }

    // MARK: - 7. 404 与真实错误混在同一天

    func testMissingRecordMixedWithRealErrorCountsAsFailure() async throws {
        let container = try TestSupport.makeContainer()
        let context = ModelContext(container)
        var mixed = GarminDailyData()
        mixed.errors = [
            "HRV: Garmin 请求遇到未知问题。（数据请求失败（HTTP 404））",
            "压力: Garmin 请求遇到未知问题。（数据请求失败（HTTP 500））",
        ]
        let fetcher = MockFetcher([.data(mixed)])
        let session = MockSession()
        let service = GarminSyncService(dataClient: fetcher, session: session)

        let outcome = await service.syncRecent(days: 1, context: context)

        XCTAssertEqual(outcome.noDataDays, 0, "存在真实错误时不能当作无数据")
        XCTAssertEqual(outcome.failures.count, 1)
        XCTAssertEqual(session.reloginCount, 0, "500 不是鉴权失败，不应重登")
    }

    // MARK: - 8. 端点级鉴权错误（401 落在 errors 里）也要重登一次

    func testEndpointAuthErrorTriggersSingleRelogin() async throws {
        let container = try TestSupport.makeContainer()
        let context = ModelContext(container)
        var unauthorized = GarminDailyData()
        unauthorized.errors = [
            "HRV: Garmin 请求遇到未知问题。（数据请求失败（HTTP 401））",
            "睡眠: Garmin 请求遇到未知问题。（数据请求失败（HTTP 401））",
        ]
        var recovered = GarminDailyData()
        recovered.steps = 6000
        let fetcher = MockFetcher([.data(unauthorized), .data(recovered)])
        let session = MockSession()
        session.reloginSucceeds = true
        let service = GarminSyncService(dataClient: fetcher, session: session)

        let outcome = await service.syncRecent(days: 1, context: context)

        XCTAssertEqual(session.reloginCount, 1, "端点返回 401 属于鉴权失败，应重登一次")
        XCTAssertEqual(outcome.daysWritten, 1, "重登后重试成功")
        XCTAssertTrue(outcome.failures.isEmpty)
    }

    // MARK: - 9. 未登录：不发请求，也不记失败

    func testNotLoggedInReturnsEmptyOutcomeWithoutFetching() async throws {
        let container = try TestSupport.makeContainer()
        let context = ModelContext(container)
        let fetcher = MockFetcher([])
        let session = MockSession()
        session.isLoggedIn = false
        let service = GarminSyncService(dataClient: fetcher, session: session)

        let outcome = await service.syncRecent(days: 3, context: context)

        XCTAssertEqual(outcome.daysWritten, 0)
        XCTAssertEqual(outcome.noDataDays, 0)
        XCTAssertTrue(outcome.failures.isEmpty)
        XCTAssertTrue(fetcher.fetchedDates.isEmpty, "未登录不应发起任何请求")
    }

    // MARK: - 10. summaryText 区分无数据与失败

    func testSummaryTextDistinguishesNoDataAndFailure() {
        XCTAssertEqual(
            GarminSyncOutcome(daysWritten: 0, noDataDays: 3).summaryText,
            "3 天无数据"
        )
        XCTAssertEqual(
            GarminSyncOutcome(daysWritten: 2, warnings: ["09-22：HRV: 网络连接失败"]).summaryText,
            "已同步 2 天 Garmin 数据，部分端点失败：09-22：HRV: 网络连接失败"
        )
        XCTAssertEqual(
            GarminSyncOutcome(failures: ["09-22：尚未登录 Garmin 账号。"]).summaryText,
            "同步失败：09-22：尚未登录 Garmin 账号。"
        )
    }
}
