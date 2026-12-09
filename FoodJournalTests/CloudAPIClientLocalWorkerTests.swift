import XCTest
@testable import FoodJournal

/// **由环境变量开关**的本地 Worker 端到端集成测试（不连真实 Cloudflare）。
///
/// 需要两个变量（缺一即 `XCTSkip`，常规 `xcodebuild test` 不受影响）：
/// - `CLOUD_IT_BASE_URL`：如 `http://127.0.0.1:8787`
/// - `CLOUD_IT_REGISTRATION_TOKEN`：本地 `.dev.vars` 的 `REGISTRATION_TOKEN` 占位值
///
/// 运行示例（仓库根目录，本地 `server` 已 `npm run dev`）：
/// ```
/// TEST_RUNNER_CLOUD_IT_BASE_URL=http://127.0.0.1:8787 \
/// TEST_RUNNER_CLOUD_IT_REGISTRATION_TOKEN=<local-token> \
/// xcodebuild -project FoodJournal.xcodeproj -scheme FoodJournal \
///   -destination 'platform=iOS Simulator,name=iPhone 17' \
///   -derivedDataPath .build/DerivedData \
///   OTHER_SWIFT_FLAGS='-Xfrontend -disable-sandbox' test \
///   -only-testing:FoodJournalTests/CloudAPIClientLocalWorkerTests
/// ```
///
/// 走真实 `CloudAPIClient`（不是 stub）：register → health → me → push → 幂等重放
/// → uploadPhoto → fetchMeals → fetchMeal → fetchExport。
final class CloudAPIClientLocalWorkerTests: XCTestCase {
    /// xcodebuild 的 `TEST_RUNNER_` 前缀会被剥掉后注入测试进程；两种写法都接受。
    private static func env(_ name: String) -> String? {
        let environment = ProcessInfo.processInfo.environment
        let direct = environment[name].flatMap { $0.isEmpty ? nil : $0 }
        return direct ?? environment["TEST_RUNNER_\(name)"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 332 字节 1×1 JPEG（与本地联调用的固件相同）
    private static let onePixelJPEGBase64 =
        "/9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/9oACAEBAAA/AKpJ/9k="

    func testRoundTripAgainstLocalWorker() async throws {
        guard let base = Self.env("CLOUD_IT_BASE_URL"),
              let baseURL = URL(string: base)
        else {
            throw XCTSkip("未设置 CLOUD_IT_BASE_URL，跳过本地 Worker 集成测试")
        }
        guard let registrationToken = Self.env("CLOUD_IT_REGISTRATION_TOKEN") else {
            throw XCTSkip("未设置 CLOUD_IT_REGISTRATION_TOKEN，跳过本地 Worker 集成测试")
        }

        // 1. 注册（只带注册令牌，不附带设备 key）
        let bootstrap = CloudAPIConfig(
            baseURL: baseURL, deviceKey: nil, registrationToken: registrationToken, enabled: true
        )
        let anonymousClient = CloudAPIClient(config: bootstrap)
        let registration = try await anonymousClient.registerDevice(
            name: "ios-it-\(UUID().uuidString.prefix(8))",
            platform: "ios",
            appVersion: "1.2",
            registrationToken: registrationToken
        )
        XCTAssertFalse(registration.apiKey.isEmpty)
        XCTAssertEqual(registration.apiKeyPrefix, String(registration.apiKey.prefix(10)))

        let config = CloudAPIConfig(
            baseURL: baseURL,
            deviceKey: registration.apiKey,
            registrationToken: nil,
            enabled: true,
            photoUploadEnabled: true
        )
        let client = CloudAPIClient(config: config)

        // 2. health（真实响应带毫秒 serverTime）
        let health = try await client.health()
        XCTAssertEqual(health.status, "ok")
        XCTAssertEqual(health.schemaVersion, CloudSchema.version)
        XCTAssertEqual(health.minAppVersion, "1.2")

        // 3. me
        let me = try await client.fetchMe()
        XCTAssertEqual(me.account.type, "anonymous")
        XCTAssertEqual(me.principal.type, "device")
        XCTAssertTrue(me.scopes.contains("sync:write"))
        XCTAssertTrue(me.scopes.contains("read:self"))

        // 4. push 一批（meal + 1 foodItem + weight + journal）
        let now = Date()
        let businessDay = CloudDateFormat.businessDayString(now)
        let mealID = UUID()
        let weightID = UUID()
        let journalID = UUID()
        let meal = MealDTO(
            id: mealID,
            occurredAt: now.addingTimeInterval(-3_600),
            businessDay: businessDay,
            mealType: "lunch",
            name: "G3 集成测试午餐",
            items: [
                FoodItemDTO(
                    id: UUID(), name: "米饭", calories: 200,
                    protein: 4, carbs: 44, fat: 1, source: "estimate"
                )
            ],
            photos: [],
            clientUpdatedAt: now
        )
        let weight = WeightDTO(
            id: weightID, occurredAt: now.addingTimeInterval(-7_200),
            weightKg: 70.1, clientUpdatedAt: now
        )
        let journal = JournalDTO(
            id: journalID, businessDay: businessDay, date: now,
            text: "G3 集成测试小记", clientUpdatedAt: now
        )
        let request = SyncPushRequest(
            batchId: UUID(),
            sentAt: now,
            changes: SyncChanges(meals: [meal], weights: [weight], journals: [journal])
        )
        let pushed = try await client.push(request)
        XCTAssertEqual(pushed.batchId, request.batchId)
        XCTAssertEqual(pushed.accepted.meals, 1)
        XCTAssertEqual(pushed.accepted.weights, 1)
        XCTAssertEqual(pushed.accepted.journals, 1)

        // 5. 幂等重放：同 batchId 应返回完全相同的响应
        let replay = try await client.push(request)
        XCTAssertEqual(replay, pushed, "同一 batchId 重放应返回同一响应")

        // 6. 照片：上传 1×1 JPEG（客户端不消费响应体，只校验 HTTP 2xx）
        let jpeg = try XCTUnwrap(Data(base64Encoded: Self.onePixelJPEGBase64))
        try await client.uploadPhoto(mealID: mealID, index: 0, data: jpeg)

        // 7. 读取列表：拿到 serverUpdatedAt、照片相对 URL
        let meals = try await client.fetchMeals(CloudListQuery(limit: 10))
        let remoteMeal = try XCTUnwrap(
            meals.data.first {
                $0.id.caseInsensitiveCompare(mealID.uuidString) == .orderedSame
            }
        )
        XCTAssertEqual(remoteMeal.items.count, 1)
        XCTAssertEqual(remoteMeal.photos.count, 1)
        XCTAssertEqual(
            remoteMeal.photos.first?.url,
            "/v1/meals/\(mealID.uuidString)/photos/0"
        )
        XCTAssertGreaterThan(remoteMeal.serverUpdatedAt, .distantPast)

        // 8. 单条详情（item envelope，无 page）
        let detail = try await client.fetchMeal(id: mealID.uuidString)
        XCTAssertEqual(detail.data.id.uppercased(), mealID.uuidString)

        // 9. 全量导出：六类实体都在，且包含刚推的三条
        let export = try await client.fetchExport(includeDeleted: false, includePhotos: false)
        XCTAssertTrue(export.data.meals.contains {
            $0.id.caseInsensitiveCompare(mealID.uuidString) == .orderedSame
        })
        XCTAssertTrue(export.data.weights.contains {
            $0.id.caseInsensitiveCompare(weightID.uuidString) == .orderedSame
        })
        XCTAssertTrue(export.data.journals.contains {
            $0.id.caseInsensitiveCompare(journalID.uuidString) == .orderedSame
        })
    }
}