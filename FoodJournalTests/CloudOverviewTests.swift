import XCTest
@testable import FoodJournal

/// 云端只读概览与连接测试：
/// - `CloudExportData` → 各实体条数的纯函数（空/单条/多条）
/// - `CloudJSONValue` 存在时不崩
/// - `CloudReadOnlyProbe` 的成功与失败（notConfigured / forbidden / 网络）分支
///
/// 这些测试只构造值类型，不接触 SwiftData / ModelContext：概览路径本身就没有写库能力。
final class CloudOverviewTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - 概览统计（纯函数）

    func testOverviewCountsAreZeroForEmptyExport() {
        let overview = CloudOverview(
            me: makeMe(), export: makeEmptyExport(), generatedAt: baseDate
        )

        XCTAssertEqual(overview.counts.meals, 0)
        XCTAssertEqual(overview.counts.weights, 0)
        XCTAssertEqual(overview.counts.journals, 0)
        XCTAssertEqual(overview.counts.advices, 0)
        XCTAssertEqual(overview.counts.healthSnapshots, 0)
        XCTAssertEqual(overview.counts.workouts, 0)
        XCTAssertEqual(overview.counts.total, 0)
        XCTAssertTrue(overview.counts.isEmpty, "空数据要显示「云端暂无数据」，不是加载失败")
    }

    func testOverviewCountsSingleEntryPerEntity() {
        let export = CloudExportData(
            meals: [makeMeal(id: "m-1")],
            weights: [makeWeight(id: "w-1")],
            journals: [makeJournal(id: "j-1")],
            advices: [makeAdvice(id: "a-1")],
            healthSnapshots: [makeSnapshot(id: "s-1")],
            workouts: [makeWorkout(id: "k-1")]
        )
        let overview = CloudOverview(me: makeMe(), export: export, generatedAt: baseDate)

        XCTAssertEqual(overview.counts.meals, 1)
        XCTAssertEqual(overview.counts.weights, 1)
        XCTAssertEqual(overview.counts.journals, 1)
        XCTAssertEqual(overview.counts.advices, 1)
        XCTAssertEqual(overview.counts.healthSnapshots, 1)
        XCTAssertEqual(overview.counts.workouts, 1)
        XCTAssertEqual(overview.counts.total, 6)
        XCTAssertFalse(overview.counts.isEmpty)
    }

    func testOverviewCountsMultipleEntries() {
        let export = CloudExportData(
            meals: (1...3).map { makeMeal(id: "m-\($0)") },
            weights: (1...2).map { makeWeight(id: "w-\($0)") },
            journals: [makeJournal(id: "j-1")],
            advices: (1...4).map { makeAdvice(id: "a-\($0)") },
            healthSnapshots: (1...2).map { makeSnapshot(id: "s-\($0)") },
            workouts: (1...5).map { makeWorkout(id: "k-\($0)") }
        )
        let overview = CloudOverview(me: makeMe(), export: export, generatedAt: baseDate)

        XCTAssertEqual(overview.counts.meals, 3)
        XCTAssertEqual(overview.counts.weights, 2)
        XCTAssertEqual(overview.counts.journals, 1)
        XCTAssertEqual(overview.counts.advices, 4)
        XCTAssertEqual(overview.counts.healthSnapshots, 2)
        XCTAssertEqual(overview.counts.workouts, 5)
        XCTAssertEqual(overview.counts.total, 17)
    }

    /// 服务端 `healthKit` / `garmin` 是任意 JSON：概览只计数，不解析、不崩。
    func testOverviewToleratesArbitraryHealthJSONValues() {
        let snapshot = makeSnapshot(
            id: "s-json",
            healthKit: .object([
                "activeKcal": .number(620),
                "hrvSource": .string("apple-sdnn"),
                "nested": .array([.number(1), .bool(true), .null]),
            ]),
            garmin: .object(["hrvMetric": .string("RMSSD")])
        )
        let export = CloudExportData(
            meals: [], weights: [], journals: [], advices: [],
            healthSnapshots: [snapshot], workouts: []
        )

        let overview = CloudOverview(me: makeMe(), export: export, generatedAt: baseDate)

        XCTAssertEqual(overview.counts.healthSnapshots, 1)
        XCTAssertEqual(snapshot.healthKit?["activeKcal"], .number(620))
        XCTAssertEqual(snapshot.healthKit?["nested"], .array([.number(1), .bool(true), .null]))
        XCTAssertEqual(snapshot.garmin?["hrvMetric"], .string("RMSSD"))
    }

    func testOverviewMapsAccountScopesAndGeneratedAt() {
        let overview = CloudOverview(
            me: makeMe(type: "anonymous", scopes: ["read:self", "write:self"]),
            export: makeEmptyExport(),
            generatedAt: baseDate
        )
        XCTAssertEqual(overview.accountTypeText, "匿名设备")
        XCTAssertEqual(overview.keyPrefix, "fjdev_ab12…")
        XCTAssertEqual(overview.scopesText, "read:self、write:self")
        XCTAssertEqual(overview.generatedAt, baseDate)

        let emptyScopes = CloudOverview(
            me: makeMe(type: "user", scopes: []), export: makeEmptyExport(), generatedAt: baseDate
        )
        XCTAssertEqual(emptyScopes.accountTypeText, "用户")
        XCTAssertEqual(emptyScopes.scopesText, "无")
    }

    // MARK: - 连接测试（health）

    func testHealthProbeSuccessExposesStatusVersionAndServerTime() async {
        let serverTime = Date(timeIntervalSince1970: 1_800_000_123)
        let client = MockCloudAPIClient()
        client.setHealth(
            CloudHealth(status: "ok", schemaVersion: 2, serverTime: serverTime, minAppVersion: "1.2")
        )

        let outcome = await CloudReadOnlyProbe.checkHealth(using: client)

        guard case .success(let report) = outcome else {
            return XCTFail("健康检查应当成功：\(outcome)")
        }
        XCTAssertEqual(report.status, "ok")
        XCTAssertEqual(report.schemaVersion, 2)
        XCTAssertEqual(report.serverTime, serverTime)
        XCTAssertEqual(report.minAppVersion, "1.2")
        XCTAssertEqual(report.minAppVersionText, "1.2")
        XCTAssertEqual(client.healthCalls, 1)
    }

    func testHealthProbeShowsFallbackWhenMinAppVersionMissing() async {
        let client = MockCloudAPIClient()
        client.setHealth(CloudHealth(status: "ok", schemaVersion: 1, serverTime: baseDate))

        let outcome = await CloudReadOnlyProbe.checkHealth(using: client)
        guard case .success(let report) = outcome else {
            return XCTFail("健康检查应当成功：\(outcome)")
        }
        XCTAssertEqual(report.minAppVersionText, "未提供")
    }

    func testHealthProbeFailureDistinguishesNotConfiguredForbiddenAndNetwork() async {
        let cases: [(Error, String, String)] = [
            (
                CloudAPIError(code: .notConfigured, message: "尚未注册设备"),
                "云同步未配置", "尚未注册设备"
            ),
            (
                CloudAPIError(code: .forbidden, message: "缺少 read 权限", statusCode: 403),
                "无权限（HTTP 403）", "缺少 read 权限"
            ),
            (URLError(.notConnectedToInternet), "网络不可用", "网络不可用"),
        ]

        for (error, expectedPrefix, expectedDetail) in cases {
            let client = MockCloudAPIClient()
            client.setError(error)

            let outcome = await CloudReadOnlyProbe.checkHealth(using: client)
            guard case .failure(let message) = outcome else {
                return XCTFail("应当失败：\(error)")
            }
            XCTAssertTrue(
                message.contains(expectedPrefix),
                "错误文案应区分错误类别，实际：\(message)"
            )
            XCTAssertTrue(message.contains(expectedDetail), "实际：\(message)")
            XCTAssertFalse(message.contains("Bearer"), "错误文案不得泄漏凭据")
            XCTAssertFalse(message.contains("fjdev_"), "错误文案不得泄漏凭据")
        }
    }

    // MARK: - 云端概览（只读调用链）

    func testOverviewProbeCallsMeAndExportWithReadOnlyFlags() async {
        let client = MockCloudAPIClient()
        client.setMe(makeMe())
        let export = CloudExportData(
            meals: [makeMeal(id: "m-1")],
            weights: [makeWeight(id: "w-1")],
            journals: [], advices: [],
            healthSnapshots: [makeSnapshot(id: "s-1")],
            workouts: [makeWorkout(id: "k-1")]
        )
        client.setExport(CloudEnvelope(data: export, generatedAt: baseDate))

        let outcome = await CloudReadOnlyProbe.loadOverview(using: client)

        guard case .success(let overview) = outcome else {
            return XCTFail("概览应当成功：\(outcome)")
        }
        XCTAssertEqual(overview.counts.meals, 1)
        XCTAssertEqual(overview.counts.weights, 1)
        XCTAssertEqual(overview.counts.healthSnapshots, 1)
        XCTAssertEqual(overview.counts.workouts, 1)
        XCTAssertEqual(overview.generatedAt, baseDate)
        XCTAssertEqual(client.meCalls, 1)
        XCTAssertEqual(client.exportCalls, 1)
        XCTAssertEqual(
            client.exportArguments,
            [MockCloudAPIClient.ExportArguments(includeDeleted: false, includePhotos: false)],
            "概览必须只读：不包含墓碑、不含照片二进制"
        )
    }

    func testOverviewProbeFailureIsReadableAndDoesNotFetchExportAfterMeFails() async {
        let client = MockCloudAPIClient()
        client.setReadError(CloudAPIError(code: .forbidden, message: "缺少 read 权限", statusCode: 403))

        let outcome = await CloudReadOnlyProbe.loadOverview(using: client)

        guard case .failure(let message) = outcome else {
            return XCTFail("概览应当失败")
        }
        XCTAssertTrue(message.contains("无权限（HTTP 403）"), "实际：\(message)")
        XCTAssertEqual(client.meCalls, 1)
        XCTAssertEqual(client.exportCalls, 0, "fetchMe 失败后不再请求导出")
    }

    func testOverviewProbeNotConfiguredWhenNoDeviceKey() async {
        let client = MockCloudAPIClient()
        client.setReadError(
            CloudAPIError(code: .notConfigured, message: "尚未注册设备，无法读取云端数据")
        )

        let outcome = await CloudReadOnlyProbe.loadOverview(using: client)
        guard case .failure(let message) = outcome else {
            return XCTFail("未配置设备 key 时概览应当失败")
        }
        XCTAssertTrue(message.contains("云同步未配置"), "实际：\(message)")
        XCTAssertTrue(message.contains("尚未注册设备"), "实际：\(message)")
    }

    // MARK: - 夹具

    private func makeMe(type: String = "anonymous", scopes: [String] = ["read:self"]) -> CloudMe {
        CloudMe(
            account: CloudMe.Account(id: "acct-1", type: type, createdAt: baseDate),
            principal: CloudMe.Principal(
                type: "device",
                id: "dev-1",
                keyPrefix: "fjdev_ab12…",
                name: "iPhone",
                platform: "ios",
                appVersion: "1.2",
                createdAt: baseDate,
                lastSeenAt: nil,
                lastUsedAt: nil
            ),
            scopes: scopes
        )
    }

    private func makeEmptyExport() -> CloudExportData {
        CloudExportData(
            meals: [], weights: [], journals: [], advices: [],
            healthSnapshots: [], workouts: []
        )
    }

    private func makeMeal(id: String) -> CloudMeal {
        CloudMeal(
            id: id,
            occurredAt: baseDate,
            businessDay: "2026-10-27",
            mealType: "lunch",
            name: "午饭",
            items: [],
            photos: [],
            clientUpdatedAt: baseDate,
            serverUpdatedAt: baseDate,
            deletedAt: nil
        )
    }

    private func makeWeight(id: String) -> CloudWeight {
        CloudWeight(
            id: id,
            occurredAt: baseDate,
            weightKg: 70.2,
            clientUpdatedAt: baseDate,
            serverUpdatedAt: baseDate,
            deletedAt: nil
        )
    }

    private func makeJournal(id: String) -> CloudJournal {
        CloudJournal(
            id: id,
            businessDay: "2026-10-27",
            date: baseDate,
            text: "小记",
            clientUpdatedAt: baseDate,
            serverUpdatedAt: baseDate,
            deletedAt: nil
        )
    }

    private func makeAdvice(id: String) -> CloudAdvice {
        CloudAdvice(
            id: id,
            businessDay: "2026-10-27",
            date: baseDate,
            content: "多走路",
            generatedAt: baseDate,
            modelTag: "glm-4.7",
            channel: "journal",
            clientUpdatedAt: baseDate,
            serverUpdatedAt: baseDate,
            deletedAt: nil
        )
    }

    private func makeSnapshot(
        id: String,
        healthKit: CloudJSONValue? = nil,
        garmin: CloudJSONValue? = nil
    ) -> CloudHealthSnapshot {
        CloudHealthSnapshot(
            id: id,
            date: baseDate,
            healthKit: healthKit,
            garmin: garmin,
            workouts: [],
            syncedAt: baseDate,
            clientUpdatedAt: baseDate,
            serverUpdatedAt: baseDate,
            deletedAt: nil
        )
    }

    private func makeWorkout(id: String) -> CloudWorkout {
        CloudWorkout(
            id: id,
            uuid: id,
            activityType: "running",
            durationMinutes: 30,
            energyKcal: 260,
            startAt: baseDate,
            clientUpdatedAt: baseDate,
            serverUpdatedAt: baseDate,
            deletedAt: nil
        )
    }
}