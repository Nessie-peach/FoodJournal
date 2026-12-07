import XCTest
import SwiftData
@testable import FoodJournal

/// CloudOutboxStore：入队/合并/delete 优先/取批/完成/失败退避
@MainActor
final class CloudOutboxStoreTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!
    private var store: CloudOutboxStore!

    override func setUp() async throws {
        container = try TestSupport.makeContainer()
        context = ModelContext(container)
        store = CloudOutboxStore(context: context)
    }

    override func tearDown() async throws {
        store = nil
        context = nil
        container = nil
    }

    func testEnqueueInsertsPendingRow() throws {
        let id = UUID()
        let row = try store.enqueue(entityType: .meal, entityID: id, operation: .upsert)

        XCTAssertEqual(row.entityType, CloudEntityType.meal.rawValue)
        XCTAssertEqual(row.entityID, id.uuidString)
        XCTAssertEqual(row.operation, CloudOperation.upsert.rawValue)
        XCTAssertEqual(row.attempts, 0)
        XCTAssertNil(row.nextAttemptAt)
        XCTAssertNil(row.lastError)
        XCTAssertEqual(try store.pendingCount(), 1)
    }

    func testEnqueueMergesSameEntityIntoSingleRow() throws {
        let id = UUID()
        let first = try store.enqueue(
            entityType: .meal, entityID: id, operation: .upsert, at: TestSupport.date(y: 10, d: 27, hour: 8)
        )
        let second = try store.enqueue(
            entityType: .meal, entityID: id, operation: .upsert, at: TestSupport.date(y: 10, d: 27, hour: 9)
        )

        XCTAssertEqual(first.id, second.id, "同一实体应合并到同一行")
        XCTAssertEqual(try store.pendingCount(), 1)
        XCTAssertEqual(second.enqueuedAt, TestSupport.date(y: 10, d: 27, hour: 9), "合并后刷新入队时间")
    }

    func testDeleteWinsOverUpsertRegardlessOfOrder() throws {
        let id = UUID()
        try store.enqueue(entityType: .weight, entityID: id, operation: .upsert)
        let merged = try store.enqueue(entityType: .weight, entityID: id, operation: .delete)
        XCTAssertEqual(merged.operation, CloudOperation.delete.rawValue, "已有 upsert 时删除应胜出")
        XCTAssertEqual(try store.pendingCount(), 1)

        // 反过来：先 delete 再 upsert 仍应保持 delete（实体已经不存在）
        let other = UUID()
        try store.enqueue(entityType: .weight, entityID: other, operation: .delete)
        let stillDelete = try store.enqueue(entityType: .weight, entityID: other, operation: .upsert)
        XCTAssertEqual(stillDelete.operation, CloudOperation.delete.rawValue, "delete 优先")
        XCTAssertEqual(try store.pendingCount(), 2)
    }

    func testDifferentEntityTypesDoNotMerge() throws {
        let id = UUID()
        try store.enqueue(entityType: .meal, entityID: id, operation: .upsert)
        try store.enqueue(entityType: .journal, entityID: id, operation: .upsert)
        XCTAssertEqual(try store.pendingCount(), 2)
    }

    func testEnqueueAfterFailureResetsBackoff() throws {
        let id = UUID()
        let row = try store.enqueue(entityType: .advice, entityID: id, operation: .upsert)
        try store.markFailed(
            row.id,
            error: "网络不可用",
            nextAttemptAt: TestSupport.date(y: 10, d: 27, hour: 12)
        )
        XCTAssertEqual(try store.fetchAll().first?.attempts, 1)

        let merged = try store.enqueue(entityType: .advice, entityID: id, operation: .upsert)
        XCTAssertEqual(merged.attempts, 0, "新的本地变更重置退避")
        XCTAssertNil(merged.nextAttemptAt)
        XCTAssertNil(merged.lastError)
        XCTAssertEqual(try store.pendingCount(), 1)
    }

    func testNextBatchOrdersByEnqueuedAtAndRespectsLimit() throws {
        let early = TestSupport.date(y: 10, d: 27, hour: 8)
        let middle = TestSupport.date(y: 10, d: 27, hour: 9)
        let late = TestSupport.date(y: 10, d: 27, hour: 10)
        try store.enqueue(entityType: .meal, entityID: UUID(), operation: .upsert, at: late)
        try store.enqueue(entityType: .weight, entityID: UUID(), operation: .upsert, at: early)
        try store.enqueue(entityType: .journal, entityID: UUID(), operation: .upsert, at: middle)

        let batch = try store.nextBatch(limit: 2, now: TestSupport.date(y: 10, d: 27, hour: 11))
        XCTAssertEqual(batch.count, 2)
        XCTAssertEqual(batch.map(\.entityType), [
            CloudEntityType.weight.rawValue, CloudEntityType.journal.rawValue,
        ], "按入队时间升序取批")
    }

    func testNextBatchSkipsRowsBeforeNextAttempt() throws {
        let now = TestSupport.date(y: 10, d: 27, hour: 12)
        let ready = try store.enqueue(entityType: .meal, entityID: UUID(), operation: .upsert, at: now)
        let failed = try store.enqueue(entityType: .weight, entityID: UUID(), operation: .upsert, at: now)
        try store.markFailed(
            failed.id, error: "请求超时", nextAttemptAt: now.addingTimeInterval(60)
        )

        let batch = try store.nextBatch(limit: 100, now: now)
        XCTAssertEqual(batch.map(\.id), [ready.id], "未到重试时间的行不参与取批")

        // 到点后重新可上传
        let later = try store.nextBatch(limit: 100, now: now.addingTimeInterval(61))
        XCTAssertEqual(Set(later.map(\.id)), Set([ready.id, failed.id]))
    }

    func testMarkCompletedDeletesRows() throws {
        let a = try store.enqueue(entityType: .meal, entityID: UUID(), operation: .upsert)
        try store.enqueue(entityType: .weight, entityID: UUID(), operation: .upsert)

        try store.markCompleted([a.id])
        XCTAssertEqual(try store.pendingCount(), 1)
        XCTAssertFalse(try store.fetchAll().contains { $0.id == a.id })

        // 空数组是安全的 no-op
        try store.markCompleted([])
        XCTAssertEqual(try store.pendingCount(), 1)
    }

    func testMarkFailedIncrementsAttemptsAndKeepsRow() throws {
        let row = try store.enqueue(entityType: .healthSnapshot, entityID: UUID(), operation: .upsert)
        let retryAt = TestSupport.date(y: 10, d: 27, hour: 13)
        try store.markFailed(row.id, error: "服务端错误：HTTP 500", nextAttemptAt: retryAt)

        let stored = try XCTUnwrap(try store.fetchAll().first)
        XCTAssertEqual(stored.attempts, 1)
        XCTAssertEqual(stored.lastError, "服务端错误：HTTP 500")
        XCTAssertEqual(stored.nextAttemptAt, retryAt)
        XCTAssertEqual(try store.pendingCount(), 1, "失败行保留待重试")
    }

    func testMarkFailedOnMissingRowIsNoOp() throws {
        try store.markFailed(UUID(), error: "x", nextAttemptAt: .now)
        XCTAssertEqual(try store.pendingCount(), 0)
    }

    func testBackoffLadderAndCap() {
        XCTAssertEqual(CloudOutboxStore.backoffInterval(attempts: 0), 60)
        XCTAssertEqual(CloudOutboxStore.backoffInterval(attempts: 1), 60)
        XCTAssertEqual(CloudOutboxStore.backoffInterval(attempts: 2), 300)
        XCTAssertEqual(CloudOutboxStore.backoffInterval(attempts: 3), 900)
        XCTAssertEqual(CloudOutboxStore.backoffInterval(attempts: 4), 3600)
        XCTAssertEqual(CloudOutboxStore.backoffInterval(attempts: 9), 3600)
        XCTAssertLessThanOrEqual(
            CloudOutboxStore.backoffInterval(attempts: 99), CloudOutboxStore.maxBackoff
        )

        let now = TestSupport.date(y: 10, d: 27, hour: 12)
        XCTAssertEqual(
            CloudOutboxStore.nextAttemptDate(attempts: 1, now: now),
            now.addingTimeInterval(60)
        )
    }

    func testClearRemovesAllRows() throws {
        try store.enqueue(entityType: .meal, entityID: UUID(), operation: .upsert)
        try store.enqueue(entityType: .weight, entityID: UUID(), operation: .delete)
        try store.clear()
        XCTAssertEqual(try store.pendingCount(), 0)
    }
}

/// Repository 入队：写入/删除与 outbox 同一次 save，不丢不重
@MainActor
final class CloudRepositoryOutboxTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!
    private var outbox: CloudOutboxStore!

    override func setUp() async throws {
        container = try TestSupport.makeContainer()
        context = ModelContext(container)
        outbox = CloudOutboxStore(context: context)
    }

    override func tearDown() async throws {
        outbox = nil
        context = nil
        container = nil
    }

    private func meal(name: String = "测试餐") -> Meal {
        Meal(
            date: TestSupport.date(y: 10, d: 27, hour: 12),
            mealType: .lunch,
            name: name,
            items: [FoodItem(name: "米饭", calories: 200, protein: 4, carbs: 44, fat: 1)]
        )
    }

    private func rows(_ type: CloudEntityType) throws -> [CloudOutbox] {
        try outbox.fetchAll().filter { $0.entityType == type.rawValue }
    }

    // MARK: 餐食

    func testMealInsertEnqueuesUpsert() throws {
        let repository = MealRepository(context: context)
        let record = meal()
        try repository.insert(record)

        let pending = try rows(.meal)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.entityID, record.id.uuidString)
        XCTAssertEqual(pending.first?.operation, CloudOperation.upsert.rawValue)
    }

    func testMealUpdateEnqueuesUpsertOnce() throws {
        let repository = MealRepository(context: context)
        let record = meal()
        try repository.insert(record)
        record.name = "改名"
        try repository.update(record)
        try repository.update(record)

        XCTAssertEqual(try rows(.meal).count, 1, "多次更新合并为一行")
        XCTAssertEqual(try rows(.meal).first?.operation, CloudOperation.upsert.rawValue)
    }

    func testMealDeleteEnqueuesDeleteAndRemovesLocalRow() throws {
        let repository = MealRepository(context: context)
        let record = meal()
        try repository.insert(record)
        try repository.delete(record)

        XCTAssertNil(try repository.fetch(byID: record.id), "本地物理删除")
        let pending = try rows(.meal)
        XCTAssertEqual(pending.count, 1, "删除与插入合并为同一行")
        XCTAssertEqual(pending.first?.operation, CloudOperation.delete.rawValue)
        XCTAssertEqual(pending.first?.entityID, record.id.uuidString)
    }

    // MARK: 体重

    func testWeightInsertAndDeleteEnqueue() throws {
        let repository = WeightRepository(context: context)
        let record = WeightRecord(date: TestSupport.date(y: 10, d: 27, hour: 7), weightKg: 70.5)
        try repository.insert(record)

        var pending = try rows(.weight)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.operation, CloudOperation.upsert.rawValue)

        try repository.delete(record)
        pending = try rows(.weight)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.operation, CloudOperation.delete.rawValue)
    }

    // MARK: 小记

    func testJournalSaveAndDeleteEnqueue() throws {
        let repository = JournalRepository(context: context)
        let anchor = LogicalDay.businessDay(of: TestSupport.date(y: 10, d: 27, hour: 23))
        let journal = try repository.save(text: "第一版", forBusinessDay: anchor)

        var pending = try rows(.journal)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.entityID, journal.id.uuidString)
        XCTAssertEqual(pending.first?.operation, CloudOperation.upsert.rawValue)

        // 同日重复保存：仍是同一实体，只保留一行
        _ = try repository.save(text: "第二版", forBusinessDay: anchor)
        pending = try rows(.journal)
        XCTAssertEqual(pending.count, 1)

        try repository.delete(journal)
        pending = try rows(.journal)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.operation, CloudOperation.delete.rawValue)
    }

    // MARK: 建议

    func testAdviceUpsertAndDeleteEnqueue() throws {
        let repository = AdviceRepository(context: context)
        let day = TestSupport.date(y: 10, d: 27, hour: 9)
        let advice = try repository.upsert(date: day, channel: DailyAdvice.Channel.exercise, content: "多走两步", modelTag: "glm-4.7")

        var pending = try rows(.advice)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.entityID, advice.id.uuidString)

        // 同日同渠道再生成：覆盖正文，实体不变
        _ = try repository.upsert(date: day, channel: DailyAdvice.Channel.exercise, content: "换个说法", modelTag: "glm-4.7")
        pending = try rows(.advice)
        XCTAssertEqual(pending.count, 1, "upsert 不产生新实体，也不应重复入队")

        try repository.delete(advice)
        XCTAssertEqual(try rows(.advice).first?.operation, CloudOperation.delete.rawValue)
    }

    // MARK: 健康快照

    func testHealthSnapshotUpsertsShareOneOutboxRow() throws {
        let repository = HealthSnapshotRepository(context: context)
        let day = TestSupport.date(y: 10, d: 27, hour: 15)
        let snapshot = try repository.upsert(
            date: day, activeKcal: 500, restingKcal: 1500, sleepMinutes: 420, avgHR: 62,
            hrvMS: 42, hrvSource: HRVSource.appleSDNN.rawValue, syncedAt: day
        )

        var pending = try rows(.healthSnapshot)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.entityID, snapshot.id.uuidString)

        // Garmin 字段级合并到同一行：仍只有一条 outbox 记录
        try repository.upsertGarmin(
            date: day, fields: GarminSnapshotFields(hrvLastNightAvg: 46), syncedAt: day
        )
        pending = try rows(.healthSnapshot)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.operation, CloudOperation.upsert.rawValue)

        try repository.delete(snapshot)
        pending = try rows(.healthSnapshot)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.operation, CloudOperation.delete.rawValue)
    }

    func testHealthSnapshotUpsertNormalizesDateToStartOfDay() throws {
        let repository = HealthSnapshotRepository(context: context)
        // R10：同一自然日的不同时刻只应产生一行，且 date 为 00:00
        let morning = TestSupport.date(y: 10, d: 27, hour: 9, minute: 30)
        let evening = TestSupport.date(y: 10, d: 27, hour: 22, minute: 45)
        _ = try repository.upsert(
            date: morning, activeKcal: 100, sleepMinutes: 400, avgHR: 60, syncedAt: morning
        )
        let second = try repository.upsert(
            date: evening, activeKcal: 300, sleepMinutes: 410, avgHR: 62, syncedAt: evening
        )

        XCTAssertEqual(try repository.fetchAll().count, 1)
        XCTAssertEqual(second.date, Calendar.current.startOfDay(for: morning))
        XCTAssertEqual(second.activeKcal, 300)
    }

    // MARK: 业务写入与 outbox 同一次 save

    func testOutboxSurvivesFreshContextAfterRepositoryWrite() throws {
        let repository = MealRepository(context: context)
        let record = meal(name: "落盘检查")
        try repository.insert(record)

        // 换一个 context 读取同一容器：outbox 与业务记录都已落盘
        let freshContext = ModelContext(container)
        let freshOutbox = CloudOutboxStore(context: freshContext)
        XCTAssertEqual(try freshOutbox.pendingCount(), 1)
        XCTAssertEqual(
            try freshContext.fetchCount(FetchDescriptor<Meal>()), 1
        )
    }
}
