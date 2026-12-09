import XCTest
import SwiftData
@testable import FoodJournal

/// 云同步协调器：成功/失败/退避/删除墓碑/全量入队/照片开关
@MainActor
final class CloudSyncCoordinatorTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!
    private var outbox: CloudOutboxStore!
    private var status: CloudSyncStatusStore!
    private var client: MockCloudAPIClient!
    private var coordinator: CloudSyncCoordinator!

    override func setUp() async throws {
        container = try TestSupport.makeContainer()
        context = ModelContext(container)
        outbox = CloudOutboxStore(context: context)
        status = CloudSyncStatusStore()
        client = MockCloudAPIClient()
        coordinator = CloudSyncCoordinator(
            context: context, client: client, status: status, outbox: outbox
        )
    }

    override func tearDown() async throws {
        coordinator = nil
        client = nil
        status = nil
        outbox = nil
        context = nil
        container = nil
    }

    // MARK: - 辅助

    private func makeMeal(
        name: String = "午饭",
        date: Date? = nil,
        photoData: Data? = nil,
        additionalPhotos: [Data] = []
    ) -> Meal {
        Meal(
            date: date ?? TestSupport.date(y: 10, d: 27, hour: 12),
            mealType: .lunch,
            name: name,
            photoData: photoData,
            additionalPhotos: additionalPhotos,
            items: [FoodItem(name: "米饭", calories: 200, protein: 4, carbs: 44, fat: 1)]
        )
    }

    private func insertMealViaRepository(_ meal: Meal) throws {
        try MealRepository(context: context, outbox: outbox).insert(meal)
    }

    private func workoutJSON() throws -> String {
        let workouts = [
            WorkoutRecord(
                uuid: "WORKOUT-1", activityType: "running", durationMinutes: 30,
                energyKcal: 260, startDate: TestSupport.date(y: 10, d: 27, hour: 7)
            )
        ]
        return try XCTUnwrap(WorkoutCodec.encode(workouts))
    }

    // MARK: - 成功路径

    func testUploadPendingPushesMealDTOAndClearsOutbox() async throws {
        let meal = makeMeal()
        try insertMealViaRepository(meal)
        // 入队时间由 Repository 在写入时取 `.now`（测试无法注入），因此断言必须用行上的真实值
        let enqueuedAt = try XCTUnwrap(outbox.fetchAll().first).enqueuedAt
        let now = TestSupport.date(y: 10, d: 27, hour: 13)

        let cleared = try await coordinator.uploadPending(now: now)

        XCTAssertEqual(cleared, 1)
        let request = try XCTUnwrap(client.pushRequests.first)
        XCTAssertEqual(request.changes.meals.count, 1)
        let dto = try XCTUnwrap(request.changes.meals.first)
        XCTAssertEqual(dto.id, meal.id)
        XCTAssertEqual(dto.name, "午饭")
        XCTAssertEqual(dto.mealType, MealType.lunch.rawValue)
        XCTAssertEqual(dto.businessDay, "2026-10-27")
        XCTAssertEqual(dto.items.count, 1)
        XCTAssertEqual(dto.items.first?.calories, 200)
        XCTAssertEqual(dto.clientUpdatedAt, enqueuedAt, "clientUpdatedAt 取 outbox 行的 enqueuedAt")

        XCTAssertEqual(try outbox.pendingCount(), 0, "成功后清空 outbox")
        XCTAssertEqual(status.lastUploadedCount, 1)
        XCTAssertEqual(status.lastUploadAt, now)
        XCTAssertFalse(status.isUploading)
        XCTAssertNil(status.lastError)
        XCTAssertEqual(status.pendingCount, 0)
    }

    func testEmptyQueueReturnsZeroWithoutNetwork() async throws {
        let cleared = try await coordinator.uploadPending()
        XCTAssertEqual(cleared, 0)
        XCTAssertTrue(client.pushRequests.isEmpty)
        XCTAssertFalse(status.isUploading)
    }

    // MARK: - 删除 / 墓碑

    func testDeleteOperationBecomesTombstone() async throws {
        let meal = makeMeal()
        let repository = MealRepository(context: context, outbox: outbox)
        try repository.insert(meal)
        try repository.delete(meal)

        _ = try await coordinator.uploadPending()

        let request = try XCTUnwrap(client.pushRequests.first)
        XCTAssertTrue(request.changes.meals.isEmpty)
        let deletion = try XCTUnwrap(request.changes.deletions.first)
        XCTAssertEqual(deletion.entityType, CloudEntityType.meal.rawValue)
        XCTAssertEqual(deletion.id, meal.id.uuidString)
        XCTAssertEqual(try outbox.pendingCount(), 0)
    }

    func testUpsertRowForLocallyDeletedEntityBecomesTombstone() async throws {
        let meal = makeMeal()
        try insertMealViaRepository(meal)
        // 模拟「对象已被直接删掉，但 outbox 仍留着 upsert 行」
        context.delete(meal)
        try context.save()
        XCTAssertEqual(try outbox.pendingCount(), 1)

        _ = try await coordinator.uploadPending()

        let request = try XCTUnwrap(client.pushRequests.first)
        XCTAssertTrue(request.changes.meals.isEmpty)
        XCTAssertEqual(request.changes.deletions.first?.id, meal.id.uuidString)
        XCTAssertEqual(try outbox.pendingCount(), 0)
    }

    // MARK: - 失败与退避

    func testFailureKeepsRowWithBackoffAndError() async throws {
        try insertMealViaRepository(makeMeal())
        let now = TestSupport.date(y: 10, d: 27, hour: 13)
        client.setError(CloudAPIError(code: .server, message: "服务端错误", statusCode: 500))

        do {
            _ = try await coordinator.uploadPending(now: now)
            XCTFail("应当失败")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .server)
        }

        XCTAssertEqual(try outbox.pendingCount(), 1, "失败行保留")
        let row = try XCTUnwrap(outbox.fetchAll().first)
        XCTAssertEqual(row.attempts, 1)
        XCTAssertEqual(row.nextAttemptAt, now.addingTimeInterval(60), "首次失败 1 分钟后再试")
        XCTAssertEqual(row.lastError, "服务端错误（HTTP 500）：服务端错误")
        XCTAssertEqual(status.lastError, row.lastError)
        XCTAssertFalse(status.isUploading)
    }

    func testFailedRowIsSkippedUntilRetryTimeThenSucceeds() async throws {
        try insertMealViaRepository(makeMeal())
        let now = TestSupport.date(y: 10, d: 27, hour: 13)
        client.setError(CloudAPIError(code: .timeout, message: "请求超时"))
        _ = try? await coordinator.uploadPending(now: now)
        XCTAssertEqual(client.pushRequests.count, 1)

        // 未到重试时间：不取批、不发请求
        let skipped = try await coordinator.uploadPending(now: now.addingTimeInterval(30))
        XCTAssertEqual(skipped, 0)
        XCTAssertEqual(client.pushRequests.count, 1)

        // 到点后重试成功
        client.setError(nil)
        let cleared = try await coordinator.uploadPending(now: now.addingTimeInterval(61))
        XCTAssertEqual(cleared, 1)
        XCTAssertEqual(client.pushRequests.count, 2)
        XCTAssertEqual(try outbox.pendingCount(), 0)
        XCTAssertNil(status.lastError)
    }

    // MARK: - B5：异常路径必须复位 isUploading

    /// 取批抛错：旧实现在 `beginUpload` 之后直接抛，按钮会永久 disabled
    func testNextBatchFailureResetsUploadingState() async throws {
        try insertMealViaRepository(makeMeal())
        let failing = FailingOutboxStore(base: outbox)
        failing.failure = .nextBatch
        coordinator = CloudSyncCoordinator(
            context: context, client: client, status: status, outbox: failing
        )

        do {
            _ = try await coordinator.uploadPending()
            XCTFail("取批抛错时应当失败")
        } catch {
            XCTAssertTrue(error is FailingOutboxStore.InjectedFailure)
        }

        XCTAssertFalse(status.isUploading, "取批抛错后必须复位 isUploading")
        XCTAssertEqual(status.lastError, CloudSyncCoordinator.fallbackErrorMessage)
        XCTAssertNil(status.lastUploadAt, "失败不应记为上传成功")
        XCTAssertFalse(status.hasUploaded)
    }

    /// client 抛错 + 写退避也抛错：旧实现在 markFailed 处跳过 failUpload，状态卡死
    func testPushFailureWithMarkFailedThrowingStillResetsUploadingState() async throws {
        try insertMealViaRepository(makeMeal())
        client.setError(CloudAPIError(code: .server, message: "服务端错误", statusCode: 500))
        let failing = FailingOutboxStore(base: outbox)
        failing.failure = .markFailed
        coordinator = CloudSyncCoordinator(
            context: context, client: client, status: status, outbox: failing
        )

        do {
            _ = try await coordinator.uploadPending()
            XCTFail("push 抛错时应当失败")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .server, "退避写入失败不应覆盖原始网络错误")
        }

        XCTAssertFalse(status.isUploading, "push 抛错后必须复位 isUploading")
        XCTAssertEqual(
            status.lastError, "服务端错误（HTTP 500）：服务端错误", "应保留可读的网络错误文案"
        )
        XCTAssertNil(status.lastUploadAt)
        XCTAssertFalse(status.hasUploaded)
    }

    /// 标记完成抛错：旧实现没有兜底，isUploading 永远是 true
    func testMarkCompletedFailureResetsUploadingState() async throws {
        try insertMealViaRepository(makeMeal())
        let failing = FailingOutboxStore(base: outbox)
        failing.failure = .markCompleted
        coordinator = CloudSyncCoordinator(
            context: context, client: client, status: status, outbox: failing
        )

        do {
            _ = try await coordinator.uploadPending()
            XCTFail("标记完成抛错时应当失败")
        } catch {
            XCTAssertTrue(error is FailingOutboxStore.InjectedFailure)
        }

        XCTAssertFalse(status.isUploading, "标记完成抛错后必须复位 isUploading")
        XCTAssertEqual(status.lastError, CloudSyncCoordinator.fallbackErrorMessage)
        XCTAssertNil(status.lastUploadAt, "行未清理成功，不应记为上传成功")
        XCTAssertFalse(status.hasUploaded)
        XCTAssertEqual(try outbox.pendingCount(), 1, "行仍留在队列里待重试")
    }

    // MARK: - 全量入队

    func testEnqueueAllCoversEveryEntityType() async throws {
        let now = TestSupport.date(y: 10, d: 27, hour: 13)
        let meal = makeMeal(name: "全量餐")
        let weight = WeightRecord(date: TestSupport.date(y: 10, d: 27, hour: 7), weightKg: 70.2)
        let journal = DailyJournal(date: TestSupport.date(y: 10, d: 27, hour: 0), text: "小记")
        let advice = DailyAdvice(
            date: TestSupport.date(y: 10, d: 27, hour: 8), content: "多走路",
            generatedAt: TestSupport.date(y: 10, d: 27, hour: 8, minute: 5),
            modelTag: "glm-4.7", channel: DailyAdvice.Channel.exercise
        )
        let snapshot = DailyHealthSnapshot(
            date: TestSupport.date(y: 10, d: 27, hour: 0),
            activeKcal: 620, restingKcal: 1650, sleepMinutes: 412,
            avgHR: 68, hrvMS: 42, hrvSource: HRVSource.appleSDNN.rawValue,
            workoutsJSON: try workoutJSON(),
            syncedAt: TestSupport.date(y: 10, d: 27, hour: 8)
        )
        context.insert(meal)
        context.insert(weight)
        context.insert(journal)
        context.insert(advice)
        context.insert(snapshot)
        try context.save()

        let scanned = try coordinator.enqueueAll(at: now)
        XCTAssertEqual(scanned, 6, "餐/体重/小记/建议/快照/运动")
        XCTAssertEqual(try outbox.pendingCount(), 6)
        XCTAssertEqual(status.pendingCount, 6)

        let cleared = try await coordinator.uploadPending(now: now)
        XCTAssertEqual(cleared, 6)
        let request = try XCTUnwrap(client.pushRequests.first)
        XCTAssertEqual(request.changes.meals.count, 1)
        XCTAssertEqual(request.changes.weights.count, 1)
        XCTAssertEqual(request.changes.journals.count, 1)
        XCTAssertEqual(request.changes.advices.count, 1)
        XCTAssertEqual(request.changes.healthSnapshots.count, 1)
        XCTAssertEqual(request.changes.workouts.count, 1)
        XCTAssertEqual(request.changes.totalCount, 6)

        XCTAssertEqual(request.changes.weights.first?.weightKg, 70.2)
        XCTAssertEqual(request.changes.journals.first?.text, "小记")
        XCTAssertEqual(request.changes.advices.first?.channel, DailyAdvice.Channel.exercise)
        XCTAssertEqual(request.changes.healthSnapshots.first?.healthKit?.activeKcal, 620)
        XCTAssertEqual(request.changes.healthSnapshots.first?.healthKit?.hrvSource, "apple-sdnn")
        XCTAssertEqual(request.changes.workouts.first?.uuid, "WORKOUT-1")
        XCTAssertEqual(try outbox.pendingCount(), 0)
    }

    func testEnqueueAllIsIdempotent() throws {
        context.insert(makeMeal())
        try context.save()

        try coordinator.enqueueAll()
        try coordinator.enqueueAll()
        XCTAssertEqual(try outbox.pendingCount(), 1, "重复全量不应叠加行")
    }

    func testGarminOnlySnapshotUploadsWithoutHealthKitObject() async throws {
        let snapshot = DailyHealthSnapshot(
            date: TestSupport.date(y: 10, d: 27, hour: 0),
            activeKcal: 0, restingKcal: 0, sleepMinutes: 0, avgHR: 0,
            syncedAt: TestSupport.date(y: 10, d: 27, hour: 8)
        )
        snapshot.hrvLastNightAvg = 46
        snapshot.stressAvg = 31
        context.insert(snapshot)
        try context.save()

        try coordinator.enqueueAll()
        _ = try await coordinator.uploadPending()

        let dto = try XCTUnwrap(client.pushRequests.first?.changes.healthSnapshots.first)
        XCTAssertNil(dto.healthKit)
        XCTAssertEqual(dto.garmin?.hrvLastNightAvg, 46)
        XCTAssertEqual(dto.garmin?.hrvMetric, "RMSSD")
    }

    // MARK: - 照片开关

    func testPhotosAreNotUploadedByDefault() async throws {
        let meal = makeMeal(photoData: Data("jpg".utf8), additionalPhotos: [Data("jpg2".utf8)])
        try insertMealViaRepository(meal)

        _ = try await coordinator.uploadPending()

        XCTAssertTrue(client.photoCalls.isEmpty, "Sprint 1 默认只传照片元数据")
        let photos = try XCTUnwrap(client.pushRequests.first?.changes.meals.first?.photos)
        XCTAssertEqual(photos.map(\.index), [0, 1], "元数据仍随餐食上传")
    }

    func testPhotoUploadEnabledUploadsEveryPhoto() async throws {
        coordinator.photoUploadEnabled = true
        let meal = makeMeal(photoData: Data("jpg".utf8), additionalPhotos: [Data("jpg2".utf8)])
        try insertMealViaRepository(meal)

        _ = try await coordinator.uploadPending()

        XCTAssertEqual(client.photoCalls.count, 2)
        XCTAssertEqual(client.photoCalls.map(\.index), [0, 1])
        XCTAssertEqual(client.photoCalls.first?.mealID, meal.id)
    }

    // MARK: - 错误脱敏

    func testErrorMessagesDoNotLeakCredentials() {
        let apiError = CloudAPIError(
            code: .unauthorized, message: "unauthorized", requestId: "req", statusCode: 401
        )
        let text = CloudSyncCoordinator.errorMessage(apiError)
        XCTAssertFalse(text.contains("Bearer"))
        XCTAssertFalse(text.contains("fjdev_"))
        XCTAssertTrue(text.contains("未授权"))

        XCTAssertEqual(
            CloudSyncCoordinator.errorMessage(URLError(.timedOut)), "请求超时，请稍后重试"
        )
        XCTAssertEqual(
            CloudSyncCoordinator.errorMessage(NSError(domain: "x", code: 1)), "上传失败，请稍后重试"
        )
    }
}

// MARK: - Mock client

/// 只记录请求、不访问网络；用于协调器测试。
final class MockCloudAPIClient: CloudAPIClientProtocol, @unchecked Sendable {
    struct PhotoCall: Equatable {
        var mealID: UUID
        var index: Int
        var byteCount: Int
    }

    private let lock = NSLock()
    private var storedRequests: [SyncPushRequest] = []
    private var storedError: Error?
    private var storedPhotos: [PhotoCall] = []
    private var storedHealthCalls = 0
    private var storedRegistrationCalls = 0

    var pushRequests: [SyncPushRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storedRequests
    }

    var photoCalls: [PhotoCall] {
        lock.lock()
        defer { lock.unlock() }
        return storedPhotos
    }

    var healthCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedHealthCalls
    }

    var registrationCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedRegistrationCalls
    }

    func setError(_ error: Error?) {
        lock.lock()
        storedError = error
        lock.unlock()
    }

    func health() async throws -> CloudHealth {
        let error = lock.withLock { () -> Error? in
            storedHealthCalls += 1
            return storedError
        }
        if let error { throw error }
        return CloudHealth(status: "ok", schemaVersion: 1, serverTime: .now)
    }

    func registerDevice(
        name: String, platform: String, appVersion: String, registrationToken: String
    ) async throws -> DeviceRegistration {
        let error = lock.withLock { () -> Error? in
            storedRegistrationCalls += 1
            return storedError
        }
        if let error { throw error }
        return DeviceRegistration(
            deviceId: "mock-device", accountId: "mock-account",
            apiKey: "mock-key", apiKeyPrefix: "mock-key…"
        )
    }

    func push(_ request: SyncPushRequest) async throws -> SyncPushResponse {
        let error = lock.withLock { () -> Error? in
            storedRequests.append(request)
            return storedError
        }
        if let error { throw error }
        return SyncPushResponse(batchId: request.batchId)
    }

    func uploadPhoto(mealID: UUID, index: Int, data: Data) async throws {
        let error = lock.withLock { () -> Error? in
            if storedError == nil {
                storedPhotos.append(PhotoCall(mealID: mealID, index: index, byteCount: data.count))
            }
            return storedError
        }
        if let error { throw error }
    }

    // MARK: - 只读端点

    // 协调器测试只覆盖 push / health / register / 照片上传，读取端点不在本 Mock 的职责内。
    // 这里选择 fatalError 而不是返回伪造的空 envelope：一旦有测试误用读取端点，
    // 会立即以明确消息失败，而不是拿到「看起来正常但内容是假」的数据。
    private func unimplementedRead(_ name: String) -> Never {
        fatalError("MockCloudAPIClient 未实现只读端点 \(name)：协调器测试不应调用读取能力")
    }

    func fetchMe() async throws -> CloudMe { unimplementedRead("fetchMe") }

    func fetchMeals(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudMeal> {
        unimplementedRead("fetchMeals")
    }

    func fetchMeal(id: String) async throws -> CloudEnvelope<CloudMeal> {
        unimplementedRead("fetchMeal")
    }

    func fetchWeights(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudWeight> {
        unimplementedRead("fetchWeights")
    }

    func fetchJournals(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudJournal> {
        unimplementedRead("fetchJournals")
    }

    func fetchAdvices(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudAdvice> {
        unimplementedRead("fetchAdvices")
    }

    func fetchHealthSnapshots(
        _ query: CloudListQuery
    ) async throws -> CloudListEnvelope<CloudHealthSnapshot> {
        unimplementedRead("fetchHealthSnapshots")
    }

    func fetchWorkouts(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudWorkout> {
        unimplementedRead("fetchWorkouts")
    }

    func fetchExport(
        includeDeleted: Bool, includePhotos: Bool
    ) async throws -> CloudEnvelope<CloudExportData> {
        unimplementedRead("fetchExport")
    }
}


// MARK: - 可注入抛错的 outbox 包装

/// 只拦截指定步骤并抛错，其余调用转交真实 `CloudOutboxStore`；
/// 用来验证协调器在取批 / 标记完成 / 写退避失败时仍能复位上传状态。
@MainActor
final class FailingOutboxStore: CloudOutboxStoreProtocol {
    enum Step {
        case nextBatch
        case markCompleted
        case markFailed
    }

    struct InjectedFailure: LocalizedError {
        var errorDescription: String? { "测试注入的 outbox 失败" }
    }

    var failure: Step?
    private let base: CloudOutboxStore

    init(base: CloudOutboxStore) {
        self.base = base
    }

    @discardableResult
    func enqueue(
        entityType: CloudEntityType, entityID: UUID, operation: CloudOperation,
        at date: Date, save: Bool
    ) throws -> CloudOutbox {
        try base.enqueue(
            entityType: entityType, entityID: entityID, operation: operation,
            at: date, save: save
        )
    }

    @discardableResult
    func enqueue(
        entityType: CloudEntityType, entityID: String, operation: CloudOperation,
        at date: Date, save: Bool
    ) throws -> CloudOutbox {
        try base.enqueue(
            entityType: entityType, entityID: entityID, operation: operation,
            at: date, save: save
        )
    }

    func nextBatch(limit: Int, now: Date) throws -> [CloudOutbox] {
        if failure == .nextBatch { throw InjectedFailure() }
        return try base.nextBatch(limit: limit, now: now)
    }

    func pendingCount() throws -> Int {
        try base.pendingCount()
    }

    func markCompleted(_ ids: [UUID]) throws {
        if failure == .markCompleted { throw InjectedFailure() }
        try base.markCompleted(ids)
    }

    func markFailed(_ id: UUID, error: String, nextAttemptAt: Date) throws {
        if failure == .markFailed { throw InjectedFailure() }
        try base.markFailed(id, error: error, nextAttemptAt: nextAttemptAt)
    }
}
