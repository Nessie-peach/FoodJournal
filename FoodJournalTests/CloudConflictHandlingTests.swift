import XCTest
import SwiftData
@testable import FoodJournal

/// G4 客户端契约缺口：
/// - E2：`skipped` / `conflicts` 必须被消费，拒绝的行不能从本地队列删除
/// - E6：不可重试错误（401/403/413/415/422…）保留行但停止自动重试，状态给出「需处理」
/// - E7：组批按 UTF-8 字节预算（4MB）拆批，单条超限不静默丢弃
/// - E3：照片上传发送摘要、校验响应，摘要不一致时不删餐食行
@MainActor
final class CloudConflictHandlingTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!
    private var outbox: CloudOutboxStore!
    private var status: CloudSyncStatusStore!
    private var client: MockCloudAPIClient!
    private var coordinator: CloudSyncCoordinator!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        container = try TestSupport.makeContainer()
        context = ModelContext(container)
        outbox = CloudOutboxStore(context: context)
        status = CloudSyncStatusStore()
        client = MockCloudAPIClient()
        suiteName = "cloud-conflict-test-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        coordinator = CloudSyncCoordinator(
            context: context, client: client, status: status, outbox: outbox, defaults: defaults
        )
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        coordinator = nil
        client = nil
        status = nil
        outbox = nil
        context = nil
        container = nil
        defaults = nil
        suiteName = nil
    }

    // MARK: - 辅助

    private func makeMeal(name: String = "午饭", photoData: Data? = nil) -> Meal {
        Meal(
            date: TestSupport.date(y: 10, d: 27, hour: 12),
            mealType: .lunch,
            name: name,
            photoData: photoData,
            items: [FoodItem(name: "米饭", calories: 200, protein: 4, carbs: 44, fat: 1)]
        )
    }

    private func insertMealViaRepository(_ meal: Meal) throws {
        try MealRepository(context: context, outbox: outbox).insert(meal)
    }

    private func insertMeals(_ names: [String]) throws {
        for name in names {
            try insertMealViaRepository(makeMeal(name: name))
        }
    }

    private func makeJournals(text: String, count: Int, at now: Date) throws -> [UUID] {
        var ids: [UUID] = []
        for index in 0..<count {
            let journal = DailyJournal(
                date: TestSupport.date(y: 10, d: 27, hour: 8, minute: index),
                text: text
            )
            context.insert(journal)
            ids.append(journal.id)
        }
        try context.save()
        for (index, id) in ids.enumerated() {
            try outbox.enqueue(
                entityType: .journal,
                entityID: id,
                operation: .upsert,
                at: now.addingTimeInterval(Double(index))
            )
        }
        return ids
    }

    // MARK: - E2：skipped / conflicts 不得静默丢数据

    func testSkippedRowsAreKeptWithBackoffAndReported() async throws {
        try insertMeals(["午饭", "晚饭"])
        let now = TestSupport.date(y: 10, d: 27, hour: 13)
        client.setPushResponse(
            SyncPushResponse(
                batchId: UUID(),
                accepted: SyncAcceptedCounts(meals: 1),
                skipped: 1,
                conflicts: 0,
                serverTime: now
            )
        )

        do {
            _ = try await coordinator.uploadPending(now: now)
            XCTFail("skipped > 0 时不应当作成功返回")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .pushRejected, "应抛可区分的「云端拒绝接收」")
        }

        XCTAssertEqual(try outbox.pendingCount(), 2, "被拒绝的行不得从本地队列删除")
        for row in try outbox.fetchAll() {
            XCTAssertEqual(row.attempts, 1, "拒绝的行写入退避计数")
            XCTAssertEqual(row.nextAttemptAt, now.addingTimeInterval(60), "首次退回 1 分钟后再试")
            XCTAssertFalse(CloudOutboxStore.isSuspended(row), "云端拒绝属于可重试错误")
        }

        let message = try XCTUnwrap(status.lastError)
        XCTAssertTrue(message.contains("云端拒绝了 1 条变更"), "状态文案应含拒绝条数：\(message)")
        XCTAssertTrue(message.contains("跳过 1 条"), "状态文案应区分跳过：\(message)")
        XCTAssertTrue(message.contains("已保留待重试"), "状态文案应说明行已保留：\(message)")
        XCTAssertFalse(status.isUploading)
        XCTAssertEqual(status.lastUploadedCount, 0, "被拒绝的批次不得记为成功上传")
        XCTAssertFalse(status.hasUploaded)
    }

    func testConflictRowsAreKeptAndReported() async throws {
        try insertMeals(["午饭", "小记同天"])
        let now = TestSupport.date(y: 10, d: 27, hour: 13)
        client.setPushResponse(
            SyncPushResponse(
                batchId: UUID(),
                accepted: SyncAcceptedCounts(meals: 1),
                skipped: 0,
                conflicts: 1,
                serverTime: now
            )
        )

        do {
            _ = try await coordinator.uploadPending(now: now)
            XCTFail("conflicts > 0 时不应当作成功返回")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .pushRejected)
        }

        XCTAssertEqual(try outbox.pendingCount(), 2, "冲突的行必须保留")
        let message = try XCTUnwrap(status.lastError)
        XCTAssertTrue(message.contains("云端拒绝了 1 条变更"), message)
        XCTAssertTrue(message.contains("冲突 1 条"), message)
    }

    func testAllRejectedReportsWholeBatch() async throws {
        try insertMeals(["午饭", "晚饭"])
        let now = TestSupport.date(y: 10, d: 27, hour: 13)
        client.setPushResponse(
            SyncPushResponse(
                batchId: UUID(),
                accepted: SyncAcceptedCounts(),
                skipped: 2,
                conflicts: 0,
                serverTime: now
            )
        )

        do {
            _ = try await coordinator.uploadPending(now: now)
            XCTFail("全部被拒绝时不应返回成功")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .pushRejected)
        }

        XCTAssertEqual(try outbox.pendingCount(), 2)
        let message = try XCTUnwrap(status.lastError)
        XCTAssertTrue(message.contains("本批全部 2 条"), "状态文案应反映「全部被拒绝」：\(message)")
    }

    func testAllAcceptedStillClearsRows() async throws {
        try insertMeals(["午饭", "晚饭"])
        let now = TestSupport.date(y: 10, d: 27, hour: 13)
        client.setPushResponse(
            SyncPushResponse(
                batchId: UUID(),
                accepted: SyncAcceptedCounts(meals: 2),
                skipped: 0,
                conflicts: 0,
                serverTime: now
            )
        )

        let cleared = try await coordinator.uploadPending(now: now)

        XCTAssertEqual(cleared, 2)
        XCTAssertEqual(try outbox.pendingCount(), 0, "全成功仍应删除整批，避免重复上传")
        XCTAssertNil(status.lastError)
        XCTAssertEqual(status.lastUploadedCount, 2)
        XCTAssertTrue(status.hasUploaded)
    }

    // MARK: - E6：不可重试错误停止自动重试

    func testPermanentErrorsAreSuspendedInsteadOfRetried() async throws {
        var now = TestSupport.date(y: 10, d: 27, hour: 13)
        for statusCode in [401, 403, 413, 415, 422] {
            let meal = makeMeal(name: "HTTP \(statusCode)")
            try insertMealViaRepository(meal)
            let pushesBefore = client.pushRequests.count
            client.setError(CloudAPIError.http(status: statusCode, body: nil))
            now = now.addingTimeInterval(1)

            do {
                _ = try await coordinator.uploadPending(now: now)
                XCTFail("HTTP \(statusCode) 应当失败")
            } catch {
                // 预期失败
            }

            XCTAssertEqual(client.pushRequests.count, pushesBefore + 1, "HTTP \(statusCode) 应发起请求")
            let row = try XCTUnwrap(
                outbox.pendingRow(
                    entityType: CloudEntityType.meal.rawValue, entityID: meal.id.uuidString
                )
            )
            XCTAssertTrue(
                CloudOutboxStore.isSuspended(row),
                "HTTP \(statusCode) 不得写入分钟级退避（会无限重试），实际 nextAttemptAt=\(String(describing: row.nextAttemptAt))"
            )
            XCTAssertEqual(row.attempts, 1, "行仍保留在队列里（不静默丢弃）")
            let hint = try XCTUnwrap(row.lastError)
            XCTAssertTrue(hint.contains("需处理"), "状态应给出需处理文案：\(hint)")
            XCTAssertEqual(status.lastError, hint, "设置页展示同一文案")
        }

        // 一天后再上传：挂起的行不应再次发起请求
        let pushesBefore = client.pushRequests.count
        let cleared = try await coordinator.uploadPending(
            now: now.addingTimeInterval(24 * 3600)
        )
        XCTAssertEqual(cleared, 0)
        XCTAssertEqual(client.pushRequests.count, pushesBefore, "不可重试错误不得自动重试")
        XCTAssertEqual(try outbox.pendingCount(), 5, "所有行仍在队列（等人工处理）")
    }

    func testForbiddenHintMentionsReregistering() async throws {
        try insertMealViaRepository(makeMeal())
        let now = TestSupport.date(y: 10, d: 27, hour: 13)
        client.setError(CloudAPIError.http(status: 403, body: nil))

        do {
            _ = try await coordinator.uploadPending(now: now)
            XCTFail("403 应当失败")
        } catch {}

        let message = try XCTUnwrap(status.lastError)
        XCTAssertTrue(message.contains("需处理"), message)
        XCTAssertTrue(message.contains("重新注册"), "403 指引应提示重新注册设备：\(message)")
    }

    func testNetworkErrorStillRetriesWithBackoff() async throws {
        try insertMealViaRepository(makeMeal())
        let now = TestSupport.date(y: 10, d: 27, hour: 13)
        client.setError(CloudAPIError(code: .network, message: "网络不可用"))

        _ = try? await coordinator.uploadPending(now: now)

        let row = try XCTUnwrap(outbox.fetchAll().first)
        XCTAssertEqual(row.attempts, 1)
        XCTAssertEqual(row.nextAttemptAt, now.addingTimeInterval(60), "网络错误仍走既有退避")
        XCTAssertFalse(CloudOutboxStore.isSuspended(row))
        XCTAssertEqual(client.pushRequests.count, 1)

        client.setError(nil)
        let cleared = try await coordinator.uploadPending(now: now.addingTimeInterval(61))
        XCTAssertEqual(cleared, 1)
        XCTAssertEqual(client.pushRequests.count, 2, "到点后应自动重试")
        XCTAssertEqual(try outbox.pendingCount(), 0)
    }

    // MARK: - E7：字节预算

    func testBatchIsSplitByUTF8ByteBudget() async throws {
        let now = TestSupport.date(y: 10, d: 27, hour: 13)
        // 950KB × 5 ≈ 4.75MB：单批最多装 4 条，剩下的必须留到下一批
        let text = String(repeating: "a", count: 950_000)
        _ = try makeJournals(text: text, count: 5, at: now)

        let firstCleared = try await coordinator.uploadPending(now: now)

        XCTAssertEqual(firstCleared, 4, "4 × 950KB 仍在 4MB 预算内")
        let first = try XCTUnwrap(client.pushRequests.first)
        XCTAssertEqual(first.changes.journals.count, 4)
        let body = try CloudJSON.encode(first)
        XCTAssertLessThanOrEqual(
            body.count, CloudSyncCoordinator.batchByteBudget,
            "实际请求体必须 ≤ 4MB（服务端上限 5MB），实际 \(body.count) 字节"
        )
        XCTAssertGreaterThan(body.count, 3_000_000, "不该因为过度保守拆成很小的批")
        XCTAssertEqual(try outbox.pendingCount(), 1, "放不进本批的行必须留在队列")

        let secondCleared = try await coordinator.uploadPending(now: now.addingTimeInterval(1))
        XCTAssertEqual(secondCleared, 1, "剩余行应在下一批发送")
        XCTAssertEqual(client.pushRequests.count, 2)
        XCTAssertEqual(try outbox.pendingCount(), 0)
    }

    func testOversizedSingleRecordIsNotCompletedAndIsReported() async throws {
        let now = TestSupport.date(y: 10, d: 27, hour: 13)
        // 单条 4.5MB：比整批预算还大，永远装不下
        let text = String(repeating: "b", count: 4_500_000)
        _ = try makeJournals(text: text, count: 1, at: now)

        let cleared = try await coordinator.uploadPending(now: now)

        XCTAssertEqual(cleared, 0)
        XCTAssertTrue(client.pushRequests.isEmpty, "装不下的记录不应被强行发送")
        XCTAssertEqual(try outbox.pendingCount(), 1, "单条超限的行不得被删除")
        let row = try XCTUnwrap(outbox.fetchAll().first)
        XCTAssertTrue(CloudOutboxStore.isSuspended(row), "超限行停止自动重试，避免 tight loop")
        let rowMessage = try XCTUnwrap(row.lastError)
        XCTAssertTrue(rowMessage.contains("单条数据过大，无法上传"), rowMessage)

        let message = try XCTUnwrap(status.lastError)
        XCTAssertTrue(message.contains("单条数据过大，无法上传"), "设置页应提示原因：\(message)")
        XCTAssertFalse(status.isUploading)

        let pushesBefore = client.pushRequests.count
        _ = try await coordinator.uploadPending(now: now.addingTimeInterval(86_400))
        XCTAssertEqual(client.pushRequests.count, pushesBefore, "挂起后不再自动重试")
    }

    // MARK: - E3：照片摘要校验

    func testPhotoIntegrityMismatchKeepsMealRow() async throws {
        defaults.set(true, forKey: CloudAPIConfig.StorageKey.photoUploadEnabled)
        try insertMealViaRepository(makeMeal(photoData: Data("jpg".utf8)))
        let now = TestSupport.date(y: 10, d: 27, hour: 13)
        client.setError(
            CloudAPIError(code: .photoIntegrityMismatch, message: "服务端摘要与本地不一致")
        )

        do {
            _ = try await coordinator.uploadPending(now: now)
            XCTFail("照片摘要不一致应当失败")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .photoIntegrityMismatch, "必须是可区分的错误")
        }

        XCTAssertEqual(try outbox.pendingCount(), 1, "照片失败不得删掉餐食行，否则照片永久丢失")
        let row = try XCTUnwrap(outbox.fetchAll().first)
        XCTAssertTrue(CloudOutboxStore.isSuspended(row), "摘要不一致是不可重试错误")
        let message = try XCTUnwrap(status.lastError)
        XCTAssertTrue(message.contains("照片摘要不一致"), message)
        XCTAssertTrue(message.contains("需处理"), message)
    }

    // MARK: - E3：客户端层

    func testUploadPhotoThrowsOnDigestMismatch() async throws {
        let payload = Data("photo-bytes".utf8)
        let mealID = UUID()
        StubURLProtocol.setHandler { _ in
            let body = CloudPhotoUploadResponse(
                mealId: mealID.uuidString, index: 0,
                contentType: CloudPhotoPolicy.contentType,
                sizeBytes: payload.count,
                sha256: String(repeating: "f", count: 64)
            )
            return .init(status: 200, body: try CloudJSON.encode(body))
        }
        defer { StubURLProtocol.setHandler(nil) }

        do {
            try await makeClient().uploadPhoto(mealID: mealID, index: 0, data: payload)
            XCTFail("摘要不一致应当抛错")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .photoIntegrityMismatch)
            XCTAssertFalse(error.isRetryable, "摘要不一致不可重试")
        }
    }

    func testUploadPhotoThrowsOnSizeMismatch() async throws {
        let payload = Data("photo-bytes".utf8)
        let mealID = UUID()
        StubURLProtocol.setHandler { _ in
            let body = CloudPhotoUploadResponse(
                mealId: mealID.uuidString, index: 0,
                contentType: CloudPhotoPolicy.contentType,
                sizeBytes: payload.count + 1,
                sha256: CloudDigest.sha256Hex(payload)
            )
            return .init(status: 200, body: try CloudJSON.encode(body))
        }
        defer { StubURLProtocol.setHandler(nil) }

        do {
            try await makeClient().uploadPhoto(mealID: mealID, index: 0, data: payload)
            XCTFail("字节数不一致应当抛错")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .photoIntegrityMismatch)
        }
    }

    // MARK: - 建客户端

    private func makeClient() -> CloudAPIClient {
        CloudAPIClient(
            config: CloudAPIConfig(
                baseURL: URL(string: "https://api.example.test")!,
                deviceKey: "fjdev_test_placeholder_9f3a",
                registrationToken: nil,
                enabled: true
            ),
            session: StubURLProtocol.makeSession()
        )
    }
}