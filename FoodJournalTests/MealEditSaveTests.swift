import XCTest
import SwiftData
@testable import FoodJournal

/// B-extra 回归：`MealEditView.save()` 落库失败不得静默。
///
/// 旧实现（新增分支）：
/// ```swift
/// try? repository.insert(meal)
/// dismiss()
/// ```
/// 任何 `throw`（outbox 入队失败或 `context.save()` 失败）都被吞掉，界面照常退回，
/// 用户只看到「记录凭空消失」，且没有任何日志——这也是本次排查最耗时的症状。
///
/// View 的 `@State` 无法直接单测，因此把「失败是否允许 dismiss / 是否展示错误」
/// 抽成 `MealEditSave`（实际被 `MealEditView.save()` 调用，模式同 `JournalCrossDaySave`），
/// 在此验证失败分支：不 dismiss、错误文案可读、上下文回滚。
@MainActor
final class MealEditSaveTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        container = try TestSupport.makeContainer()
        context = ModelContext(container)
    }

    override func tearDown() async throws {
        context = nil
        container = nil
    }

    // MARK: - 回退即失败的核心断言

    /// 写入抛错 → 不 dismiss + 有可读错误文案（新增 / 编辑两条分支都要守）
    func testWriteFailureNeverDismissesAndAlwaysShowsError() {
        for operation in [MealEditSave.Operation.insert, .update] {
            let outcome = MealEditSave.persist(
                operation: operation,
                mealName: "番茄牛腩饭"
            ) {
                throw URLError(.cannotWriteToFile)
            }

            XCTAssertFalse(outcome.shouldDismiss, "\(operation) 失败后必须留在编辑页，否则草稿丢失且用户看不到任何反馈")
            let message = try? XCTUnwrap(outcome.errorMessage)
            XCTAssertNotNil(message, "\(operation) 失败必须给出可读错误")
            XCTAssertTrue(message?.contains(operation.rawValue) == true, "错误文案应包含操作类型：\(message ?? "nil")")
            XCTAssertTrue(message?.contains("番茄牛腩饭") == true, "错误文案应包含餐名，便于定位：\(message ?? "nil")")
            XCTAssertTrue(message?.contains("保存失败") == true, "错误文案应说明是保存失败")
        }
    }

    /// 成功路径行为不变：允许 dismiss、无错误
    func testSuccessAllowsDismissWithoutError() {
        var didWrite = false
        let outcome = MealEditSave.persist(operation: .insert, mealName: "燕麦牛奶") {
            didWrite = true
        }
        XCTAssertTrue(didWrite, "persist 必须真的执行写入闭包")
        XCTAssertTrue(outcome.shouldDismiss)
        XCTAssertNil(outcome.errorMessage)
        XCTAssertEqual(outcome, MealEditSave.Outcome.saved)
    }

    /// 空餐名回落到「未命名一餐」，文案不会出现空引号
    func testBlankMealNameFallsBackToPlaceholder() {
        let outcome = MealEditSave.persist(operation: .insert, mealName: "   ") {
            throw NSError(domain: "CloudOutbox", code: 1)
        }
        XCTAssertFalse(outcome.shouldDismiss)
        XCTAssertTrue(outcome.errorMessage?.contains("未命名一餐") == true)
    }

    // MARK: - 与真实仓储/上下文的接线

    /// 真实仓储写入失败（stub 抛错）时，`persist` 必须把错误原样映射成可读提示
    func testPersistSurfacesRepositoryInsertError() {
        let stub = ThrowingMealRepository()
        let meal = Meal(date: .now, mealType: .lunch, name: "鸡胸沙拉", items: [])

        let outcome = MealEditSave.persist(operation: .insert, mealName: meal.name) {
            try stub.insert(meal)
        }

        XCTAssertEqual(stub.insertCallCount, 1, "写入必须真的被调用（不能提前 return）")
        XCTAssertFalse(outcome.shouldDismiss)
        XCTAssertTrue(outcome.errorMessage?.contains(ThrowingMealRepository.failureMessage) == true,
                      "应展示仓储抛出的可读原因：\(outcome.errorMessage ?? "nil")")
    }

    /// 失败时回滚上下文：不留下「半插入」的 Meal（否则用户重试会存成两份）
    func testFailureRollsBackUnsavedContextChanges() throws {
        let outbox = CloudOutboxStore(context: context)
        let meal = Meal(date: .now, mealType: .lunch, name: "回滚测试", items: [])

        let outcome = MealEditSave.persist(
            operation: .insert,
            mealName: meal.name,
            context: context
        ) {
            // 模拟「对象与 outbox 行已进上下文，但 context.save() 抛错」：
            // 这正是 MealRepository.insert 走到最后一步失败时的上下文形态
            context.insert(meal)
            try outbox.enqueue(entityType: .meal, entityID: meal.id, operation: .upsert, save: false)
            throw NSError(domain: "SwiftData", code: 1)
        }

        XCTAssertFalse(outcome.shouldDismiss)
        let stored = try context.fetch(FetchDescriptor<Meal>())
        XCTAssertTrue(stored.isEmpty, "失败后必须回滚，上下文里不应残留半插入的 Meal")
        let queued = try context.fetch(FetchDescriptor<CloudOutbox>())
        XCTAssertTrue(queued.isEmpty, "失败后必须回滚，不应残留孤儿 outbox 行")
    }

    /// 正常落库走通：真实仓储 + 真实上下文，成功仍然 dismiss
    func testRealRepositoryHappyPathStillSaves() throws {
        let repository = MealRepository(context: context)
        let meal = Meal(date: .now, mealType: .breakfast, name: "豆浆油条", items: [])

        let outcome = MealEditSave.persist(operation: .insert, mealName: meal.name, context: context) {
            try repository.insert(meal)
        }

        XCTAssertTrue(outcome.shouldDismiss)
        XCTAssertNil(outcome.errorMessage)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Meal>()).count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CloudOutbox>()).count, 1, "成功后 outbox 仍有待上传记录")
    }
}

// MARK: - 测试替身

/// 只用于验证「仓储抛错 → 界面提示」的接线，不做任何存储
@MainActor
private final class ThrowingMealRepository: MealRepositoryProtocol {
    static let failureMessage = "outbox 入队失败"
    private(set) var insertCallCount = 0

    func insert(_ meal: Meal) throws {
        insertCallCount += 1
        throw NSError(
            domain: "MealEditSaveTests",
            code: 42,
            userInfo: [NSLocalizedDescriptionKey: Self.failureMessage]
        )
    }

    func delete(_ meal: Meal) throws {}
    func update(_ meal: Meal) throws { throw NSError(domain: "MealEditSaveTests", code: 43) }
    func fetchAll() throws -> [Meal] { [] }
    func fetch(byID id: UUID) throws -> Meal? { nil }
    @available(*, deprecated)
    func fetch(from: Date, to: Date) throws -> [Meal] { [] }
    func fetch(businessDaysFrom startAnchor: Date, to endAnchor: Date) throws -> [Meal] { [] }
}