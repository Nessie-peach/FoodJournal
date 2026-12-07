import Foundation
import SwiftData

// MARK: - 待同步实体类型

/// 云端待同步实体类型（落库为字符串，便于后续加类型而不改 schema）
enum CloudEntityType: String, CaseIterable, Sendable {
    case meal
    case weight
    case journal
    case advice
    case healthSnapshot
    case workout

    var displayName: String {
        switch self {
        case .meal: return "餐食"
        case .weight: return "体重"
        case .journal: return "小记"
        case .advice: return "建议"
        case .healthSnapshot: return "健康快照"
        case .workout: return "运动"
        }
    }
}

/// 待同步操作：delete 优先于 upsert（同一个实体只要有一次删除，就不需要再上传内容）
enum CloudOperation: String, Sendable {
    case upsert
    case delete

    /// 合并两条操作：delete 胜出，否则保持 upsert
    static func merged(_ existing: CloudOperation, _ incoming: CloudOperation) -> CloudOperation {
        (existing == .delete || incoming == .delete) ? .delete : .upsert
    }
}

// MARK: - Outbox 模型

/// 本地待上传变更队列（App 为唯一写入源，云端只接受推送）。
///
/// 约定：
/// - 同 `(entityType, entityID)` 只保留一行未完成记录（`CloudOutboxStore.enqueue` 负责合并）
/// - `delete` 先入队再删本地对象，因此 outbox 不依赖业务对象仍然存在
/// - 上传成功的行删除；失败的行保留并写入 `attempts` / `nextAttemptAt` / `lastError` 做指数退避
@Model
final class CloudOutbox {
    @Attribute(.unique) var id: UUID
    /// `CloudEntityType.rawValue`
    var entityType: String
    /// 业务对象 id：UUID 用 `uuidString`；运动记录用 `WorkoutRecord.uuid`
    var entityID: String
    /// `CloudOperation.rawValue`
    var operation: String
    /// 入队时间（按此排序取批；同时作为 DTO 的 `clientUpdatedAt`）
    var enqueuedAt: Date
    /// 已失败次数（成功入队/合并时重置为 0）
    var attempts: Int
    /// 下次可重试时间；nil = 立即可取
    var nextAttemptAt: Date?
    /// 最近一次失败原因（只记分类文案，不含正文/令牌）
    var lastError: String?

    init(
        id: UUID = UUID(),
        entityType: CloudEntityType,
        entityID: String,
        operation: CloudOperation,
        enqueuedAt: Date = .now,
        attempts: Int = 0,
        nextAttemptAt: Date? = nil,
        lastError: String? = nil
    ) {
        self.id = id
        self.entityType = entityType.rawValue
        self.entityID = entityID
        self.operation = operation.rawValue
        self.enqueuedAt = enqueuedAt
        self.attempts = attempts
        self.nextAttemptAt = nextAttemptAt
        self.lastError = lastError
    }

    /// 解析后的实体类型（未知字符串返回 nil，读取时跳过而不崩溃）
    var type: CloudEntityType? { CloudEntityType(rawValue: entityType) }

    /// 解析后的操作（未知字符串按 upsert 处理）
    var op: CloudOperation { CloudOperation(rawValue: operation) ?? .upsert }
}
