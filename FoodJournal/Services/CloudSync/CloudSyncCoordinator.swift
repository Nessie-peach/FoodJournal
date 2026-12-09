import Foundation
import SwiftData

/// 协调器依赖的最小 outbox 能力面（生产实现为 `CloudOutboxStore`）。
///
/// 抽协议只为让测试能注入「取批 / 标记完成 / 标记失败抛错」的失败点，
/// 从而验证上传状态机在异常路径上也能复位；生产路径行为不变。
@MainActor
protocol CloudOutboxStoreProtocol: AnyObject {
    @discardableResult
    func enqueue(
        entityType: CloudEntityType, entityID: UUID, operation: CloudOperation,
        at date: Date, save: Bool
    ) throws -> CloudOutbox
    @discardableResult
    func enqueue(
        entityType: CloudEntityType, entityID: String, operation: CloudOperation,
        at date: Date, save: Bool
    ) throws -> CloudOutbox
    func nextBatch(limit: Int, now: Date) throws -> [CloudOutbox]
    func pendingCount() throws -> Int
    func markCompleted(_ ids: [UUID]) throws
    func markFailed(_ id: UUID, error: String, nextAttemptAt: Date) throws
}

extension CloudOutboxStore: CloudOutboxStoreProtocol {}

/// 云同步协调器（`@MainActor`）：把本地 outbox 变成一批 DTO，调用 `CloudAPIClientProtocol` 上传。
///
/// 设计要点：
/// - **不自动上传**：只在设置页点「立即上传」或显式调用时执行
/// - 取 outbox → 按实体类型加载对象 → 组 `SyncPushRequest` → push → 成功删行 / 失败退避
/// - 业务对象已删除但 outbox 仍有 upsert 行时，发送 `SyncDeletion` 而不是丢弃
/// - 客户端不重试；重试与指数退避全部在这里（`CloudOutboxStore.nextAttemptDate`）
/// - 错误文案已脱敏（`CloudAPIError` 不含 token/请求体），只写状态与 outbox 的 `lastError`
@MainActor
final class CloudSyncCoordinator {
    /// 单批最大条数（服务端限制 ≤100 条 / ≤5MB）
    static let batchLimit = 100

    private let context: ModelContext
    private let client: any CloudAPIClientProtocol
    private let status: CloudSyncStatusStore
    private let outbox: any CloudOutboxStoreProtocol
    private let calendar: Calendar
    /// 非敏感配置来源（读取照片上传开关的持久化值）
    private let defaults: UserDefaults

    init(
        context: ModelContext,
        client: any CloudAPIClientProtocol,
        status: CloudSyncStatusStore = CloudSyncStatusStore(),
        outbox: (any CloudOutboxStoreProtocol)? = nil,
        calendar: Calendar = .current,
        defaults: UserDefaults = .standard
    ) {
        self.context = context
        self.client = client
        self.status = status
        self.outbox = outbox ?? CloudOutboxStore(context: context)
        self.calendar = calendar
        self.defaults = defaults
    }

    // MARK: - 首次全量入队

    /// 扫描全部业务模型并入队 upsert（用于首次上传 / 切换账号后的全量补齐）。
    /// 入队与保存各一次，避免逐条 save；返回本次扫描到的实体条数（合并后的 outbox 行数可能更少）。
    @discardableResult
    func enqueueAll(at date: Date = .now) throws -> Int {
        var scanned = 0

        for meal in try context.fetch(FetchDescriptor<Meal>()) {
            try outbox.enqueue(
                entityType: .meal, entityID: meal.id, operation: .upsert,
                at: date, save: false
            )
            scanned += 1
        }
        for record in try context.fetch(FetchDescriptor<WeightRecord>()) {
            try outbox.enqueue(
                entityType: .weight, entityID: record.id, operation: .upsert,
                at: date, save: false
            )
            scanned += 1
        }
        for journal in try context.fetch(FetchDescriptor<DailyJournal>()) {
            try outbox.enqueue(
                entityType: .journal, entityID: journal.id, operation: .upsert,
                at: date, save: false
            )
            scanned += 1
        }
        for advice in try context.fetch(FetchDescriptor<DailyAdvice>()) {
            try outbox.enqueue(
                entityType: .advice, entityID: advice.id, operation: .upsert,
                at: date, save: false
            )
            scanned += 1
        }
        for snapshot in try context.fetch(FetchDescriptor<DailyHealthSnapshot>()) {
            try outbox.enqueue(
                entityType: .healthSnapshot, entityID: snapshot.id, operation: .upsert,
                at: date, save: false
            )
            scanned += 1
            for workout in WorkoutCodec.decode(snapshot.workoutsJSON) {
                try outbox.enqueue(
                    entityType: .workout, entityID: workout.uuid, operation: .upsert,
                    at: date, save: false
                )
                scanned += 1
            }
        }

        if context.hasChanges {
            try context.save()
        }
        status.updatePendingCount(try outbox.pendingCount())
        return scanned
    }

    // MARK: - 上传

    /// 上传一批待同步变更。
    /// - Returns: 本次成功清理的 outbox 行数（0 表示队列为空或无可发送内容）
    /// - Throws: 网络/服务端错误；失败行已写入退避时间，调用方可稍后重试
    ///
    /// 状态机：本方法是 `CloudSyncStatusStore.isUploading` 的**唯一驱动方**。
    /// `beginUpload()` 之后立即 `defer` 收尾，成功 / 提前返回 / 任意步骤抛错都只走这一处，
    /// 避免异常路径把「立即上传」按钮永久锁死（B5）。
    @discardableResult
    func uploadPending(limit: Int = CloudSyncCoordinator.batchLimit, now: Date = .now) async throws -> Int {
        status.beginUpload()

        // 照片开关按「批次」读取，不在 init 时缓存：设置页改完，下一次上传即生效。
        // 关闭时既不调用 uploadPhoto，也不产生任何照片相关的 outbox 行（照片从不可入队）。
        let photoUploadEnabled = CloudAPIConfig.isPhotoUploadEnabled(in: defaults)

        // 成功收尾所需信息；保持 nil 表示本次上传没有成功完成
        var success: (batchID: UUID?, uploaded: Int, at: Date)?
        // 失败文案；由最先失败的那一步写入，defer 只负责复位状态
        var failureMessage: String?
        // 照片单张失败不影响批次成功，但要保留在状态里（收尾后再写入）
        var photoErrorMessage: String?

        // 单一出口：无论成功返回、提前返回还是抛错，都在这里复位 isUploading。
        defer {
            status.refreshPendingCount(using: outbox)
            if let success {
                status.finishUpload(
                    batchID: success.batchID, uploaded: success.uploaded, at: success.at
                )
            } else {
                status.failUpload(error: failureMessage ?? Self.fallbackErrorMessage)
            }
            if let photoErrorMessage {
                status.recordError(photoErrorMessage)
            }
        }

        do {
            let rows = try outbox.nextBatch(limit: limit, now: now)
            guard !rows.isEmpty else {
                success = (batchID: nil, uploaded: 0, at: now)
                return 0
            }

            let batch = try buildBatch(rows: rows)
            guard !batch.changes.isEmpty else {
                // 行对应的对象都不存在且操作未知：仍清理，避免永久卡在队列里
                try outbox.markCompleted(rows.map(\.id))
                success = (batchID: nil, uploaded: 0, at: now)
                return rows.count
            }

            let request = SyncPushRequest(batchId: UUID(), sentAt: now, changes: batch.changes)
            do {
                _ = try await client.push(request)
            } catch {
                let message = Self.errorMessage(error)
                failureMessage = message
                for row in rows {
                    do {
                        try outbox.markFailed(
                            row.id,
                            error: message,
                            nextAttemptAt: CloudOutboxStore.nextAttemptDate(
                                attempts: row.attempts + 1, now: now
                            )
                        )
                    } catch {
                        // 退避写入失败不覆盖原始网络错误；状态仍由 defer 收尾
                        break
                    }
                }
                throw error
            }

            try outbox.markCompleted(rows.map(\.id))
            success = (batchID: request.batchId, uploaded: batch.changes.totalCount, at: now)

            if photoUploadEnabled {
                photoErrorMessage = await uploadPhotos(for: batch.meals)
            }
            return rows.count
        } catch {
            // 取批 / 组批 / 标记完成等任意一步抛错：补齐可读文案，状态统一由 defer 复位
            if failureMessage == nil {
                failureMessage = Self.errorMessage(error)
            }
            throw error
        }
    }

    /// 首次全量 + 立即上传（设置页按钮）。
    @discardableResult
    func syncNow(now: Date = .now) async throws -> Int {
        // 已有上传在进行时不开第二个并发任务，避免两个 Task 各自收尾互相覆盖
        guard !status.isUploading else { return 0 }
        try enqueueAll(at: now)
        return try await uploadPending(now: now)
    }

    // MARK: - 组批

    /// 组批结果：DTO 变更 + 可上传照片的餐食（照片失败不影响主批次）
    struct Batch {
        var changes: SyncChanges
        var meals: [Meal]
    }

    /// 把 outbox 行映射为 DTO。同 `(entityType, entityID)` 只保留一行，故无需去重。
    func buildBatch(rows: [CloudOutbox]) throws -> Batch {
        var changes = SyncChanges()
        var meals: [Meal] = []

        for row in rows {
            guard let type = row.type else { continue }
            if row.op == .delete {
                changes.deletions.append(deletion(for: row, type: type))
                continue
            }

            switch type {
            case .meal:
                if let id = UUID(uuidString: row.entityID), let meal = try fetchMeal(id: id) {
                    changes.meals.append(
                        MealDTO(meal: meal, clientUpdatedAt: row.enqueuedAt, calendar: calendar)
                    )
                    meals.append(meal)
                } else {
                    changes.deletions.append(deletion(for: row, type: type))
                }
            case .weight:
                if let id = UUID(uuidString: row.entityID), let record = try fetchWeight(id: id) {
                    changes.weights.append(
                        WeightDTO(record: record, clientUpdatedAt: row.enqueuedAt)
                    )
                } else {
                    changes.deletions.append(deletion(for: row, type: type))
                }
            case .journal:
                if let id = UUID(uuidString: row.entityID), let journal = try fetchJournal(id: id) {
                    changes.journals.append(
                        JournalDTO(journal: journal, clientUpdatedAt: row.enqueuedAt, calendar: calendar)
                    )
                } else {
                    changes.deletions.append(deletion(for: row, type: type))
                }
            case .advice:
                if let id = UUID(uuidString: row.entityID), let advice = try fetchAdvice(id: id) {
                    changes.advices.append(
                        AdviceDTO(advice: advice, clientUpdatedAt: row.enqueuedAt, calendar: calendar)
                    )
                } else {
                    changes.deletions.append(deletion(for: row, type: type))
                }
            case .healthSnapshot:
                if let id = UUID(uuidString: row.entityID), let snapshot = try fetchSnapshot(id: id) {
                    changes.healthSnapshots.append(
                        HealthSnapshotDTO(
                            snapshot: snapshot, clientUpdatedAt: row.enqueuedAt, calendar: calendar
                        )
                    )
                } else {
                    changes.deletions.append(deletion(for: row, type: type))
                }
            case .workout:
                if let workout = try fetchWorkout(uuid: row.entityID) {
                    changes.workouts.append(WorkoutDTO(workout: workout))
                } else {
                    changes.deletions.append(deletion(for: row, type: type))
                }
            }
        }
        return Batch(changes: changes, meals: meals)
    }

    private func deletion(for row: CloudOutbox, type: CloudEntityType) -> SyncDeletion {
        SyncDeletion(
            entityType: type.rawValue,
            id: row.entityID,
            clientUpdatedAt: row.enqueuedAt
        )
    }

    // MARK: - 照片上传（Sprint 1 预留）

    /// 逐张上传照片：单张失败只记录状态，不回滚已成功的批次。
    /// 超过 5MB / 空照片按 R18 跳过并记录原因。
    /// - Returns: 最后一条照片错误文案（无错误为 nil），由调用方在状态收尾后写入，
    ///   避免 `finishUpload` 清除批次成功状态时把照片错误一并抹掉。
    private func uploadPhotos(for meals: [Meal]) async -> String? {
        var lastError: String?
        for meal in meals {
            for (index, data) in meal.allPhotos.enumerated() {
                let validation = CloudPhotoPolicy.validate(data)
                guard validation.isOK else {
                    lastError = validation.errorMessage ?? "照片校验失败，已跳过"
                    continue
                }
                do {
                    try await client.uploadPhoto(mealID: meal.id, index: index, data: data)
                } catch {
                    lastError = "照片上传失败：\(Self.errorMessage(error))"
                }
            }
        }
        return lastError
    }

    // MARK: - 读取辅助

    private func fetchMeal(id: UUID) throws -> Meal? {
        var descriptor = FetchDescriptor<Meal>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    private func fetchWeight(id: UUID) throws -> WeightRecord? {
        var descriptor = FetchDescriptor<WeightRecord>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    private func fetchJournal(id: UUID) throws -> DailyJournal? {
        var descriptor = FetchDescriptor<DailyJournal>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    private func fetchAdvice(id: UUID) throws -> DailyAdvice? {
        var descriptor = FetchDescriptor<DailyAdvice>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    private func fetchSnapshot(id: UUID) throws -> DailyHealthSnapshot? {
        var descriptor = FetchDescriptor<DailyHealthSnapshot>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    /// 运动记录不单独成表：按 uuid 在快照的 `workoutsJSON` 里找。
    /// outbox 行数远小于快照数，逐日解码可接受；找到即返回。
    private func fetchWorkout(uuid: String) throws -> WorkoutRecord? {
        let snapshots = try context.fetch(
            FetchDescriptor<DailyHealthSnapshot>(
                sortBy: [SortDescriptor(\.date, order: .reverse)]
            )
        )
        for snapshot in snapshots {
            if let workout = WorkoutCodec.decode(snapshot.workoutsJSON)
                .first(where: { $0.uuid == uuid })
            {
                return workout
            }
        }
        return nil
    }

    // MARK: - 错误脱敏

    /// 无法归类时的兜底文案（不含任何凭据/正文）
    nonisolated static let fallbackErrorMessage = "上传失败，请稍后重试"

    /// 只输出类别文案；不拼接 URL、请求头、token 或响应正文。
    nonisolated static func errorMessage(_ error: Error) -> String {
        if let apiError = error as? CloudAPIError {
            return apiError.errorDescription ?? apiError.code.displayName
        }
        if let urlError = error as? URLError {
            // 映射文案本身已是完整人话（如「请求超时，请稍后重试」），
            // 不再拼 `errorDescription` 的错误码前缀，避免出现「请求超时：请求超时，…」
            return CloudAPIClient.mapURLError(urlError).message
        }
        return fallbackErrorMessage
    }
}
