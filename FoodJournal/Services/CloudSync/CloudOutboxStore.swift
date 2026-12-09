import Foundation
import SwiftData

/// 待上传队列的读写入口（`@MainActor` + `ModelContext`，与现有 Repository 风格一致）。
///
/// 入队与业务写入共用同一个 `ModelContext`：Repository 传入 `save: false` 后由自己
/// 一次性 `context.save()`，保证「业务记录 + outbox」同一次落库，不会本地成功而 outbox 丢失。
@MainActor
final class CloudOutboxStore {
    private let context: ModelContext

    /// 指数退避阶梯（秒）：1 分钟 → 5 分钟 → 15 分钟 → 1 小时；再往上封顶 6 小时
    nonisolated static let backoffSteps: [TimeInterval] = [60, 300, 900, 3600]
    /// 退避上限
    nonisolated static let maxBackoff: TimeInterval = 6 * 3600
    /// 「停止自动重试」的 `nextAttemptAt` 取值。
    ///
    /// 用于不可重试的失败（403 key 被撤销 / 413 体积超限 / 422 校验失败 / 照片摘要不一致）：
    /// 行仍留在队列（`pendingCount` 可见、`lastError` 可读），但 `nextBatch` 的
    /// `nextAttemptAt <= now` 永不成真，等价于挂起等人工处理。
    /// 刻意复用既有字段与既有模型：**不新增 SwiftData 属性**，避免触发迁移。
    nonisolated static let suspendedRetryDate = Date.distantFuture

    /// 该行是否已挂起（停止自动重试）
    nonisolated static func isSuspended(_ row: CloudOutbox) -> Bool {
        isSuspended(nextAttemptAt: row.nextAttemptAt)
    }

    nonisolated static func isSuspended(nextAttemptAt: Date?) -> Bool {
        guard let nextAttemptAt else { return false }
        return nextAttemptAt >= suspendedRetryDate
    }

    init(context: ModelContext) {
        self.context = context
    }

    // MARK: 纯函数

    /// 第 `attempts` 次失败后的重试间隔（attempts 从 1 开始计；≤1 取第一档）
    nonisolated static func backoffInterval(attempts: Int) -> TimeInterval {
        guard attempts > 0 else { return backoffSteps.first ?? 60 }
        let index = min(attempts - 1, backoffSteps.count - 1)
        return min(backoffSteps[index], maxBackoff)
    }

    /// 下一次重试时刻（attempts 为本行已失败次数）
    nonisolated static func nextAttemptDate(
        attempts: Int, now: Date
    ) -> Date {
        now.addingTimeInterval(backoffInterval(attempts: attempts))
    }

    // MARK: 入队

    /// 入队一条变更；同一 `(entityType, entityID)` 已有未完成行时合并。
    ///
    /// 合并规则：
    /// - 操作：delete 优先（已删除的实体不需要再上传内容）
    /// - `enqueuedAt` 刷新为本次时间（排到队尾，并作为 DTO 的 `clientUpdatedAt`）
    /// - `attempts` / `nextAttemptAt` / `lastError` 重置：新的本地变更是新的上传理由
    @discardableResult
    func enqueue(
        entityType: CloudEntityType,
        entityID: String,
        operation: CloudOperation,
        at date: Date = .now,
        save: Bool = true
    ) throws -> CloudOutbox {
        let typeRaw = entityType.rawValue
        if let existing = try pendingRow(entityType: typeRaw, entityID: entityID) {
            existing.operation = CloudOperation.merged(existing.op, operation).rawValue
            existing.enqueuedAt = date
            existing.attempts = 0
            existing.nextAttemptAt = nil
            existing.lastError = nil
            if save { try context.save() }
            return existing
        }
        let row = CloudOutbox(
            entityType: entityType,
            entityID: entityID,
            operation: operation,
            enqueuedAt: date
        )
        context.insert(row)
        if save { try context.save() }
        return row
    }

    /// UUID 版本的入队（业务对象 id 统一用 `uuidString`）
    @discardableResult
    func enqueue(
        entityType: CloudEntityType,
        entityID: UUID,
        operation: CloudOperation,
        at date: Date = .now,
        save: Bool = true
    ) throws -> CloudOutbox {
        try enqueue(
            entityType: entityType,
            entityID: entityID.uuidString,
            operation: operation,
            at: date,
            save: save
        )
    }

    // MARK: 取批

    /// 取一批可上传的行：`nextAttemptAt == nil` 或已到点，按 `enqueuedAt` 升序。
    /// 过滤在内存中完成（outbox 行数远小于业务表），避免可选日期谓词的跨版本差异。
    func nextBatch(limit: Int = 100, now: Date = .now) throws -> [CloudOutbox] {
        guard limit > 0 else { return [] }
        let descriptor = FetchDescriptor<CloudOutbox>(
            sortBy: [SortDescriptor(\.enqueuedAt, order: .forward)]
        )
        let rows = try context.fetch(descriptor)
        let ready = rows.filter { row in
            guard let nextAttemptAt = row.nextAttemptAt else { return true }
            return nextAttemptAt <= now
        }
        return Array(ready.prefix(limit))
    }

    func pendingCount() throws -> Int {
        try context.fetchCount(FetchDescriptor<CloudOutbox>())
    }

    func fetchAll() throws -> [CloudOutbox] {
        try context.fetch(
            FetchDescriptor<CloudOutbox>(sortBy: [SortDescriptor(\.enqueuedAt, order: .forward)])
        )
    }

    /// 查某实体的未完成行（测试与合并逻辑用）
    func pendingRow(entityType: String, entityID: String) throws -> CloudOutbox? {
        let descriptor = FetchDescriptor<CloudOutbox>(
            predicate: #Predicate { row in
                row.entityType == entityType && row.entityID == entityID
            },
            sortBy: [SortDescriptor(\.enqueuedAt, order: .forward)]
        )
        var limited = descriptor
        limited.fetchLimit = 1
        return try context.fetch(limited).first
    }
    // MARK: 完成 / 失败

    /// 上传成功后删除对应行
    func markCompleted(_ ids: [UUID]) throws {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        let rows = try context.fetch(FetchDescriptor<CloudOutbox>())
        for row in rows where idSet.contains(row.id) {
            context.delete(row)
        }
        try context.save()
    }

    /// 上传失败：累加 attempts，写入错误摘要与下次重试时刻
    func markFailed(_ id: UUID, error: String, nextAttemptAt: Date) throws {
        let descriptor = FetchDescriptor<CloudOutbox>(predicate: #Predicate { row in row.id == id })
        guard let row = try context.fetch(descriptor).first else { return }
        row.attempts += 1
        row.lastError = error
        row.nextAttemptAt = nextAttemptAt
        try context.save()
    }

    /// 清空队列（"关闭云同步并清空待上传"或测试用）
    func clear() throws {
        let rows = try context.fetch(FetchDescriptor<CloudOutbox>())
        for row in rows { context.delete(row) }
        try context.save()
    }
}
