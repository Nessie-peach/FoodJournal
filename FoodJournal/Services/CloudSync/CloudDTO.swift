import CryptoKit
import Foundation

// MARK: - Schema 常量

/// 云端数据契约的版本与口径常量。
/// `schemaVersion` 只做加法升级：新增可选字段不升版本，删改字段才升版本；
/// 破坏性变更走 `/v2`，不复用本常量。
enum CloudSchema {
    /// 当前 DTO 契约版本
    static let version = 1
    /// 业务日分界小时，复用 App 唯一口径（04:00）
    static let boundaryHour = LogicalDay.boundaryHour
    /// DTO 里的时区标识（生成 envelope 时使用）
    static var currentTimeZoneIdentifier: String { TimeZone.current.identifier }
}

// MARK: - 统一 JSON 编解码

/// 云端契约唯一的 JSON 编解码配置：
/// - 编码：日期统一秒级 ISO8601（`2026-10-27T12:00:01Z`），与 push 契约一致，已由服务端验证
/// - 解码：同时接受服务端 `toIso` 的毫秒格式（`2026-12-07T12:00:00.000Z`）、
///   秒级（`...T12:00:00Z`）、时区偏移（`+08:00`）与任意位数小数秒
/// - 未知字段忽略（Codable 默认行为），便于服务端先行加字段
enum CloudJSON {
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    /// 读取端点的时间戳格式与 push 不同：服务端 `server/src/util/time.ts` 的 `toIso`
    /// 直接用 `Date.toISOString()`，**带 3 位毫秒**（`2026-12-07T12:00:00.000Z`）。
    /// `.iso8601` 策略的宽松程度随 Foundation 实现变化 —— 本机 iOS 27 + Swift 6 运行时已接受
    /// 小数秒，但严格实现（以及历史上基于 `ISO8601DateFormatter.withInternetDateTime` 的实现）
    /// 会直接拒绝；DTO 契约不应依赖这种隐式差异，因此显式固定可接受集合。
    ///
    /// `Date.ISO8601FormatStyle` 是 Sendable 值类型，无需共享可变 formatter；它同时接受：
    /// - `2026-12-07T12:00:00.000Z` / `2026-12-07T12:00:00.123456Z`（任意位数小数秒）
    /// - `2026-12-07T12:00:00Z`（秒级，既有桩数据与请求侧编码格式）
    /// - `2026-12-07T20:00:00+08:00`（带偏移）
    ///
    /// 解析失败抛 `DecodingError.dataCorrupted`（含原始时间戳，便于定位契约问题），
    /// **不静默回退到 `.now`** —— 静默兜底会把服务端格式变更伪装成正常数据。
    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            do {
                return try Date(raw, strategy: Date.ISO8601FormatStyle())
            } catch {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "无法解析 ISO8601 时间戳：\(raw)"
                )
            }
        }
        return decoder
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try makeEncoder().encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try makeDecoder().decode(type, from: data)
    }
}

// MARK: - 日期格式

/// DTO 日期字符串：`businessDay` / `date` 均为设备本地时区的 `yyyy-MM-dd`。
/// 业务日走 `LogicalDay.businessDay(of:)`（04:00 分界）；健康快照走自然日（`Calendar.startOfDay`）。
enum CloudDateFormat {
    static func dayString(_ date: Date, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// 某时刻所属**业务日**的 `yyyy-MM-dd`（04:00 前归前一业务日）
    static func businessDayString(_ date: Date, calendar: Calendar = .current) -> String {
        dayString(LogicalDay.businessDay(of: date, calendar: calendar), calendar: calendar)
    }

    /// 某时刻的**自然日**的 `yyyy-MM-dd`（健康快照口径）
    static func calendarDayString(_ date: Date, calendar: Calendar = .current) -> String {
        dayString(calendar.startOfDay(for: date), calendar: calendar)
    }

    /// 查询参数里的时间戳：秒级 ISO8601（`2026-10-27T12:00:01Z`，UTC）。
    /// 服务端 `parseIsoInstant` 的正则要求带时区，`Z` 满足；与 `toIsoSeconds` 口径一致。
    static func instantString(_ date: Date) -> String {
        Date.ISO8601FormatStyle().format(date)
    }
}

// MARK: - 照片摘要与体积策略

/// 照片摘要（SHA-256 十六进制小写）：用于后续 R2 去重 / 变更检测
enum CloudDigest {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// 照片上传体积策略（R18）：超过上限的照片跳过并在状态里记录错误，不静默上传。
enum CloudPhotoPolicy {
    /// 单张照片上传上限 5MB
    static let maxBytes = 5 * 1024 * 1024
    /// 统一按 JPEG 上传（本地压缩见 `ImageCompression`：1024px / 0.6）
    static let contentType = "image/jpeg"

    enum Validation: Equatable {
        case ok
        case empty
        case tooLarge(bytes: Int)

        var isOK: Bool { self == .ok }

        /// 给用户/状态条看的中文原因（不含照片内容）
        var errorMessage: String? {
            switch self {
            case .ok: return nil
            case .empty: return "空照片，已跳过"
            case .tooLarge(let bytes): return "照片 \(bytes) 字节超过 \(CloudPhotoPolicy.maxBytes) 字节上限，已跳过"
            }
        }
    }

    static func validate(_ data: Data) -> Validation {
        if data.isEmpty { return .empty }
        if data.count > maxBytes { return .tooLarge(bytes: data.count) }
        return .ok
    }
}

// MARK: - Envelope

/// 所有响应/请求的外层信封：携带 schema 版本、生成时间与设备时区口径。
struct CloudEnvelope<Payload: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var generatedAt: Date
    var timeZone: String
    var businessDayBoundaryHour: Int
    var data: Payload

    init(
        data: Payload,
        generatedAt: Date = .now,
        timeZone: String = CloudSchema.currentTimeZoneIdentifier,
        schemaVersion: Int = CloudSchema.version,
        businessDayBoundaryHour: Int = CloudSchema.boundaryHour
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.timeZone = timeZone
        self.businessDayBoundaryHour = businessDayBoundaryHour
        self.data = data
    }
}

// MARK: - 餐食

/// 菜品条目（不含所属餐次：餐食层级已表达归属）
struct FoodItemDTO: Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var calories: Double
    var protein: Double
    var carbs: Double
    var fat: Double
    /// `"official"` / `"estimate"` / nil（手动记录或旧数据）
    var source: String?
}

/// 照片元数据（不内联二进制；二进制走 `PUT /v1/meals/{id}/photos/{index}`）
struct PhotoDTO: Codable, Equatable, Sendable {
    /// 首图 index = 0
    var index: Int
    var contentType: String
    var sizeBytes: Int
    /// SHA-256 十六进制；本地未计算时为空字符串
    var sha256: String
}

/// `PUT /v1/meals/{id}/photos/{index}` 的 200 响应体。
///
/// 服务端回显它实际落库的元数据：客户端据此核对「传上去的字节」与「服务端记下的内容」
/// 是否同一份（`sha256` / `sizeBytes`），避免照片在传输或压缩链路里被悄悄改写。
struct CloudPhotoUploadResponse: Codable, Equatable, Sendable {
    var mealId: String
    var index: Int
    var contentType: String
    var sizeBytes: Int
    /// SHA-256 十六进制小写（与服务端 `sha256Hex` 同格式）
    var sha256: String

    /// 错误文案里只展示摘要前缀：足够定位，又不把整段摘要塞进状态条
    static func shortDigest(_ hex: String) -> String {
        hex.count <= 12 ? hex : "\(hex.prefix(12))…"
    }
}

/// 一餐：`occurredAt` 保留真实时刻，`businessDay` 表达 04:00 分界归属
struct MealDTO: Codable, Equatable, Sendable {
    var id: UUID
    var occurredAt: Date
    var businessDay: String
    var mealType: String
    var name: String
    var items: [FoodItemDTO]
    var photos: [PhotoDTO]
    var clientUpdatedAt: Date
}

// MARK: - 体重 / 小记 / 建议

struct WeightDTO: Codable, Equatable, Sendable {
    var id: UUID
    var occurredAt: Date
    var weightKg: Double
    var clientUpdatedAt: Date
}

/// 小记：`date` 为业务日锚点时刻，`businessDay` 为同一归属的字符串表达
struct JournalDTO: Codable, Equatable, Sendable {
    var id: UUID
    var businessDay: String
    var date: Date
    var text: String
    var clientUpdatedAt: Date
}

/// AI 建议：`channel` 必填（旧本地数据默认 `journal`）
struct AdviceDTO: Codable, Equatable, Sendable {
    var id: UUID
    var businessDay: String
    var date: Date
    var content: String
    var generatedAt: Date
    var modelTag: String
    var channel: String
    var clientUpdatedAt: Date
}

// MARK: - 健康快照

/// HealthKit 指标。缺失一律 `nil`，不用 0 冒充缺失。
struct HealthKitMetricsDTO: Codable, Equatable, Sendable {
    var activeKcal: Double?
    var restingKcal: Double?
    var sleepMinutes: Double?
    var sleepStart: Date?
    var sleepEnd: Date?
    var avgHR: Double?
    /// Apple `heartRateVariabilitySDNN`
    var hrvMS: Double?
    /// 只描述 `hrvMS` 的口径（`"apple-sdnn"`）
    var hrvSource: String?
}

/// 佳明指标：与 HealthKit 分对象，避免 SDNN / RMSSD 混口径。
struct GarminMetricsDTO: Codable, Equatable, Sendable {
    var hrvLastNightAvg: Double?
    var hrvWeeklyAvg: Double?
    var hrvBaselineLow: Double?
    var hrvBaselineHigh: Double?
    /// 佳明 HRV 固定为 RMSSD
    var hrvMetric: String
    var bodyBatteryCurrent: Int?
    var stressAvg: Int?
    var deepSleepMin: Double?
    var remSleepMin: Double?
    var sleepScore: Int?
    // R34：补齐此前未持久化的字段（来自 garminExtraJSON）
    var steps: Int?
    var activeKcal: Double?
    var restingKcal: Double?
    var sleepTotalMin: Double?
    var lightSleepMin: Double?
    var avgSleepStress: Double?
    var stressMax: Double?
    var bodyBatteryCharged: Int?
    var bodyBatteryDrained: Int?
    var hrvStatus: String?
    var restingHeartRate: Int?

    init(
        hrvLastNightAvg: Double? = nil,
        hrvWeeklyAvg: Double? = nil,
        hrvBaselineLow: Double? = nil,
        hrvBaselineHigh: Double? = nil,
        hrvMetric: String = "RMSSD",
        bodyBatteryCurrent: Int? = nil,
        stressAvg: Int? = nil,
        deepSleepMin: Double? = nil,
        remSleepMin: Double? = nil,
        sleepScore: Int? = nil,
        steps: Int? = nil,
        activeKcal: Double? = nil,
        restingKcal: Double? = nil,
        sleepTotalMin: Double? = nil,
        lightSleepMin: Double? = nil,
        avgSleepStress: Double? = nil,
        stressMax: Double? = nil,
        bodyBatteryCharged: Int? = nil,
        bodyBatteryDrained: Int? = nil,
        hrvStatus: String? = nil,
        restingHeartRate: Int? = nil
    ) {
        self.hrvLastNightAvg = hrvLastNightAvg
        self.hrvWeeklyAvg = hrvWeeklyAvg
        self.hrvBaselineLow = hrvBaselineLow
        self.hrvBaselineHigh = hrvBaselineHigh
        self.hrvMetric = hrvMetric
        self.bodyBatteryCurrent = bodyBatteryCurrent
        self.stressAvg = stressAvg
        self.deepSleepMin = deepSleepMin
        self.remSleepMin = remSleepMin
        self.sleepScore = sleepScore
        self.steps = steps
        self.activeKcal = activeKcal
        self.restingKcal = restingKcal
        self.sleepTotalMin = sleepTotalMin
        self.lightSleepMin = lightSleepMin
        self.avgSleepStress = avgSleepStress
        self.stressMax = stressMax
        self.bodyBatteryCharged = bodyBatteryCharged
        self.bodyBatteryDrained = bodyBatteryDrained
        self.hrvStatus = hrvStatus
        self.restingHeartRate = restingHeartRate
    }
}

/// 单条运动记录（从 `DailyHealthSnapshot.workoutsJSON` 解析）
struct WorkoutDTO: Codable, Equatable, Sendable {
    /// 稳定标识：沿用 `WorkoutRecord.uuid`
    var id: String
    var uuid: String
    var activityType: String
    var durationMinutes: Double
    var energyKcal: Double?
    var startAt: Date
}

/// 每日健康快照：`date` 为**自然日** 00:00，不是业务日
struct HealthSnapshotDTO: Codable, Equatable, Sendable {
    var id: UUID
    var date: Date
    var healthKit: HealthKitMetricsDTO?
    var garmin: GarminMetricsDTO?
    var workouts: [WorkoutDTO]
    var syncedAt: Date
    var clientUpdatedAt: Date
}

// MARK: - Push 协议

/// 删除墓碑：本地已物理删除，云端据此软删除
struct SyncDeletion: Codable, Equatable, Sendable {
    var entityType: String
    var id: String
    var clientUpdatedAt: Date
}

/// 一批变更（各表上限由服务端批次限制约束：≤100 条 / ≤5MB）
struct SyncChanges: Codable, Equatable, Sendable {
    var meals: [MealDTO]
    var weights: [WeightDTO]
    var journals: [JournalDTO]
    var advices: [AdviceDTO]
    var healthSnapshots: [HealthSnapshotDTO]
    var workouts: [WorkoutDTO]
    var deletions: [SyncDeletion]

    init(
        meals: [MealDTO] = [],
        weights: [WeightDTO] = [],
        journals: [JournalDTO] = [],
        advices: [AdviceDTO] = [],
        healthSnapshots: [HealthSnapshotDTO] = [],
        workouts: [WorkoutDTO] = [],
        deletions: [SyncDeletion] = []
    ) {
        self.meals = meals
        self.weights = weights
        self.journals = journals
        self.advices = advices
        self.healthSnapshots = healthSnapshots
        self.workouts = workouts
        self.deletions = deletions
    }

    var isEmpty: Bool {
        meals.isEmpty && weights.isEmpty && journals.isEmpty && advices.isEmpty
            && healthSnapshots.isEmpty && workouts.isEmpty && deletions.isEmpty
    }

    /// 变更总条数（用于状态条/日志，不含正文）
    var totalCount: Int {
        meals.count + weights.count + journals.count + advices.count
            + healthSnapshots.count + workouts.count + deletions.count
    }
}

struct SyncPushRequest: Codable, Equatable, Sendable {
    var batchId: UUID
    var sentAt: Date
    var schemaVersion: Int
    var changes: SyncChanges

    init(
        batchId: UUID = UUID(),
        sentAt: Date = .now,
        schemaVersion: Int = CloudSchema.version,
        changes: SyncChanges
    ) {
        self.batchId = batchId
        self.sentAt = sentAt
        self.schemaVersion = schemaVersion
        self.changes = changes
    }
}

/// 各表接收计数（键与 `SyncChanges` 字段一一对应）
struct SyncAcceptedCounts: Codable, Equatable, Sendable {
    var meals: Int
    var weights: Int
    var journals: Int
    var advices: Int
    var healthSnapshots: Int
    var workouts: Int
    var deletions: Int

    init(
        meals: Int = 0,
        weights: Int = 0,
        journals: Int = 0,
        advices: Int = 0,
        healthSnapshots: Int = 0,
        workouts: Int = 0,
        deletions: Int = 0
    ) {
        self.meals = meals
        self.weights = weights
        self.journals = journals
        self.advices = advices
        self.healthSnapshots = healthSnapshots
        self.workouts = workouts
        self.deletions = deletions
    }

    var total: Int {
        meals + weights + journals + advices + healthSnapshots + workouts + deletions
    }
}

struct SyncPushResponse: Codable, Equatable, Sendable {
    var batchId: UUID
    var accepted: SyncAcceptedCounts
    var skipped: Int
    var conflicts: Int
    var serverTime: Date

    init(
        batchId: UUID,
        accepted: SyncAcceptedCounts = SyncAcceptedCounts(),
        skipped: Int = 0,
        conflicts: Int = 0,
        serverTime: Date = .now
    ) {
        self.batchId = batchId
        self.accepted = accepted
        self.skipped = skipped
        self.conflicts = conflicts
        self.serverTime = serverTime
    }
}

// MARK: - 读取端点 DTO（GET /v1/*，服务端只读响应）

/// 任意 JSON 值。
///
/// 服务端 `HealthSnapshot.healthKit` / `garmin` 只声明为 object（`additionalProperties: true`），
/// 内容是历史上 push 上来的 JSON；读取层如实保留原始结构，不在解码时套用 `HealthKitMetricsDTO`
/// / `GarminMetricsDTO`，避免一条旧快照（缺 `hrvMetric` 等必填字段）拖垮整页或整份导出。
indirect enum CloudJSONValue: Codable, Equatable, Sendable {
    case object([String: CloudJSONValue])
    case array([CloudJSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
            return
        }
        if let value = try? container.decode(Double.self) {
            self = .number(value)
            return
        }
        if let value = try? container.decode(String.self) {
            self = .string(value)
            return
        }
        if let value = try? container.decode([CloudJSONValue].self) {
            self = .array(value)
            return
        }
        if let value = try? container.decode([String: CloudJSONValue].self) {
            self = .object(value)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container, debugDescription: "无法识别的 JSON 值"
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    /// 取对象成员（非 object 或键不存在时 nil），便于读取 `healthKit.activeKcal` 之类字段
    subscript(key: String) -> CloudJSONValue? {
        guard case .object(let members) = self else { return nil }
        return members[key]
    }
}

/// 列表 envelope 的 `page`：`nextCursor` 为 null 表示没有下一页（游标不透明，客户端不解析内容）
struct CloudPageInfo: Codable, Equatable, Sendable {
    var limit: Int
    var nextCursor: String?
}

/// 列表响应 envelope（服务端 `read/query.ts` 的 `listEnvelope`）：
/// `{schemaVersion, generatedAt, timeZone, businessDayBoundaryHour, data, page}`
struct CloudListEnvelope<Item: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var generatedAt: Date
    var timeZone: String
    var businessDayBoundaryHour: Int
    var data: [Item]
    var page: CloudPageInfo
}

/// `GET /v1/me`：当前凭据对应的账户 / 主体 / scope（不含任何完整 key）
struct CloudMe: Codable, Equatable, Sendable {
    struct Account: Codable, Equatable, Sendable {
        var id: String
        /// `"anonymous"` / `"user"`
        var type: String
        var createdAt: Date
    }

    /// 设备 key 与只读 client key 的字段并集：`platform`/`appVersion`/`lastSeenAt` 仅设备，
    /// `lastUsedAt` 仅 client，其余按端点必填；缺失字段解码为 nil。
    struct Principal: Codable, Equatable, Sendable {
        /// `"device"` / `"client"`
        var type: String
        var id: String
        var keyPrefix: String
        var name: String?
        var platform: String?
        var appVersion: String?
        var createdAt: Date
        var lastSeenAt: Date?
        var lastUsedAt: Date?
    }

    var account: Account
    var principal: Principal
    var scopes: [String]
}

/// 餐食里的菜品（服务端 `FoodItemDto`）
struct CloudFoodItem: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var calories: Double
    var protein: Double
    var carbs: Double
    var fat: Double
    var source: String?
}

/// 餐食照片元数据（服务端 `MealPhotoDto`）：`url` 是**相对路径**，取二进制要带 key 请求
struct CloudMealPhoto: Codable, Equatable, Sendable {
    var index: Int
    var contentType: String
    var sizeBytes: Int
    var sha256: String
    var url: String
}

/// 读取侧餐食（服务端 `MealDto`）：比 push 侧 `MealDTO` 多 `serverUpdatedAt` 与照片 `url`；
/// `deletedAt` 只在 `/v1/export?includeDeleted=true` 时出现在 JSON 里（未删为 null）。
struct CloudMeal: Codable, Equatable, Sendable {
    var id: String
    var occurredAt: Date
    var businessDay: String
    var mealType: String
    var name: String
    var items: [CloudFoodItem]
    var photos: [CloudMealPhoto]
    var clientUpdatedAt: Date
    var serverUpdatedAt: Date
    var deletedAt: Date?
}

/// 读取侧体重（服务端 `WeightDto`）
struct CloudWeight: Codable, Equatable, Sendable {
    var id: String
    var occurredAt: Date
    var weightKg: Double
    var clientUpdatedAt: Date
    var serverUpdatedAt: Date
    var deletedAt: Date?
}

/// 读取侧小记（服务端 `JournalDto`）
struct CloudJournal: Codable, Equatable, Sendable {
    var id: String
    var businessDay: String
    var date: Date
    var text: String
    var clientUpdatedAt: Date
    var serverUpdatedAt: Date
    var deletedAt: Date?
}

/// 读取侧建议（服务端 `AdviceDto`）：`channel` 为 `journal` / `exercise`
struct CloudAdvice: Codable, Equatable, Sendable {
    var id: String
    var businessDay: String
    var date: Date
    var content: String
    var generatedAt: Date
    var modelTag: String
    var channel: String
    var clientUpdatedAt: Date
    var serverUpdatedAt: Date
    var deletedAt: Date?
}

/// 读取侧运动（服务端 `WorkoutDto`）
struct CloudWorkout: Codable, Equatable, Sendable {
    var id: String
    var uuid: String
    var activityType: String
    var durationMinutes: Double
    var energyKcal: Double?
    var startAt: Date
    var clientUpdatedAt: Date
    var serverUpdatedAt: Date
    var deletedAt: Date?
}

/// 读取侧健康快照（服务端 `HealthSnapshotDto`）：`workouts` 为同一归属日（UTC 自然日）的运动
struct CloudHealthSnapshot: Codable, Equatable, Sendable {
    var id: String
    var date: Date
    /// 原始 JSON 对象；缺失或服务端 JSON 损坏时为 null
    var healthKit: CloudJSONValue?
    var garmin: CloudJSONValue?
    var workouts: [CloudWorkout]
    var syncedAt: Date
    var clientUpdatedAt: Date
    var serverUpdatedAt: Date
    var deletedAt: Date?
}

/// `GET /v1/export` 的 `data`：各实体全集（不分页；不含凭据 / account_id / R2 key）
struct CloudExportData: Codable, Equatable, Sendable {
    var meals: [CloudMeal]
    var weights: [CloudWeight]
    var journals: [CloudJournal]
    var advices: [CloudAdvice]
    var healthSnapshots: [CloudHealthSnapshot]
    var workouts: [CloudWorkout]
}

// MARK: - 设备注册与健康检查

struct DeviceRegistration: Codable, Equatable, Sendable {
    var deviceId: String
    var accountId: String
    /// 只在注册响应里出现一次；客户端存 Keychain，不落 UserDefaults、不打日志
    var apiKey: String
    /// 展示用前缀（如 `fjdev_ab12…`）
    var apiKeyPrefix: String
    /// 服务端 201 明确返回的权限范围（设备固定为 `sync:write` / `read:self` 等）。
    /// 旧实现缺失该字段时按空数组解码，保持向后兼容；空数组表示「服务端未告知」，
    /// 客户端不据此收紧任何本地行为。
    var scopes: [String] = []
}

extension DeviceRegistration {
    private enum CodingKeys: String, CodingKey {
        case deviceId
        case accountId
        case apiKey
        case apiKeyPrefix
        case scopes
    }

    /// 自定义解码只为给 `scopes` 一个「缺失 → 空数组」的默认值：
    /// Swift 自动合成的 `Decodable` 不会使用属性默认值，缺字段会直接抛错。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            deviceId: try container.decode(String.self, forKey: .deviceId),
            accountId: try container.decode(String.self, forKey: .accountId),
            apiKey: try container.decode(String.self, forKey: .apiKey),
            apiKeyPrefix: try container.decode(String.self, forKey: .apiKeyPrefix),
            scopes: try container.decodeIfPresent([String].self, forKey: .scopes) ?? []
        )
    }
}

struct CloudHealth: Codable, Equatable, Sendable {
    var status: String
    var schemaVersion: Int
    /// 服务端 `toIso` 的毫秒时间戳（`2026-12-07T12:00:00.000Z`），由 `CloudJSON.makeDecoder()` 兼容
    var serverTime: Date
    /// 服务端 `/v1/health` 始终返回（`version.ts` 的 `MIN_APP_VERSION`，当前 `1.2`）；
    /// 保留可选以兼容更早的简化实现，不把「缺失」当成错误。
    var minAppVersion: String?

    init(status: String, schemaVersion: Int, serverTime: Date, minAppVersion: String? = nil) {
        self.status = status
        self.schemaVersion = schemaVersion
        self.serverTime = serverTime
        self.minAppVersion = minAppVersion
    }
}

// MARK: - 错误

/// 服务端错误体（`{ code, message, requestId }`）
struct CloudErrorBody: Codable, Equatable, Sendable {
    var code: String?
    var message: String?
    var requestId: String?
}

enum CloudAPIErrorCode: String, Codable, Equatable, Sendable {
    case badRequest
    case unauthorized
    case forbidden
    case notFound
    case conflict
    case unsupportedMediaType
    case payloadTooLarge
    case validationFailed
    case rateLimited
    case server
    case timeout
    case network
    case decoding
    case invalidURL
    case notConfigured
    case photoIntegrityMismatch
    case pushRejected
    case unknown

    var displayName: String {
        switch self {
        case .badRequest: return "请求格式错误"
        case .unauthorized: return "未授权"
        case .forbidden: return "无权限"
        case .notFound: return "未找到"
        case .conflict: return "冲突"
        case .unsupportedMediaType: return "内容类型不支持"
        case .payloadTooLarge: return "请求过大"
        case .validationFailed: return "校验失败"
        case .rateLimited: return "请求过于频繁"
        case .server: return "服务端错误"
        case .timeout: return "请求超时"
        case .network: return "网络不可用"
        case .decoding: return "响应解析失败"
        case .invalidURL: return "端点地址无效"
        case .notConfigured: return "云同步未配置"
        case .photoIntegrityMismatch: return "照片摘要不一致"
        case .pushRejected: return "云端拒绝接收"
        case .unknown: return "未知错误"
        }
    }
}

/// 云 API 错误：只含 code / message / statusCode / requestId，
/// **绝不携带** token、请求头、请求体或响应正文，避免敏感信息进日志。
struct CloudAPIError: Error, Equatable, Sendable, LocalizedError {
    var code: CloudAPIErrorCode
    var message: String
    var requestId: String?
    var statusCode: Int?

    init(
        code: CloudAPIErrorCode,
        message: String,
        requestId: String? = nil,
        statusCode: Int? = nil
    ) {
        self.code = code
        self.message = message
        self.requestId = requestId
        self.statusCode = statusCode
    }

    var errorDescription: String? {
        if let statusCode {
            return "\(code.displayName)（HTTP \(statusCode)）：\(message)"
        }
        return "\(code.displayName)：\(message)"
    }

    /// 失败后是否值得自动重试（退避重试）；由 `CloudSyncCoordinator` 据此决定写退避还是挂起。
    ///
    /// 可重试：网络中断 / 超时 / 5xx / 429 —— 条件可能自行恢复。
    /// 不可重试：请求本身有问题（400/415/422）、凭据失效（401/403）、资源不存在（404）、
    /// 体积超限（413）以及本地数据/契约问题（摘要不一致、解码失败）。
    /// 这些重试只会无限重复同一个失败，必须在状态里要求人工处理。
    var isRetryable: Bool {
        switch code {
        case .timeout, .network, .rateLimited, .server:
            return true
        case .badRequest, .unauthorized, .forbidden, .notFound, .conflict,
             .unsupportedMediaType, .payloadTooLarge, .validationFailed,
             .decoding, .invalidURL, .notConfigured, .photoIntegrityMismatch,
             .pushRejected, .unknown:
            return false
        }
    }

    /// 状态码 → 错误码（客户端不重试，重试由 Coordinator 负责）。
    /// 覆盖 `server/src/errors.ts` 实际会返回的全部状态码（400/401/403/404/409/413/415/422/429/5xx）。
    static func code(forStatusCode status: Int) -> CloudAPIErrorCode {
        switch status {
        case 400: return .badRequest
        case 401: return .unauthorized
        case 403: return .forbidden
        case 404: return .notFound
        case 409: return .conflict
        case 413: return .payloadTooLarge
        case 415: return .unsupportedMediaType
        case 422: return .validationFailed
        case 429: return .rateLimited
        case 500...599: return .server
        default: return .unknown
        }
    }

    static func http(
        status: Int, body: Data?, requestId: String? = nil
    ) -> CloudAPIError {
        var decoded: CloudErrorBody?
        if let body {
            do {
                decoded = try CloudJSON.decode(CloudErrorBody.self, from: body)
            } catch {
                // 错误体不是标准格式：只回退到状态码文案，不记录正文（可能含敏感信息）
                decoded = nil
            }
        }
        let code = code(forStatusCode: status)
        let message = decoded?.message?.isEmpty == false
            ? (decoded?.message ?? code.displayName)
            : code.displayName
        return CloudAPIError(
            code: code,
            message: message,
            requestId: decoded?.requestId ?? requestId,
            statusCode: status
        )
    }
}

// MARK: - 模型 → DTO 映射

extension FoodItemDTO {
    init(item: FoodItem) {
        self.init(
            id: item.id,
            name: item.name,
            calories: item.calories,
            protein: item.protein,
            carbs: item.carbs,
            fat: item.fat,
            source: item.source
        )
    }
}

extension PhotoDTO {
    init(index: Int, data: Data) {
        self.init(
            index: index,
            contentType: CloudPhotoPolicy.contentType,
            sizeBytes: data.count,
            sha256: CloudDigest.sha256Hex(data)
        )
    }
}

extension MealDTO {
    /// 模型 → DTO：菜品顺序沿用 `meal.items`，照片首图 index 0（`allPhotos` 已保证）
    init(meal: Meal, clientUpdatedAt: Date, calendar: Calendar = .current) {
        self.init(
            id: meal.id,
            occurredAt: meal.date,
            businessDay: CloudDateFormat.businessDayString(meal.date, calendar: calendar),
            mealType: meal.mealType,
            name: meal.name,
            items: meal.items.map { FoodItemDTO(item: $0) },
            photos: meal.allPhotos.enumerated().map { index, data in
                PhotoDTO(index: index, data: data)
            },
            clientUpdatedAt: clientUpdatedAt
        )
    }
}

extension WeightDTO {
    init(record: WeightRecord, clientUpdatedAt: Date) {
        self.init(
            id: record.id,
            occurredAt: record.date,
            weightKg: record.weightKg,
            clientUpdatedAt: clientUpdatedAt
        )
    }
}

extension JournalDTO {
    init(journal: DailyJournal, clientUpdatedAt: Date, calendar: Calendar = .current) {
        self.init(
            id: journal.id,
            businessDay: CloudDateFormat.businessDayString(journal.date, calendar: calendar),
            date: journal.date,
            text: journal.text,
            clientUpdatedAt: clientUpdatedAt
        )
    }
}

extension AdviceDTO {
    init(advice: DailyAdvice, clientUpdatedAt: Date, calendar: Calendar = .current) {
        self.init(
            id: advice.id,
            businessDay: CloudDateFormat.businessDayString(advice.date, calendar: calendar),
            date: advice.date,
            content: advice.content,
            generatedAt: advice.generatedAt,
            modelTag: advice.modelTag,
            channel: advice.channel,
            clientUpdatedAt: clientUpdatedAt
        )
    }
}

extension WorkoutDTO {
    init(workout: WorkoutRecord) {
        self.init(
            id: workout.uuid,
            uuid: workout.uuid,
            activityType: workout.activityType,
            durationMinutes: workout.durationMinutes,
            energyKcal: workout.energyKcal,
            startAt: workout.startDate
        )
    }
}

extension HealthKitMetricsDTO {
    /// 无 HealthKit 数据时返回 nil（Garmin-only 快照不该出现一个全 0 的 healthKit 对象）。
    /// 模型里 0 等价于「无数据」，故 DTO 一律输出 nil；真实 0 值无法与缺失区分，属于已知限制。
    init?(snapshot: DailyHealthSnapshot) {
        guard snapshot.hasHealthKitData else { return nil }
        self.init(
            activeKcal: snapshot.activeKcal != 0 ? snapshot.activeKcal : nil,
            restingKcal: snapshot.restingKcal != 0 ? snapshot.restingKcal : nil,
            sleepMinutes: snapshot.sleepMinutes > 0 ? snapshot.sleepMinutes : nil,
            sleepStart: snapshot.sleepStart,
            sleepEnd: snapshot.sleepEnd,
            avgHR: snapshot.avgHR > 0 ? snapshot.avgHR : nil,
            hrvMS: snapshot.hrvMS,
            hrvSource: snapshot.hrvMS != nil ? snapshot.hrvSource : nil
        )
    }
}

extension GarminMetricsDTO {
    /// Garmin 字段全空时返回 nil；HRV 口径固定 RMSSD（与 HealthKit SDNN 分对象表达）
    init?(snapshot: DailyHealthSnapshot) {
        guard snapshot.hasGarminData else { return nil }
        let extra = snapshot.garminExtra
        self.init(
            hrvLastNightAvg: snapshot.hrvLastNightAvg,
            hrvWeeklyAvg: snapshot.hrvWeeklyAvg,
            hrvBaselineLow: snapshot.hrvBaselineLow,
            hrvBaselineHigh: snapshot.hrvBaselineHigh,
            hrvMetric: "RMSSD",
            bodyBatteryCurrent: snapshot.bodyBatteryCurrent,
            stressAvg: snapshot.stressAvg,
            deepSleepMin: snapshot.deepSleepMin,
            remSleepMin: snapshot.remSleepMin,
            sleepScore: snapshot.sleepScore,
            steps: extra?.steps,
            activeKcal: extra?.activeKcal,
            restingKcal: extra?.restingKcal,
            sleepTotalMin: extra?.sleepTotalMin,
            lightSleepMin: extra?.lightSleepMin,
            avgSleepStress: extra?.avgSleepStress,
            stressMax: extra?.stressMax,
            bodyBatteryCharged: extra?.bodyBatteryCharged,
            bodyBatteryDrained: extra?.bodyBatteryDrained,
            hrvStatus: extra?.hrvStatus,
            restingHeartRate: extra?.restingHeartRate
        )
    }
}

extension HealthSnapshotDTO {
    /// 模型 → DTO：`date` 归一化到自然日 00:00；运动记录从 `workoutsJSON` 解析
    init(snapshot: DailyHealthSnapshot, clientUpdatedAt: Date, calendar: Calendar = .current) {
        self.init(
            id: snapshot.id,
            date: calendar.startOfDay(for: snapshot.date),
            healthKit: HealthKitMetricsDTO(snapshot: snapshot),
            garmin: GarminMetricsDTO(snapshot: snapshot),
            workouts: HealthKitService.decodeWorkouts(snapshot.workoutsJSON).map {
                WorkoutDTO(workout: $0)
            },
            syncedAt: snapshot.syncedAt,
            clientUpdatedAt: clientUpdatedAt
        )
    }
}
