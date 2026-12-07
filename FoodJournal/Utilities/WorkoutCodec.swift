import Foundation

/// 运动记录 JSON 编解码（纯 Foundation，不依赖 HealthKit）。
///
/// `DailyHealthSnapshot.workoutsJSON` 与云端 `WorkoutDTO` 都依赖这层编解码；
/// 放在 Utilities 便于云端/协调器测试在无 HealthKit 环境下复用。
enum WorkoutCodec {
    /// 编码为 ISO8601 JSON；空数组返回 nil（库内约定：nil = 无运动）
    static func encode(_ workouts: [WorkoutRecord]) -> String? {
        guard !workouts.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(workouts) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 解码；nil / 空串 / 损坏数据一律返回空数组（读路径不抛错）
    static func decode(_ json: String?) -> [WorkoutRecord] {
        guard let json, !json.isEmpty, let data = json.data(using: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([WorkoutRecord].self, from: data)) ?? []
    }
}
