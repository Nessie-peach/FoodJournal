import XCTest
import HealthKit
import SwiftData
@testable import FoodJournal

/// HealthKitService 可测试纯函数：睡眠跨天归属与运动记录去重合并
final class HealthKitAggregationTests: XCTestCase {
    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int = 0) -> Date {
        var components = DateComponents()
        components.year = y
        components.month = m
        components.day = d
        components.hour = h
        components.minute = min
        return Calendar.current.date(from: components)!
    }

    // MARK: 睡眠归属（口径：与当天区间交集累计，跨天按交集分摊）

    func testSleepAttributionCrossesMidnight() {
        // 9/22 23:00 入睡，9/23 07:00 醒来：分摊给 9/22 六十分钟、9/23 七小时
        let interval = HealthKitService.SleepInterval(
            start: date(2026, 9, 22, 23),
            end: date(2026, 9, 23, 7)
        )

        let forDay22 = HealthKitService.attributeSleep(
            asleepIntervals: [interval],
            dayStart: date(2026, 9, 22, 0),
            dayEnd: date(2026, 9, 23, 0)
        )
        XCTAssertEqual(forDay22.minutes, 60, accuracy: 0.001)
        XCTAssertEqual(forDay22.earliestStart, interval.start)
        XCTAssertEqual(forDay22.latestEnd, interval.end)

        let forDay23 = HealthKitService.attributeSleep(
            asleepIntervals: [interval],
            dayStart: date(2026, 9, 23, 0),
            dayEnd: date(2026, 9, 24, 0)
        )
        XCTAssertEqual(forDay23.minutes, 420, accuracy: 0.001)
        XCTAssertEqual(forDay23.earliestStart, interval.start, "sleepStart 取原始入睡时刻，不裁剪")
        XCTAssertEqual(forDay23.latestEnd, interval.end)
    }

    func testSleepAttributionIgnoresDisjointIntervals() {
        // 与当天完全无交集（睡在 9/20），9/22 不累计、无起止
        let interval = HealthKitService.SleepInterval(
            start: date(2026, 9, 20, 23),
            end: date(2026, 9, 21, 7)
        )
        let result = HealthKitService.attributeSleep(
            asleepIntervals: [interval],
            dayStart: date(2026, 9, 22, 0),
            dayEnd: date(2026, 9, 23, 0)
        )
        XCTAssertEqual(result.minutes, 0)
        XCTAssertNil(result.earliestStart)
        XCTAssertNil(result.latestEnd)
    }

    func testSleepAttributionMultipleIntervalsPicksEarliestAndLatest() {
        // 两段小睡：最早入睡取 14:00，最晚起床取 17:30
        let nap1 = HealthKitService.SleepInterval(
            start: date(2026, 9, 22, 14),
            end: date(2026, 9, 22, 15)
        )
        let nap2 = HealthKitService.SleepInterval(
            start: date(2026, 9, 22, 16, 30),
            end: date(2026, 9, 22, 17, 30)
        )
        let result = HealthKitService.attributeSleep(
            asleepIntervals: [nap2, nap1],
            dayStart: date(2026, 9, 22, 0),
            dayEnd: date(2026, 9, 23, 0)
        )
        XCTAssertEqual(result.minutes, 120, accuracy: 0.001)
        XCTAssertEqual(result.earliestStart, nap1.start)
        XCTAssertEqual(result.latestEnd, nap2.end)
    }

    func testSleepAttributionMergesOverlappingIntervals() {
        // R26：同一段睡眠被两个来源重复写入（完全重叠 / 部分重叠）时不得重复计数
        let duplicated = HealthKitService.SleepInterval(
            start: date(2026, 9, 22, 23), end: date(2026, 9, 23, 7)
        )
        let partialOverlap = HealthKitService.SleepInterval(
            start: date(2026, 9, 23, 6), end: date(2026, 9, 23, 8)
        )
        let result = HealthKitService.attributeSleep(
            asleepIntervals: [duplicated, duplicated, partialOverlap],
            dayStart: date(2026, 9, 22, 0),
            dayEnd: date(2026, 9, 23, 0)
        )
        // 合并后为 23:00–08:00，与 9/22 交集 1 小时 = 60 分钟（不是 120/180）
        XCTAssertEqual(result.minutes, 60, accuracy: 0.001)
        XCTAssertEqual(result.earliestStart, duplicated.start)
        XCTAssertEqual(result.latestEnd, partialOverlap.end)
    }

    func testMergeOverlappingIntervalsSeparatesDisjointBlocks() {
        let early = HealthKitService.SleepInterval(
            start: date(2026, 9, 22, 1), end: date(2026, 9, 22, 2)
        )
        let late = HealthKitService.SleepInterval(
            start: date(2026, 9, 22, 5), end: date(2026, 9, 22, 6)
        )
        let merged = HealthKitService.mergeOverlappingIntervals([late, early])
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged.first?.start, early.start)
        XCTAssertEqual(merged.last?.start, late.start)
    }

    // MARK: 运动记录去重合并（以 uuid 为准，incoming 覆盖）

    func testMergeWorkoutsDeduplicatesByUUID() {
        let existing = WorkoutRecord(
            uuid: "A", activityType: "1", durationMinutes: 30,
            energyKcal: 200, startDate: date(2026, 9, 22, 8)
        )
        // 同 uuid 再次同步（健康 App 修正了时长/消耗）：用 incoming 覆盖，不重复、不保留旧值（R26）
        let incomingDuplicate = WorkoutRecord(
            uuid: "A", activityType: "1", durationMinutes: 31,
            energyKcal: 210, startDate: date(2026, 9, 22, 8)
        )
        let incomingNew = WorkoutRecord(
            uuid: "B", activityType: "37", durationMinutes: 45,
            energyKcal: 500, startDate: date(2026, 9, 22, 18)
        )
        let merged = HealthKitService.mergeWorkouts(
            existing: [existing], incoming: [incomingDuplicate, incomingNew]
        )
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged.first?.uuid, "A")
        XCTAssertEqual(merged.first?.durationMinutes, 31, "同 uuid 应用 incoming 的最新值")
        XCTAssertEqual(merged.first?.energyKcal, 210)
        XCTAssertEqual(merged.last?.uuid, "B")
        XCTAssertEqual(merged.last?.durationMinutes, 45)
    }

    func testMergeWorkoutsKeepsExistingWhenNoIncoming() {
        let existing = WorkoutRecord(
            uuid: "A", activityType: "1", durationMinutes: 30,
            energyKcal: 200, startDate: date(2026, 9, 22, 8)
        )
        let merged = HealthKitService.mergeWorkouts(existing: [existing], incoming: [])
        XCTAssertEqual(merged, [existing])
    }

    func testWorkoutsJSONRoundTrip() {
        let workouts = [
            WorkoutRecord(
                uuid: "A", activityType: "1", durationMinutes: 30,
                energyKcal: 200, startDate: date(2026, 9, 22, 8)
            ),
            WorkoutRecord(
                uuid: "B", activityType: "37", durationMinutes: 45,
                energyKcal: nil, startDate: date(2026, 9, 22, 18)
            ),
        ]
        let json = HealthKitService.workoutsJSONString(workouts)
        XCTAssertNotNil(json)
        XCTAssertEqual(HealthKitService.decodeWorkouts(json), workouts)

        XCTAssertNil(HealthKitService.workoutsJSONString([]))
        XCTAssertEqual(HealthKitService.decodeWorkouts(nil), [])
        XCTAssertEqual(HealthKitService.decodeWorkouts("invalid json"), [])
    }
}

// MARK: - 授权状态探测

/// 假的授权探测器：不触碰真实 HealthKit，可指定返回状态或抛错，并记录调用次数
@MainActor
private final class FakeAuthorizationProber: HealthAuthorizationProbing {
    private let statusResult: Result<HKAuthorizationRequestStatus, Error>
    private(set) var callCount = 0

    init(statusResult: Result<HKAuthorizationRequestStatus, Error>) {
        self.statusResult = statusResult
    }

    func requestStatusForAuthorization() async throws -> HKAuthorizationRequestStatus {
        callCount += 1
        return try statusResult.get()
    }
}

/// 授权状态两态映射 + syncRecent 在未请求授权时的守卫行为
@MainActor
final class HealthKitAuthorizationTests: XCTestCase {
    func testShouldRequestMapsToNotDetermined() async {
        let service = HealthKitService(
            prober: FakeAuthorizationProber(statusResult: .success(.shouldRequest))
        )
        let state = await service.authorizationState()
        XCTAssertEqual(state, .notDetermined)
    }

    func testUnnecessaryMapsToRequested() async {
        let service = HealthKitService(
            prober: FakeAuthorizationProber(statusResult: .success(.unnecessary))
        )
        let state = await service.authorizationState()
        XCTAssertEqual(state, .requested)
    }

    func testProbeThrowingMapsToNotDetermined() async {
        let error = NSError(domain: "test", code: 1)
        let service = HealthKitService(
            prober: FakeAuthorizationProber(statusResult: .failure(error))
        )
        let state = await service.authorizationState()
        XCTAssertEqual(state, .notDetermined)
    }

    /// 未请求授权（.shouldRequest）时 syncRecent 不应写入任何快照，并返回空结果
    func testSyncRecentSkipsWritingWhenNotDetermined() async throws {
        let container = try TestSupport.makeContainer()
        let context = ModelContext(container)
        let prober = FakeAuthorizationProber(statusResult: .success(.shouldRequest))
        let service = HealthKitService(prober: prober)

        let outcome = await service.syncRecent(days: 7, context: context)

        XCTAssertEqual(outcome.daysWritten, 0)
        XCTAssertFalse(outcome.hasAnyData)
        XCTAssertEqual(prober.callCount, 1, "syncRecent 应先探测一次授权状态")
        XCTAssertTrue(
            try context.fetch(FetchDescriptor<DailyHealthSnapshot>()).isEmpty,
            "未请求授权时不应写入任何快照"
        )
    }
}

// MARK: - B8：佳明字段级合并不得被 nil 清空

/// 端点瞬时失败会让对应字段为 nil；字段级合并只能「补写」，不能把已成功落库的值抹掉。
/// 若把 `upsertGarmin` 改回逐字段无条件赋值，本组用例将失败。
@MainActor
final class GarminSnapshotMergeTests: XCTestCase {
    private var container: ModelContainer!
    private var repository: HealthSnapshotRepository!

    override func setUp() {
        super.setUp()
        container = try! TestSupport.makeContainer()
        repository = HealthSnapshotRepository(context: ModelContext(container))
    }

    override func tearDown() {
        container = nil
        repository = nil
        super.tearDown()
    }

    /// 先写入完整字段 → 再以全 nil 字段调用 upsertGarmin → 原值仍在
    func testUpsertGarminKeepsExistingValuesWhenIncomingFieldsAreNil() throws {
        let day = TestSupport.date(y: 9, d: 22, hour: 8)
        _ = try repository.upsertGarmin(
            date: day,
            fields: GarminSnapshotFields(
                hrvLastNightAvg: 42,
                hrvWeeklyAvg: 47,
                hrvBaselineLow: 39,
                hrvBaselineHigh: 55,
                bodyBatteryCurrent: 63,
                stressAvg: 28,
                deepSleepMin: 95,
                remSleepMin: 88,
                sleepScore: 81,
                extraJSON: #"{"steps":9200,"activeKcal":520.5,"restingHeartRate":52}"#
            ),
            syncedAt: day
        )

        // 第二次同步：所有端点瞬时失败，字段全为 nil（含 extraJSON）
        let later = TestSupport.date(y: 9, d: 22, hour: 20)
        _ = try repository.upsertGarmin(date: later, fields: GarminSnapshotFields(), syncedAt: later)

        let loaded = try XCTUnwrap(try repository.snapshot(for: day))
        XCTAssertEqual(loaded.hrvLastNightAvg, 42, "nil 不得覆盖已落库的 hrvLastNightAvg")
        XCTAssertEqual(loaded.hrvWeeklyAvg, 47)
        XCTAssertEqual(loaded.hrvBaselineLow, 39)
        XCTAssertEqual(loaded.hrvBaselineHigh, 55)
        XCTAssertEqual(loaded.bodyBatteryCurrent, 63)
        XCTAssertEqual(loaded.stressAvg, 28)
        XCTAssertEqual(loaded.deepSleepMin, 95)
        XCTAssertEqual(loaded.remSleepMin, 88)
        XCTAssertEqual(loaded.sleepScore, 81)
        XCTAssertEqual(loaded.garminExtra?.steps, 9200, "nil 不得整块清空 garminExtraJSON")
        XCTAssertEqual(loaded.garminExtra?.activeKcal, 520.5)
        XCTAssertEqual(loaded.garminExtra?.restingHeartRate, 52)
    }

    /// 非 nil 但只含部分字段的 extraJSON：与原 JSON 合并，未覆盖的字段保留
    func testUpsertGarminMergesPartialExtraJSON() throws {
        let day = TestSupport.date(y: 9, d: 23, hour: 8)
        _ = try repository.upsertGarmin(
            date: day,
            fields: GarminSnapshotFields(
                hrvLastNightAvg: 40,
                extraJSON: #"{"steps":9200,"activeKcal":520.5,"restingHeartRate":52}"#
            ),
            syncedAt: day
        )

        // 第二次：只有摘要端点成功，其它端点失败 → extraJSON 只带 steps
        let later = TestSupport.date(y: 9, d: 23, hour: 20)
        _ = try repository.upsertGarmin(
            date: day,
            fields: GarminSnapshotFields(extraJSON: #"{"steps":12000}"#),
            syncedAt: later
        )

        let loaded = try XCTUnwrap(try repository.snapshot(for: day))
        XCTAssertEqual(loaded.garminExtra?.steps, 12000, "新值覆盖同名字段")
        XCTAssertEqual(loaded.garminExtra?.activeKcal, 520.5, "未覆盖的字段必须保留")
        XCTAssertEqual(loaded.garminExtra?.restingHeartRate, 52, "未覆盖的字段必须保留")
        XCTAssertEqual(loaded.hrvLastNightAvg, 40, "nil 字段不得清空既有 HRV")
    }
}

// MARK: - B8 补充：合并策略的边界

@MainActor
final class GarminSnapshotMergeEdgeCaseTests: XCTestCase {
    private var container: ModelContainer!
    private var repository: HealthSnapshotRepository!

    override func setUp() {
        super.setUp()
        container = try! TestSupport.makeContainer()
        repository = HealthSnapshotRepository(context: ModelContext(container))
    }

    override func tearDown() {
        container = nil
        repository = nil
        super.tearDown()
    }

    /// 新的一天首次写入：字段全量落库（不因「仅非 nil 才写」而漏写）
    func testUpsertGarminNewDayWritesAllFields() throws {
        let day = TestSupport.date(y: 9, d: 24, hour: 8)
        _ = try repository.upsertGarmin(
            date: day,
            fields: GarminSnapshotFields(
                hrvLastNightAvg: 41,
                bodyBatteryCurrent: 55,
                stressAvg: 31,
                sleepScore: 76,
                extraJSON: #"{"steps":7000}"#
            ),
            syncedAt: day
        )

        let loaded = try XCTUnwrap(try repository.snapshot(for: day))
        XCTAssertEqual(loaded.hrvLastNightAvg, 41)
        XCTAssertEqual(loaded.bodyBatteryCurrent, 55)
        XCTAssertEqual(loaded.stressAvg, 31)
        XCTAssertEqual(loaded.sleepScore, 76)
        XCTAssertEqual(loaded.garminExtra?.steps, 7000)
        XCTAssertEqual(loaded.activeKcal, 0, "佳明专有快照不虚构 HealthKit 字段")
    }

    /// 既有 JSON 损坏：以本次内容为准，不抛错、不崩溃
    func testUpsertGarminReplacesCorruptExistingExtraJSON() throws {
        let day = TestSupport.date(y: 9, d: 25, hour: 8)
        _ = try repository.upsertGarmin(
            date: day,
            fields: GarminSnapshotFields(extraJSON: "{not-json"),
            syncedAt: day
        )
        _ = try repository.upsertGarmin(
            date: day,
            fields: GarminSnapshotFields(extraJSON: #"{"steps":1234}"#),
            syncedAt: day
        )

        let loaded = try XCTUnwrap(try repository.snapshot(for: day))
        XCTAssertEqual(loaded.garminExtra?.steps, 1234)
    }

    /// 本次只更新主字段（extraJSON 为 nil）：既有补充指标保持不动
    func testUpsertGarminKeepsExtraJSONWhenIncomingExtraIsNil() throws {
        let day = TestSupport.date(y: 9, d: 26, hour: 8)
        _ = try repository.upsertGarmin(
            date: day,
            fields: GarminSnapshotFields(hrvLastNightAvg: 38, extraJSON: #"{"steps":5000,"activeKcal":300}"#),
            syncedAt: day
        )
        _ = try repository.upsertGarmin(
            date: day,
            fields: GarminSnapshotFields(hrvLastNightAvg: 44),
            syncedAt: day
        )

        let loaded = try XCTUnwrap(try repository.snapshot(for: day))
        XCTAssertEqual(loaded.hrvLastNightAvg, 44, "非 nil 字段应正常更新")
        XCTAssertEqual(loaded.garminExtra?.steps, 5000, "extraJSON 为 nil 时保持原值")
        XCTAssertEqual(loaded.garminExtra?.activeKcal, 300)
    }
}
