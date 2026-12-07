import Foundation
import SwiftData

/// 单条运动记录（轻量 JSON 存储于 DailyHealthSnapshot.workoutsJSON）
/// 支撑后续统计页按 activityType 聚合；uuid 用于重复同步去重
struct WorkoutRecord: Codable, Equatable, Hashable {
    /// HKWorkout.uuid 的 uuidString
    var uuid: String
    /// HKWorkoutActivityType 名称，如 "running"、"functionalStrengthTraining"
    var activityType: String
    /// 时长（分钟）
    var durationMinutes: Double
    /// 活动消耗（kcal），可能缺失
    var energyKcal: Double?
    /// 运动开始时间
    var startDate: Date
}

/// HRV 度量口径来源标注（写入 `DailyHealthSnapshot.hrvSource`）。
/// Apple「心率变异性」（HealthKit heartRateVariabilitySDNN）是 SDNN；
/// 佳明 HRV Status 基于 RMSSD——两者不是同一度量，故落库时标注口径，展示时显式区分。
enum HRVSource: String {
    /// Apple HealthKit `heartRateVariabilitySDNN`（SDNN）
    case appleSDNN = "apple-sdnn"
    /// 佳明 HRV Status（基于 RMSSD）
    case garmin = "garmin-hrv"
}

/// 佳明补充指标（R34）：此前只落库部分 Garmin 字段，这里以 JSON 形式补齐
/// steps / activeKcal / restingKcal / 睡眠分期 / 压力 / 身体电量充放 / HRV status / 静息心率。
/// 独立 JSON 而非逐列加字段，避免 SwiftData 宽表继续膨胀；DTO 与备份直接解析该 JSON。
struct GarminExtraMetrics: Codable, Equatable, Sendable {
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

    /// 从佳明单日汇总映射（字段全空时上层不落库）
    init(from data: GarminDailyData) {
        self.init(
            steps: data.steps,
            activeKcal: data.activeKcal,
            restingKcal: data.restingKcal,
            sleepTotalMin: data.sleepTotalMin,
            lightSleepMin: data.lightSleepMin,
            avgSleepStress: data.avgSleepStress,
            stressMax: data.stressMax,
            bodyBatteryCharged: data.bodyBatteryCharged,
            bodyBatteryDrained: data.bodyBatteryDrained,
            hrvStatus: data.hrvStatus,
            restingHeartRate: data.restingHeartRate
        )
    }

    /// 全部字段为空则为空（不写 JSON）
    var isEmpty: Bool {
        steps == nil && activeKcal == nil && restingKcal == nil && sleepTotalMin == nil
            && lightSleepMin == nil && avgSleepStress == nil && stressMax == nil
            && bodyBatteryCharged == nil && bodyBatteryDrained == nil
            && hrvStatus == nil && restingHeartRate == nil
    }

    /// 编码为 JSON 字符串；全空返回 nil
    func jsonString() throws -> String? {
        guard !isEmpty else { return nil }
        let data = try JSONEncoder().encode(self)
        return String(data: data, encoding: .utf8)
    }

    /// 解码 JSON 字符串；nil/空串/损坏数据一律返回 nil（读路径不抛错，避免一条脏数据导致页面崩溃）
    static func decode(_ json: String?) -> GarminExtraMetrics? {
        guard let json, !json.isEmpty, let data = json.data(using: .utf8) else { return nil }
        do {
            return try JSONDecoder().decode(GarminExtraMetrics.self, from: data)
        } catch {
            return nil
        }
    }
}

/// 每日健康快照（来自 Apple Watch / 健康同步）
@Model
final class DailyHealthSnapshot {
    @Attribute(.unique) var id: UUID
    var date: Date
    /// 活动能量（kcal）
    var activeKcal: Double
    /// 静息能量（kcal，基础代谢）；旧数据轻量迁移默认 0
    var restingKcal: Double = 0
    /// 睡眠时长（分钟）
    var sleepMinutes: Double
    /// 当日最早入睡时间（可能缺失）
    var sleepStart: Date?
    /// 当日最晚起床时间（可能缺失）
    var sleepEnd: Date?
    /// 平均心率（bpm）
    var avgHR: Double
    /// 心率变异性（ms，可能缺失）
    var hrvMS: Double?
    /// HRV 度量口径来源标注（"apple-sdnn" / "garmin-hrv"，nil = 未知）。
    /// Apple 的 HRV 是 SDNN，佳明 HRV Status 基于 RMSSD，两者口径不同，不能直接混用展示。
    var hrvSource: String?
    /// 当日运动记录 JSON（[WorkoutRecord]），空为无数据
    var workoutsJSON: String?
    /// 最近一次同步时间
    var syncedAt: Date

    // MARK: Garmin 专有字段（可选；由 Garmin 同步字段级合并写入，不影响 HealthKit 字段）

    /// 昨晚 HRV 均值（ms，佳明 HRV Status）
    var hrvLastNightAvg: Double?
    /// 近 7 天 HRV 均值（ms）
    var hrvWeeklyAvg: Double?
    /// HRV 平衡基线下限（ms）
    var hrvBaselineLow: Double?
    /// HRV 平衡基线上限（ms）
    var hrvBaselineHigh: Double?
    /// 身体电量当前值（0-100）
    var bodyBatteryCurrent: Int?
    /// 当日压力均值（0-100）
    var stressAvg: Int?
    /// 深睡时长（分钟）
    var deepSleepMin: Double?
    /// REM 睡眠时长（分钟）
    var remSleepMin: Double?
    /// 睡眠分（0-100）
    var sleepScore: Int?
    /// 佳明补充指标 JSON（`GarminExtraMetrics`）；旧数据/无补充字段时为 nil
    var garminExtraJSON: String? = nil

    init(
        id: UUID = UUID(),
        date: Date = .now,
        activeKcal: Double,
        restingKcal: Double = 0,
        sleepMinutes: Double,
        sleepStart: Date? = nil,
        sleepEnd: Date? = nil,
        avgHR: Double,
        hrvMS: Double? = nil,
        hrvSource: String? = nil,
        workoutsJSON: String? = nil,
        garminExtraJSON: String? = nil,
        syncedAt: Date = .now
    ) {
        self.id = id
        self.date = date
        self.activeKcal = activeKcal
        self.restingKcal = restingKcal
        self.sleepMinutes = sleepMinutes
        self.sleepStart = sleepStart
        self.sleepEnd = sleepEnd
        self.avgHR = avgHR
        self.hrvMS = hrvMS
        self.hrvSource = hrvSource
        self.workoutsJSON = workoutsJSON
        self.garminExtraJSON = garminExtraJSON
        self.syncedAt = syncedAt
    }
}

// MARK: - 数据来源判定（R4：区分「无数据」与「真实 0」）

extension DailyHealthSnapshot {
    /// 是否有 HealthKit 口径数据（活动/静息消耗、睡眠、心率、HRV 任一存在）
    var hasHealthKitData: Bool {
        activeKcal != 0 || restingKcal != 0 || sleepMinutes > 0 || avgHR > 0 || hrvMS != nil
    }

    /// 佳明补充指标（解析 `garminExtraJSON`）
    var garminExtra: GarminExtraMetrics? {
        GarminExtraMetrics.decode(garminExtraJSON)
    }

    /// 是否有任一佳明字段（Garmin-only 快照的 HealthKit 字段为 0，不能当真实消耗）
    var hasGarminData: Bool {
        hrvLastNightAvg != nil || hrvWeeklyAvg != nil || hrvBaselineLow != nil
            || hrvBaselineHigh != nil || bodyBatteryCurrent != nil || stressAvg != nil
            || deepSleepMin != nil || remSleepMin != nil || sleepScore != nil
            || garminExtra != nil
    }

    /// 两条来源是否都没有数据（用于空态判定）
    var hasAnyData: Bool { hasHealthKitData || hasGarminData }
}
