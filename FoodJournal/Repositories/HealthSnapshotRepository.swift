import Foundation
import SwiftData

/// 每日健康快照仓库协议：按 date upsert（一天一份，重复写入更新）
@MainActor
protocol HealthSnapshotRepositoryProtocol {
    func snapshot(for date: Date) throws -> DailyHealthSnapshot?
    /// 同一天已存在则更新，否则新建
    @discardableResult
    func upsert(
        date: Date,
        activeKcal: Double,
        restingKcal: Double,
        sleepMinutes: Double,
        sleepStart: Date?,
        sleepEnd: Date?,
        avgHR: Double,
        hrvMS: Double?,
        hrvSource: String?,
        workoutsJSON: String?,
        syncedAt: Date
    ) throws -> DailyHealthSnapshot
    func fetchAll() throws -> [DailyHealthSnapshot]
    /// Garmin 专有字段字段级合并 upsert（不覆盖 HealthKit 字段）
    @discardableResult
    func upsertGarmin(date: Date, fields: GarminSnapshotFields, syncedAt: Date) throws -> DailyHealthSnapshot
    func delete(_ snapshot: DailyHealthSnapshot) throws
}

/// Garmin 快照字段（字段级合并写入，不触碰 HealthKit 写入的既有字段）
struct GarminSnapshotFields {
    var hrvLastNightAvg: Double?
    var hrvWeeklyAvg: Double?
    var hrvBaselineLow: Double?
    var hrvBaselineHigh: Double?
    var bodyBatteryCurrent: Int?
    var stressAvg: Int?
    var deepSleepMin: Double?
    var remSleepMin: Double?
    var sleepScore: Int?
    /// R34：此前未持久化的字段（步数/消耗/睡眠分期/压力/身体电量充放/HRV status/静息心率）以 JSON 落库
    var extraJSON: String?

    init(from data: GarminDailyData) {
        hrvLastNightAvg = data.hrvLastNightAvg
        hrvWeeklyAvg = data.hrvWeeklyAvg
        hrvBaselineLow = data.hrvBaselineLow
        hrvBaselineHigh = data.hrvBaselineHigh
        bodyBatteryCurrent = data.bodyBatteryCurrent
        stressAvg = data.stressAvg.map { Int($0.rounded()) }
        deepSleepMin = data.deepSleepMin
        remSleepMin = data.remSleepMin
        sleepScore = data.sleepScore
        do {
            extraJSON = try GarminExtraMetrics(from: data).jsonString()
        } catch {
            // 编码失败（理论上不会发生）时退化为不写补充字段，主字段照常落库
            extraJSON = nil
        }
    }

    init(
        hrvLastNightAvg: Double? = nil,
        hrvWeeklyAvg: Double? = nil,
        hrvBaselineLow: Double? = nil,
        hrvBaselineHigh: Double? = nil,
        bodyBatteryCurrent: Int? = nil,
        stressAvg: Int? = nil,
        deepSleepMin: Double? = nil,
        remSleepMin: Double? = nil,
        sleepScore: Int? = nil,
        extraJSON: String? = nil
    ) {
        self.hrvLastNightAvg = hrvLastNightAvg
        self.hrvWeeklyAvg = hrvWeeklyAvg
        self.hrvBaselineLow = hrvBaselineLow
        self.hrvBaselineHigh = hrvBaselineHigh
        self.bodyBatteryCurrent = bodyBatteryCurrent
        self.stressAvg = stressAvg
        self.deepSleepMin = deepSleepMin
        self.remSleepMin = remSleepMin
        self.sleepScore = sleepScore
        self.extraJSON = extraJSON
    }
}

@MainActor
final class HealthSnapshotRepository: HealthSnapshotRepositoryProtocol {
    private let context: ModelContext
    private let calendar: Calendar
    private let outbox: CloudOutboxStore

    init(context: ModelContext, calendar: Calendar = .current, outbox: CloudOutboxStore? = nil) {
        self.context = context
        self.calendar = calendar
        self.outbox = outbox ?? CloudOutboxStore(context: context)
    }

    private func dayRange(for date: Date) -> (start: Date, end: Date)? {
        let start = calendar.startOfDay(for: date)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
        return (start, end)
    }

    func snapshot(for date: Date) throws -> DailyHealthSnapshot? {
        guard let range = dayRange(for: date) else { return nil }
        let start = range.start
        let end = range.end
        let predicate = #Predicate<DailyHealthSnapshot> { snapshot in
            snapshot.date >= start && snapshot.date < end
        }
        var descriptor = FetchDescriptor<DailyHealthSnapshot>(predicate: predicate)
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    /// HealthKit 字段 upsert：入口统一把 `date` 归一化到**自然日 00:00**（R10），
    /// 避免同一自然日因传入带时分的时刻产生语义歧义。
    func upsert(
        date: Date,
        activeKcal: Double,
        restingKcal: Double = 0,
        sleepMinutes: Double,
        sleepStart: Date? = nil,
        sleepEnd: Date? = nil,
        avgHR: Double,
        hrvMS: Double? = nil,
        hrvSource: String? = nil,
        workoutsJSON: String? = nil,
        syncedAt: Date
    ) throws -> DailyHealthSnapshot {
        let day = calendar.startOfDay(for: date)
        if let existing = try snapshot(for: day) {
            existing.date = day
            existing.activeKcal = activeKcal
            existing.restingKcal = restingKcal
            existing.sleepMinutes = sleepMinutes
            existing.sleepStart = sleepStart
            existing.sleepEnd = sleepEnd
            existing.avgHR = avgHR
            existing.hrvMS = hrvMS
            // hrvSource 只描述 hrvMS（Apple SDNN）：仅在本次确实写入 HRV 时更新口径
            if hrvMS != nil, let hrvSource { existing.hrvSource = hrvSource }
            existing.workoutsJSON = workoutsJSON
            existing.syncedAt = syncedAt
            try enqueueUpsert(existing)
            try context.save()
            return existing
        }
        let snapshot = DailyHealthSnapshot(
            date: day,
            activeKcal: activeKcal,
            restingKcal: restingKcal,
            sleepMinutes: sleepMinutes,
            sleepStart: sleepStart,
            sleepEnd: sleepEnd,
            avgHR: avgHR,
            hrvMS: hrvMS,
            hrvSource: hrvMS != nil ? hrvSource : nil,
            workoutsJSON: workoutsJSON,
            syncedAt: syncedAt
        )
        context.insert(snapshot)
        try enqueueUpsert(snapshot)
        try context.save()
        return snapshot
    }

    func fetchAll() throws -> [DailyHealthSnapshot] {
        let descriptor = FetchDescriptor<DailyHealthSnapshot>(sortBy: [SortDescriptor(\.date)])
        return try context.fetch(descriptor)
    }

    /// Garmin 专有字段的字段级合并 upsert：只写 Garmin 字段，
    /// 不覆盖 HealthKit 写入的 activeKcal / sleepMinutes / avgHR 等。
    /// 同日已有快照则原行合并；否则新建一行（HealthKit 字段落 0/nil，等待 HealthKit 同步补齐）。
    ///
    /// R11：佳明 HRV 是 RMSSD，与 Apple SDNN 不同口径，**不得**改写 `hrvSource`
    /// （该字段只描述 `hrvMS`）；佳明口径由 `hrvLastNightAvg` 与 DTO 的 `hrvMetric` 表达。
    ///
    /// B8：逐字段**仅在本次确有值时才写**。某个端点瞬时失败会让对应字段为 nil，
    /// 无条件赋值会把该日已成功落库的值清空；`extraJSON` 则做字段级合并，
    /// 避免只拿到部分端点时把 steps / kcal 等整块丢掉。
    @discardableResult
    func upsertGarmin(date: Date, fields: GarminSnapshotFields, syncedAt: Date) throws -> DailyHealthSnapshot {
        let day = calendar.startOfDay(for: date)
        if let existing = try snapshot(for: day) {
            existing.date = day
            if let value = fields.hrvLastNightAvg { existing.hrvLastNightAvg = value }
            if let value = fields.hrvWeeklyAvg { existing.hrvWeeklyAvg = value }
            if let value = fields.hrvBaselineLow { existing.hrvBaselineLow = value }
            if let value = fields.hrvBaselineHigh { existing.hrvBaselineHigh = value }
            if let value = fields.bodyBatteryCurrent { existing.bodyBatteryCurrent = value }
            if let value = fields.stressAvg { existing.stressAvg = value }
            if let value = fields.deepSleepMin { existing.deepSleepMin = value }
            if let value = fields.remSleepMin { existing.remSleepMin = value }
            if let value = fields.sleepScore { existing.sleepScore = value }
            if let merged = Self.mergeExtraJSON(fields.extraJSON, into: existing.garminExtraJSON) {
                existing.garminExtraJSON = merged
            }
            existing.syncedAt = syncedAt
            try enqueueUpsert(existing)
            try context.save()
            return existing
        }
        let snapshot = DailyHealthSnapshot(
            date: day,
            activeKcal: 0,
            sleepMinutes: 0,
            avgHR: 0,
            garminExtraJSON: fields.extraJSON,
            syncedAt: syncedAt
        )
        snapshot.hrvLastNightAvg = fields.hrvLastNightAvg
        snapshot.hrvWeeklyAvg = fields.hrvWeeklyAvg
        snapshot.hrvBaselineLow = fields.hrvBaselineLow
        snapshot.hrvBaselineHigh = fields.hrvBaselineHigh
        snapshot.bodyBatteryCurrent = fields.bodyBatteryCurrent
        snapshot.stressAvg = fields.stressAvg
        snapshot.deepSleepMin = fields.deepSleepMin
        snapshot.remSleepMin = fields.remSleepMin
        snapshot.sleepScore = fields.sleepScore
        context.insert(snapshot)
        try enqueueUpsert(snapshot)
        try context.save()
        return snapshot
    }

    func delete(_ snapshot: DailyHealthSnapshot) throws {
        try outbox.enqueue(
            entityType: .healthSnapshot, entityID: snapshot.id, operation: .delete, save: false
        )
        context.delete(snapshot)
        try context.save()
    }

    /// 把本次拉到的补充指标合并进既有 JSON：`incoming` 中非 nil 的字段覆盖原值，
    /// 其余字段保留（B8）。
    /// - Returns: nil 表示「本次没有可写内容，保持原值」；否则为合并后的 JSON。
    private static func mergeExtraJSON(_ incoming: String?, into existing: String?) -> String? {
        guard let incoming else { return existing }
        guard let existing,
              var merged = GarminExtraMetrics.decode(existing),
              let new = GarminExtraMetrics.decode(incoming)
        else {
            // 首次写入，或既有 JSON 损坏无法解析：以本次内容为准
            return incoming
        }
        merged.steps = new.steps ?? merged.steps
        merged.activeKcal = new.activeKcal ?? merged.activeKcal
        merged.restingKcal = new.restingKcal ?? merged.restingKcal
        merged.sleepTotalMin = new.sleepTotalMin ?? merged.sleepTotalMin
        merged.lightSleepMin = new.lightSleepMin ?? merged.lightSleepMin
        merged.avgSleepStress = new.avgSleepStress ?? merged.avgSleepStress
        merged.stressMax = new.stressMax ?? merged.stressMax
        merged.bodyBatteryCharged = new.bodyBatteryCharged ?? merged.bodyBatteryCharged
        merged.bodyBatteryDrained = new.bodyBatteryDrained ?? merged.bodyBatteryDrained
        merged.hrvStatus = new.hrvStatus ?? merged.hrvStatus
        merged.restingHeartRate = new.restingHeartRate ?? merged.restingHeartRate
        do {
            if let encoded = try merged.jsonString() { return encoded }
        } catch {
            // 编码失败（理论上不会发生）：保留原值，不制造半截 JSON
            return existing
        }
        return incoming
    }

    /// 健康快照入队（`syncedAt` 已在行内，outbox 的入队时间即变更时间）
    private func enqueueUpsert(_ snapshot: DailyHealthSnapshot) throws {
        try outbox.enqueue(
            entityType: .healthSnapshot, entityID: snapshot.id, operation: .upsert, save: false
        )
    }
}
