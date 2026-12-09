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
    /// 单批最大 **UTF-8 字节**预算。
    ///
    /// 服务端 `MAX_PAYLOAD_BYTES = 5MB`，超限直接 413；而单条 `text`/`content` 可达 1,000,000 字符，
    /// 100 条必然超限。这里按 4MB 组批，给 envelope / 编码差异留 1MB 余量。
    nonisolated static let batchByteBudget = 4 * 1024 * 1024
    /// 组批时为 envelope 与数组分隔符预留的固定开销（实际远小于此）
    nonisolated static let batchEnvelopeOverhead = 4 * 1024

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
        // 成功后仍要留在状态里的提示（单条超限、照片校验跳过）；
        // 必须在 `finishUpload` 清空 lastError 之后再写回，否则会被一并抹掉
        var postSuccessNotice: String?

        // 单一出口：无论成功返回、提前返回还是抛错，都在这里复位 isUploading。
        defer {
            status.refreshPendingCount(using: outbox)
            if let success {
                status.finishUpload(
                    batchID: success.batchID, uploaded: success.uploaded, at: success.at
                )
                if let postSuccessNotice {
                    status.recordError(postSuccessNotice)
                }
            } else {
                status.failUpload(error: failureMessage ?? Self.fallbackErrorMessage)
            }
        }

        do {
            let rows = try outbox.nextBatch(limit: limit, now: now)
            guard !rows.isEmpty else {
                success = (batchID: nil, uploaded: 0, at: now)
                return 0
            }

            let batch = try buildBatch(rows: rows)

            // E7：单条记录本身就超过字节预算 —— 不静默丢弃，挂起该行（停止自动重试）并记录原因。
            if !batch.oversizedRows.isEmpty {
                let message = Self.oversizedMessage(batch.oversizedRows)
                for row in batch.oversizedRows {
                    try? outbox.markFailed(
                        row.id, error: message, nextAttemptAt: CloudOutboxStore.suspendedRetryDate
                    )
                }
                postSuccessNotice = message
            }

            guard !batch.changes.isEmpty else {
                // 行对应的对象都不存在且操作未知：仍清理它们，避免永久卡在队列里；
                // 因字节预算未装进本批的行保持原样，下一次上传再发。
                try outbox.markCompleted(batch.completedRowIDs)
                success = (batchID: nil, uploaded: 0, at: now)
                return batch.completedRowIDs.count
            }

            let request = SyncPushRequest(batchId: UUID(), sentAt: now, changes: batch.changes)
            let response: SyncPushResponse
            do {
                response = try await client.push(request)
            } catch {
                let message = Self.failureMessage(for: error)
                failureMessage = message
                markFailed(
                    rows: rows.filter { batch.completedRowIDs.contains($0.id) },
                    message: message,
                    retryable: Self.isRetryable(error),
                    now: now
                )
                throw error
            }

            // E2：`skipped` / `conflicts` 表示本批有记录没有落库（LWW 跳过 / 自然键冲突）。
            // 旧实现只要 HTTP 2xx 就删整批，等于把服务端拒绝的数据从本地队列里静默抹掉。
            let rejectedCount = response.skipped + response.conflicts
            if rejectedCount > 0 {
                let message = Self.rejectionMessage(response)
                failureMessage = message
                markFailed(
                    rows: rows.filter { batch.completedRowIDs.contains($0.id) },
                    message: message,
                    retryable: true,
                    now: now
                )
                throw CloudAPIError(code: .pushRejected, message: message)
            }

            // E3：照片先于「删行」上传。摘要不一致属于不可重试的数据问题，
            // 此时保留餐食行（而不是删完才发现照片没传成功），并挂起等人工处理。
            if photoUploadEnabled {
                let outcome = await uploadPhotos(for: batch.meals)
                if let notice = outcome.notice {
                    postSuccessNotice = [postSuccessNotice, notice]
                        .compactMap { $0 }
                        .joined(separator: "；")
                }
                if let failure = outcome.failure {
                    let message = Self.failureMessage(for: failure)
                    failureMessage = message
                    markFailed(
                        rows: rows.filter { batch.completedRowIDs.contains($0.id) },
                        message: message,
                        retryable: Self.isRetryable(failure),
                        now: now
                    )
                    throw failure
                }
            }

            try outbox.markCompleted(batch.completedRowIDs)
            success = (batchID: request.batchId, uploaded: batch.changes.totalCount, at: now)
            return batch.completedRowIDs.count
        } catch {
            // 取批 / 组批 / 标记完成等任意一步抛错：补齐可读文案，状态统一由 defer 复位
            if failureMessage == nil {
                failureMessage = Self.errorMessage(error)
            }
            throw error
        }
    }

    /// 失败行统一收口：可重试 → 指数退避；不可重试 → 挂起到远期（保留行、停止自动重试）。
    /// 写退避本身失败时不覆盖原始错误，只中断后续写（与旧行为一致）。
    private func markFailed(rows: [CloudOutbox], message: String, retryable: Bool, now: Date) {
        for row in rows {
            let nextAttemptAt = retryable
                ? CloudOutboxStore.nextAttemptDate(attempts: row.attempts + 1, now: now)
                : CloudOutboxStore.suspendedRetryDate
            do {
                try outbox.markFailed(row.id, error: message, nextAttemptAt: nextAttemptAt)
            } catch {
                break
            }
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

    /// 单条记录本身超过预算（无法上送）的行
    struct OversizedRow: Equatable {
        var id: UUID
        var entityType: String
        /// 该条记录编码后的 UTF-8 字节数
        var bytes: Int
    }

    /// 组批结果：DTO 变更 + 可上传照片的餐食（照片失败不影响主批次）。
    struct Batch {
        var changes: SyncChanges
        var meals: [Meal]
        /// 进入本次请求的行（DTO 或墓碑）
        var sentRowIDs: [UUID]
        /// 无内容可发（未知实体类型）的行：无需上送，随成功一起清理
        var discardedRowIDs: [UUID]
        /// 单条就超过字节预算、无法上送的行（挂起并提示，不参与本次请求）
        var oversizedRows: [OversizedRow]

        /// 本次可以清理的行（真正发送的 + 无需发送的）
        var completedRowIDs: [UUID] { sentRowIDs + discardedRowIDs }
    }

    /// 行 → 可测量、可追加的组批元素
    private enum BatchElement {
        case meal(MealDTO, Meal)
        case weight(WeightDTO)
        case journal(JournalDTO)
        case advice(AdviceDTO)
        case snapshot(HealthSnapshotDTO)
        case workout(WorkoutDTO)
        case deletion(SyncDeletion)

        /// 单条记录的 UTF-8 字节数：直接用生产编码器测量，
        /// 避免「预算估算」与「实际请求体」两套口径互相漂移。
        func encodedByteCount() throws -> Int {
            switch self {
            case .meal(let dto, _): return try CloudJSON.encode(dto).count
            case .weight(let dto): return try CloudJSON.encode(dto).count
            case .journal(let dto): return try CloudJSON.encode(dto).count
            case .advice(let dto): return try CloudJSON.encode(dto).count
            case .snapshot(let dto): return try CloudJSON.encode(dto).count
            case .workout(let dto): return try CloudJSON.encode(dto).count
            case .deletion(let deletion): return try CloudJSON.encode(deletion).count
            }
        }

        func append(to changes: inout SyncChanges, meals: inout [Meal]) {
            switch self {
            case .meal(let dto, let meal):
                changes.meals.append(dto)
                meals.append(meal)
            case .weight(let dto):
                changes.weights.append(dto)
            case .journal(let dto):
                changes.journals.append(dto)
            case .advice(let dto):
                changes.advices.append(dto)
            case .snapshot(let dto):
                changes.healthSnapshots.append(dto)
            case .workout(let dto):
                changes.workouts.append(dto)
            case .deletion(let deletion):
                changes.deletions.append(deletion)
            }
        }
    }

    /// 把 outbox 行映射为 DTO 并按 UTF-8 字节预算组批。
    ///
    /// - 条数上限由调用方的 `nextBatch(limit:)` 保证（≤100）
    /// - 字节预算默认 4MB（服务端 5MB 上限留 1MB 余量）；装不下的行留在队列里下一批再发，
    ///   既不标记完成也不标记失败
    /// - 单条记录本身超过预算时记入 `oversizedRows`：由调用方挂起并提示，不静默丢弃
    /// - 同 `(entityType, entityID)` 只保留一行，故无需去重
    func buildBatch(
        rows: [CloudOutbox],
        byteBudget: Int = CloudSyncCoordinator.batchByteBudget
    ) throws -> Batch {
        var changes = SyncChanges()
        var meals: [Meal] = []
        var sent: [UUID] = []
        var discarded: [UUID] = []
        var oversized: [OversizedRow] = []

        let overhead = min(Self.batchEnvelopeOverhead, byteBudget)
        let recordLimit = byteBudget - overhead
        // envelope / 数组分隔符的固定开销先扣掉
        var usedBytes = overhead
        var budgetExhausted = false

        for row in rows {
            // 预算已满：后续行保持原样，下一批再组
            if budgetExhausted { break }

            guard let type = row.type else {
                discarded.append(row.id)
                continue
            }

            let element = try batchElement(for: row, type: type)
            let bytes = try element.encodedByteCount()

            if bytes > recordLimit {
                // 单条就超过整批预算：这一行永远发不出去，单独挂起
                oversized.append(
                    OversizedRow(id: row.id, entityType: type.rawValue, bytes: bytes)
                )
                continue
            }
            if usedBytes + bytes > byteBudget {
                budgetExhausted = true
                break
            }

            element.append(to: &changes, meals: &meals)
            usedBytes += bytes
            sent.append(row.id)
        }

        return Batch(
            changes: changes,
            meals: meals,
            sentRowIDs: sent,
            discardedRowIDs: discarded,
            oversizedRows: oversized
        )
    }

    /// 单行 → 组批元素。业务对象已不存在时退化为删除墓碑（与旧实现一致）。
    private func batchElement(
        for row: CloudOutbox, type: CloudEntityType
    ) throws -> BatchElement {
        if row.op == .delete {
            return .deletion(deletion(for: row, type: type))
        }

        switch type {
        case .meal:
            if let id = UUID(uuidString: row.entityID), let meal = try fetchMeal(id: id) {
                return .meal(
                    MealDTO(meal: meal, clientUpdatedAt: row.enqueuedAt, calendar: calendar), meal
                )
            }
            return .deletion(deletion(for: row, type: type))
        case .weight:
            if let id = UUID(uuidString: row.entityID), let record = try fetchWeight(id: id) {
                return .weight(WeightDTO(record: record, clientUpdatedAt: row.enqueuedAt))
            }
            return .deletion(deletion(for: row, type: type))
        case .journal:
            if let id = UUID(uuidString: row.entityID), let journal = try fetchJournal(id: id) {
                return .journal(
                    JournalDTO(
                        journal: journal, clientUpdatedAt: row.enqueuedAt, calendar: calendar
                    )
                )
            }
            return .deletion(deletion(for: row, type: type))
        case .advice:
            if let id = UUID(uuidString: row.entityID), let advice = try fetchAdvice(id: id) {
                return .advice(
                    AdviceDTO(advice: advice, clientUpdatedAt: row.enqueuedAt, calendar: calendar)
                )
            }
            return .deletion(deletion(for: row, type: type))
        case .healthSnapshot:
            if let id = UUID(uuidString: row.entityID), let snapshot = try fetchSnapshot(id: id) {
                return .snapshot(
                    HealthSnapshotDTO(
                        snapshot: snapshot, clientUpdatedAt: row.enqueuedAt, calendar: calendar
                    )
                )
            }
            return .deletion(deletion(for: row, type: type))
        case .workout:
            if let workout = try fetchWorkout(uuid: row.entityID) {
                return .workout(WorkoutDTO(workout: workout))
            }
            return .deletion(deletion(for: row, type: type))
        }
    }

    private func deletion(for row: CloudOutbox, type: CloudEntityType) -> SyncDeletion {
        SyncDeletion(
            entityType: type.rawValue,
            id: row.entityID,
            clientUpdatedAt: row.enqueuedAt
        )
    }

    // MARK: - 照片上传（Sprint 1 预留）

    /// 照片上传结果：
    /// - `notice`：不阻断批次的提示（空照片 / 超限 / 单张网络失败），成功后写进状态
    /// - `failure`：必须阻断批次的失败（目前只有 `photoIntegrityMismatch`）：
    ///   此时不能删餐食行，否则照片永久补不上
    private struct PhotoUploadOutcome {
        var notice: String?
        var failure: Error?
    }

    /// 逐张上传照片：体积/空照片按 R18 跳过并记录原因；
    /// 摘要不一致（服务端内容与本地不同）会中断并回传给调用方，按不可重试处理。
    private func uploadPhotos(for meals: [Meal]) async -> PhotoUploadOutcome {
        var lastNotice: String?
        for meal in meals {
            for (index, data) in meal.allPhotos.enumerated() {
                let validation = CloudPhotoPolicy.validate(data)
                guard validation.isOK else {
                    lastNotice = validation.errorMessage ?? "照片校验失败，已跳过"
                    continue
                }
                do {
                    try await client.uploadPhoto(mealID: meal.id, index: index, data: data)
                } catch let error as CloudAPIError
                    where error.code == .photoIntegrityMismatch
                {
                    return PhotoUploadOutcome(notice: lastNotice, failure: error)
                } catch {
                    lastNotice = "照片上传失败：\(Self.errorMessage(error))"
                }
            }
        }
        return PhotoUploadOutcome(notice: lastNotice, failure: nil)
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

    /// 该错误是否值得自动重试（退避）。
    /// 未知错误按可重试处理：宁可退避重试，也不把本地数据永久挂起。
    nonisolated static func isRetryable(_ error: Error) -> Bool {
        if let apiError = error as? CloudAPIError { return apiError.isRetryable }
        if let urlError = error as? URLError {
            return CloudAPIClient.mapURLError(urlError).isRetryable
        }
        return true
    }

    /// 失败文案：可重试错误保持原始可读描述；
    /// 不可重试错误追加「需处理」指引，让设置页能区分「稍后会好」与「要人去操作」。
    nonisolated static func failureMessage(for error: Error) -> String {
        let base = errorMessage(error)
        guard !isRetryable(error) else { return base }
        return "\(base)（需处理：\(handlingHint(for: error))，已暂停自动重试）"
    }

    /// 不可重试错误的人工处理指引（按服务端错误码分类，不含任何凭据/正文）
    nonisolated static func handlingHint(for error: Error) -> String {
        let code: CloudAPIErrorCode? = if let apiError = error as? CloudAPIError {
            apiError.code
        } else if let urlError = error as? URLError {
            CloudAPIClient.mapURLError(urlError).code
        } else {
            nil
        }

        switch code {
        case .unauthorized, .forbidden:
            return "设备 key 可能已被撤销，请在设置页重新注册设备"
        case .payloadTooLarge:
            return "数据超出服务端上限，请减少单批数据"
        case .unsupportedMediaType:
            return "服务端不接受该内容类型"
        case .validationFailed:
            return "请求未通过服务端校验，需要修正数据"
        case .badRequest:
            return "请求格式不被服务端接受"
        case .notFound:
            return "目标资源在服务端不存在"
        case .photoIntegrityMismatch:
            return "照片摘要校验失败，请重新生成或删除该照片"
        case .notConfigured:
            return "云同步尚未配置，请先注册设备"
        case .decoding:
            return "响应无法解析，请检查客户端与服务端版本"
        default:
            return "需要人工处理后才能继续"
        }
    }

    /// 云端 `skipped`/`conflicts` 的可读状态（含拒绝条数与最近一次时间）。
    /// 全成功（skipped+conflicts==0）时不会调用本方法。
    nonisolated static func rejectionMessage(_ response: SyncPushResponse) -> String {
        let rejected = response.skipped + response.conflicts
        let detail = "冲突 \(response.conflicts) 条、跳过 \(response.skipped) 条"
        let stamp = response.serverTime.formatted(date: .abbreviated, time: .standard)
        if response.accepted.total == 0 {
            return "云端拒绝了本批全部 \(rejected) 条变更（\(detail)），"
                + "已保留待重试，最近一次：\(stamp)"
        }
        return "云端拒绝了 \(rejected) 条变更（\(detail)），已保留待重试，最近一次：\(stamp)"
    }

    /// 单条超预算的可读状态（不静默丢弃）
    nonisolated static func oversizedMessage(_ rows: [OversizedRow]) -> String {
        let largest = rows.map(\.bytes).max() ?? 0
        return "单条数据过大，无法上传：\(rows.count) 条超过 \(batchByteBudget) 字节预算"
            + "（最大 \(largest) 字节），已暂停自动重试"
    }
}
