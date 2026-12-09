import XCTest
@testable import FoodJournal

/// 用**本地真实 Worker 响应**锁定云端契约与时间戳格式。
///
/// 固件采集环境（2026-12-09）：
/// - `server/` 目录 `npm run dev` → `wrangler dev --local --ip 127.0.0.1 --port 8787`
/// - 本地 D1 已执行 `0001_init.sql`；注册用 `.dev.vars` 的本地占位令牌
/// - 以下 JSON 为 curl 原样响应（只做了单行压缩，字段与字符未改动）
///
/// 目的不是复刻服务端实现，而是让「客户端 DTO 能否解真实响应」与
/// 「真实时间戳到底长什么样」变成可回归的断言，而不是口头假设。
final class CloudLocalWorkerContractTests: XCTestCase {
    // MARK: - 真实固件

    private enum Fixture {
        /// `GET /v1/health` → `serverTime` 带 3 位毫秒
        static let healthBody = """
        {"status":"ok","schemaVersion":1,"serverTime":"2026-12-09T08:34:18.249Z","minAppVersion":"1.2"}
        """

        /// `POST /v1/sync/push` → `serverTime` 秒级（服务端 `toIsoSeconds`）
        static let pushBody = """
        {"batchId":"17cd7344-1521-4cef-81dc-5688289ebfa6","accepted":{"meals":1,"weights":1,"journals":1,"advices":0,"healthSnapshots":0,"workouts":0,"deletions":0},"skipped":0,"conflicts":0,"serverTime":"2026-12-09T08:35:03Z"}
        """

        /// `GET /v1/me`
        static let meBody = """
        {"account":{"id":"ade5e747-51d8-4c43-8e7f-a9f6d655d58e","type":"anonymous","createdAt":"2026-12-09T08:35:03.260Z"},"principal":{"type":"device","id":"33c4a089-490a-4911-9185-052596ccab9b","keyPrefix":"fjdev_daAY","name":"wave-g3","platform":"ios","appVersion":"1.2","createdAt":"2026-12-09T08:35:03.260Z","lastSeenAt":"2026-12-09T08:35:03.307Z"},"scopes":["sync:write","read:self","clients:manage","account:delete"]}
        """

        /// `GET /v1/meals?limit=10`
        static let mealsListBody = """
        {"schemaVersion":1,"generatedAt":"2026-12-09T08:35:03.584Z","timeZone":"UTC","businessDayBoundaryHour":4,"data":[{"id":"a42f353d-6000-42a8-ba04-1a653aae9682","occurredAt":"2026-12-09T07:30:00.000Z","businessDay":"2026-12-09","mealType":"breakfast","name":"G3 联调早餐","items":[{"id":"feb54bda-0c2c-4fc2-b576-7fe1d1801f07","name":"水煮蛋","calories":78,"protein":6.3,"carbs":0.6,"fat":5.3,"source":"estimate"}],"photos":[{"index":0,"contentType":"image/jpeg","sizeBytes":332,"sha256":"83f0726f3a7132ea5bd7e2ae3793270cecf5bbba6dbfdddc0f6f96f8a62b47f9","url":"/v1/meals/a42f353d-6000-42a8-ba04-1a653aae9682/photos/0"}],"clientUpdatedAt":"2026-12-09T08:00:00.000Z","serverUpdatedAt":"2026-12-09T08:35:03.355Z"}],"page":{"limit":10,"nextCursor":null}}
        """

        /// `GET /v1/meals/{id}`（item envelope，无 `page`）
        static let mealDetailBody = """
        {"schemaVersion":1,"generatedAt":"2026-12-09T08:35:03.673Z","timeZone":"UTC","businessDayBoundaryHour":4,"data":{"id":"a42f353d-6000-42a8-ba04-1a653aae9682","occurredAt":"2026-12-09T07:30:00.000Z","businessDay":"2026-12-09","mealType":"breakfast","name":"G3 联调早餐","items":[{"id":"feb54bda-0c2c-4fc2-b576-7fe1d1801f07","name":"水煮蛋","calories":78,"protein":6.3,"carbs":0.6,"fat":5.3,"source":"estimate"}],"photos":[{"index":0,"contentType":"image/jpeg","sizeBytes":332,"sha256":"83f0726f3a7132ea5bd7e2ae3793270cecf5bbba6dbfdddc0f6f96f8a62b47f9","url":"/v1/meals/a42f353d-6000-42a8-ba04-1a653aae9682/photos/0"}],"clientUpdatedAt":"2026-12-09T08:00:00.000Z","serverUpdatedAt":"2026-12-09T08:35:03.355Z"}}
        """

        /// `GET /v1/export?includeDeleted=false&includePhotos=false`
        /// 六类实体各 1 条（快照内嵌同一条 workout）
        static let exportBody = """
        {"schemaVersion":1,"generatedAt":"2026-12-09T08:36:38.183Z","timeZone":"UTC","businessDayBoundaryHour":4,"data":{"meals":[{"id":"a42f353d-6000-42a8-ba04-1a653aae9682","occurredAt":"2026-12-09T07:30:00.000Z","businessDay":"2026-12-09","mealType":"breakfast","name":"G3 联调早餐","items":[{"id":"feb54bda-0c2c-4fc2-b576-7fe1d1801f07","name":"水煮蛋","calories":78,"protein":6.3,"carbs":0.6,"fat":5.3,"source":"estimate"}],"photos":[{"index":0,"contentType":"image/jpeg","sizeBytes":332,"sha256":"83f0726f3a7132ea5bd7e2ae3793270cecf5bbba6dbfdddc0f6f96f8a62b47f9","url":"/v1/meals/a42f353d-6000-42a8-ba04-1a653aae9682/photos/0"}],"clientUpdatedAt":"2026-12-09T08:00:00.000Z","serverUpdatedAt":"2026-12-09T08:35:03.355Z"}],"weights":[{"id":"c4159292-2576-4ba2-9c0b-4e49c60a43e8","occurredAt":"2026-12-09T07:00:00.000Z","weightKg":71.2,"clientUpdatedAt":"2026-12-09T08:00:00.000Z","serverUpdatedAt":"2026-12-09T08:35:03.355Z"}],"journals":[{"id":"bfb4a791-3104-4123-876c-fa418e326306","businessDay":"2026-12-09","date":"2026-12-09T07:45:00.000Z","text":"G3 联调小记","clientUpdatedAt":"2026-12-09T08:00:00.000Z","serverUpdatedAt":"2026-12-09T08:35:03.355Z"}],"advices":[{"id":"a9821135-0dba-4b5d-82ab-117e4037497d","businessDay":"2026-12-09","date":"2026-12-09T08:39:00.000Z","content":"G3 联调建议正文","generatedAt":"2026-12-09T08:38:00.000Z","modelTag":"g3-local","channel":"journal","clientUpdatedAt":"2026-12-09T08:39:30.000Z","serverUpdatedAt":"2026-12-09T08:36:38.098Z"}],"healthSnapshots":[{"id":"b16d6791-909d-43a5-8ec9-8511ca698097","date":"2026-12-09T00:00:00.000Z","healthKit":{"activeKcal":320.5,"restingKcal":1500,"sleepMinutes":420},"garmin":{"hrvLastNightAvg":48,"hrvMetric":"RMSSD","bodyBatteryCurrent":72},"workouts":[{"id":"bb76143a-29e2-4901-96f8-2b61fc84d82e","uuid":"117583e0-56af-48af-b437-856919c8afa2","activityType":"running","durationMinutes":31.5,"energyKcal":280,"startAt":"2026-12-09T06:10:00.000Z","clientUpdatedAt":"2026-12-09T08:40:00.000Z","serverUpdatedAt":"2026-12-09T08:36:38.098Z"}],"syncedAt":"2026-12-09T08:39:00.000Z","clientUpdatedAt":"2026-12-09T08:39:30.000Z","serverUpdatedAt":"2026-12-09T08:36:38.098Z"}],"workouts":[{"id":"bb76143a-29e2-4901-96f8-2b61fc84d82e","uuid":"117583e0-56af-48af-b437-856919c8afa2","activityType":"running","durationMinutes":31.5,"energyKcal":280,"startAt":"2026-12-09T06:10:00.000Z","clientUpdatedAt":"2026-12-09T08:40:00.000Z","serverUpdatedAt":"2026-12-09T08:36:38.098Z"}]}}
        """

        /// `PUT /v1/meals/{id}/photos/0`（332 字节 1×1 JPEG）
        static let photoPutBody = """
        {"mealId":"a42f353d-6000-42a8-ba04-1a653aae9682","index":0,"contentType":"image/jpeg","sizeBytes":332,"sha256":"83f0726f3a7132ea5bd7e2ae3793270cecf5bbba6dbfdddc0f6f96f8a62b47f9"}
        """

        /// 三个端点各取一条，逐字符保留
        static let healthServerTime = "2026-12-09T08:34:18.249Z"
        static let pushServerTime = "2026-12-09T08:35:03Z"
        static let mealsGeneratedAt = "2026-12-09T08:35:03.584Z"
        static let mealsServerUpdatedAt = "2026-12-09T08:35:03.355Z"
        static let mealsOccurredAt = "2026-12-09T07:30:00.000Z"
        static let meCreatedAt = "2026-12-09T08:35:03.260Z"
        static let exportGeneratedAt = "2026-12-09T08:36:38.183Z"
        static let weightServerUpdatedAt = "2026-12-09T08:35:03.355Z"
        static let journalDate = "2026-12-09T07:45:00.000Z"
        static let adviceGeneratedAt = "2026-12-09T08:38:00.000Z"
        static let snapshotDate = "2026-12-09T00:00:00.000Z"
        static let workoutStartAt = "2026-12-09T06:10:00.000Z"
    }

    private struct DateBox: Decodable, Equatable {
        var v: Date
    }

    private func boxJSON(_ raw: String) -> Data {
        Data("{\"v\":\"\(raw)\"}".utf8)
    }

    private func decode(_ json: String) -> Data { Data(json.utf8) }

    /// `2026-12-09T08:34:18.249Z` 的 epoch；用常量断言，避免「用同一解析器验证同一解析器」
    private enum Epoch {
        static let health = 1_796_805_258.249
        static let meCreatedAt = 1_796_805_303.260
        static let mealsGeneratedAt = 1_796_805_303.584
        static let mealsServerUpdatedAt = 1_796_805_303.355
        static let occurredAt = 1_796_801_400.0
        static let pushServerTime = 1_796_805_303.0
        static let exportGeneratedAt = 1_796_805_398.183
        static let journalDate = 1_796_802_300.0
        static let occurredWeightAt = 1_796_799_600.0 // 07:00:00
        static let adviceGeneratedAt = 1_796_805_480.0 // 08:38:00
        static let workoutStartAt = 1_796_796_600.0 // 06:10:00
        static let weightServerUpdatedAt = 1_796_805_303.355
        static let snapshotDate = 1_796_774_400.0 // 00:00:00Z
    }

    // MARK: - 1. health：毫秒时间戳

    func testRealHealthResponseDecodesAndServerTimeCarriesMilliseconds() throws {
        XCTAssertTrue(
            Fixture.healthServerTime.hasSuffix(".249Z"),
            "health serverTime 应带 3 位毫秒，实际：\(Fixture.healthServerTime)"
        )
        XCTAssertNotNil(
            Fixture.healthServerTime.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$"#, options: .regularExpression)
        )

        let health = try CloudJSON.decode(CloudHealth.self, from: decode(Fixture.healthBody))
        XCTAssertEqual(health.status, "ok")
        XCTAssertEqual(health.schemaVersion, 1)
        XCTAssertEqual(health.minAppVersion, "1.2")
        XCTAssertEqual(health.serverTime.timeIntervalSince1970, Epoch.health, accuracy: 0.0005)
    }

    // MARK: - 2. push：秒级时间戳

    func testRealPushResponseDecodesAndServerTimeIsSecondPrecision() throws {
        XCTAssertFalse(
            Fixture.pushServerTime.contains("."),
            "push serverTime 不应带小数秒，实际：\(Fixture.pushServerTime)"
        )

        let response = try CloudJSON.decode(SyncPushResponse.self, from: decode(Fixture.pushBody))
        XCTAssertEqual(response.batchId, UUID(uuidString: "17CD7344-1521-4CEF-81DC-5688289EBFA6"))
        XCTAssertEqual(response.accepted.meals, 1)
        XCTAssertEqual(response.accepted.weights, 1)
        XCTAssertEqual(response.accepted.journals, 1)
        XCTAssertEqual(response.skipped, 0)
        XCTAssertEqual(response.conflicts, 0)
        XCTAssertEqual(response.serverTime.timeIntervalSince1970, Epoch.pushServerTime, accuracy: 0.0005)
    }

    // MARK: - 3. /v1/me

    func testRealMeResponseDecodes() throws {
        let me = try CloudJSON.decode(CloudMe.self, from: decode(Fixture.meBody))
        XCTAssertEqual(me.account.type, "anonymous")
        XCTAssertEqual(me.principal.type, "device")
        XCTAssertEqual(me.principal.platform, "ios")
        XCTAssertEqual(me.principal.appVersion, "1.2")
        XCTAssertEqual(me.scopes, ["sync:write", "read:self", "clients:manage", "account:delete"])
        XCTAssertEqual(me.account.createdAt.timeIntervalSince1970, Epoch.meCreatedAt, accuracy: 0.0005)
    }

    // MARK: - 4. 读取 envelope：毫秒 generatedAt / serverUpdatedAt

    func testRealMealsListEnvelopeDecodesWithMillisecondTimestamps() throws {
        let envelope = try CloudJSON.decode(
            CloudListEnvelope<CloudMeal>.self, from: decode(Fixture.mealsListBody)
        )
        XCTAssertEqual(envelope.schemaVersion, 1)
        XCTAssertEqual(envelope.timeZone, "UTC")
        XCTAssertEqual(envelope.businessDayBoundaryHour, 4)
        XCTAssertEqual(envelope.page.limit, 10)
        XCTAssertNil(envelope.page.nextCursor)
        XCTAssertEqual(envelope.generatedAt.timeIntervalSince1970, Epoch.mealsGeneratedAt, accuracy: 0.0005)

        let meal = try XCTUnwrap(envelope.data.first)
        XCTAssertEqual(meal.id, "a42f353d-6000-42a8-ba04-1a653aae9682")
        XCTAssertEqual(meal.items.count, 1)
        XCTAssertEqual(meal.items.first?.source, "estimate")
        XCTAssertEqual(meal.photos.count, 1)
        XCTAssertEqual(meal.photos.first?.url, "/v1/meals/a42f353d-6000-42a8-ba04-1a653aae9682/photos/0")
        XCTAssertEqual(meal.photos.first?.sizeBytes, 332)
        XCTAssertEqual(meal.serverUpdatedAt.timeIntervalSince1970, Epoch.mealsServerUpdatedAt, accuracy: 0.0005)
        XCTAssertEqual(meal.occurredAt.timeIntervalSince1970, Epoch.occurredAt, accuracy: 0.0005)
        XCTAssertNil(meal.deletedAt)
    }

    func testRealMealDetailEnvelopeDecodesWithoutPage() throws {
        let envelope = try CloudJSON.decode(
            CloudEnvelope<CloudMeal>.self, from: decode(Fixture.mealDetailBody)
        )
        XCTAssertEqual(envelope.data.id, "a42f353d-6000-42a8-ba04-1a653aae9682")
        XCTAssertEqual(envelope.businessDayBoundaryHour, 4)
        XCTAssertEqual(envelope.data.photos.first?.index, 0)
        XCTAssertEqual(envelope.data.photos.first?.contentType, "image/jpeg")
    }

    // MARK: - 5. export：六类实体 + 毫秒时间戳

    func testRealExportEnvelopeDecodesAllSixEntityTypes() throws {
        let envelope = try CloudJSON.decode(
            CloudEnvelope<CloudExportData>.self, from: decode(Fixture.exportBody)
        )
        XCTAssertEqual(envelope.schemaVersion, 1)
        XCTAssertEqual(envelope.generatedAt.timeIntervalSince1970, Epoch.exportGeneratedAt, accuracy: 0.0005)

        let data = envelope.data
        XCTAssertEqual(data.meals.count, 1)
        XCTAssertEqual(data.weights.count, 1)
        XCTAssertEqual(data.journals.count, 1)
        XCTAssertEqual(data.advices.count, 1)
        XCTAssertEqual(data.healthSnapshots.count, 1)
        XCTAssertEqual(data.workouts.count, 1)

        let weight = try XCTUnwrap(data.weights.first)
        XCTAssertEqual(weight.weightKg, 71.2)
        XCTAssertEqual(weight.occurredAt.timeIntervalSince1970, Epoch.occurredWeightAt, accuracy: 0.0005)
        XCTAssertEqual(weight.serverUpdatedAt.timeIntervalSince1970, Epoch.weightServerUpdatedAt, accuracy: 0.0005)

        let journal = try XCTUnwrap(data.journals.first)
        XCTAssertEqual(journal.businessDay, "2026-12-09")
        XCTAssertEqual(journal.date.timeIntervalSince1970, Epoch.journalDate, accuracy: 0.0005)

        let advice = try XCTUnwrap(data.advices.first)
        XCTAssertEqual(advice.channel, "journal")
        XCTAssertEqual(advice.generatedAt.timeIntervalSince1970, Epoch.adviceGeneratedAt, accuracy: 0.0005)

        let snapshot = try XCTUnwrap(data.healthSnapshots.first)
        XCTAssertEqual(snapshot.date.timeIntervalSince1970, Epoch.snapshotDate, accuracy: 0.0005)
        XCTAssertEqual(snapshot.healthKit?["activeKcal"], .number(320.5))
        XCTAssertEqual(snapshot.garmin?["hrvMetric"], .string("RMSSD"))
        XCTAssertEqual(snapshot.workouts.count, 1)

        let workout = try XCTUnwrap(data.workouts.first)
        XCTAssertEqual(workout.id, try XCTUnwrap(snapshot.workouts.first).id)
        XCTAssertEqual(workout.startAt.timeIntervalSince1970, Epoch.workoutStartAt, accuracy: 0.0005)
        XCTAssertEqual(workout.energyKcal, 280)
    }

    // MARK: - 6. 照片上传响应（客户端当前并未消费，固件先锁形状）

    func testRealPhotoUploadResponseShape() throws {
        struct PhotoUploadResponse: Decodable, Equatable {
            var mealId: String
            var index: Int
            var contentType: String
            var sizeBytes: Int
            var sha256: String
        }

        let response = try CloudJSON.decode(
            PhotoUploadResponse.self, from: decode(Fixture.photoPutBody)
        )
        XCTAssertEqual(response.index, 0)
        XCTAssertEqual(response.contentType, CloudPhotoPolicy.contentType)
        XCTAssertEqual(response.sizeBytes, 332)
        XCTAssertEqual(
            response.sha256,
            "83f0726f3a7132ea5bd7e2ae3793270cecf5bbba6dbfdddc0f6f96f8a62b47f9"
        )
    }

    // MARK: - 7. 毫秒解码悬案：真实字符串 × 新旧策略

    /// 真实响应的三个时间戳层级：health/read/export 带 `.SSS`，push 只到秒。
    private var realTimestampSamples: [(label: String, raw: String, epoch: TimeInterval)] {
        [
            ("health.serverTime", Fixture.healthServerTime, Epoch.health),
            ("push.serverTime", Fixture.pushServerTime, Epoch.pushServerTime),
            ("meals.generatedAt", Fixture.mealsGeneratedAt, Epoch.mealsGeneratedAt),
            ("meals.data[0].occurredAt", Fixture.mealsOccurredAt, Epoch.occurredAt),
            ("meals.data[0].serverUpdatedAt", Fixture.mealsServerUpdatedAt, Epoch.mealsServerUpdatedAt),
            ("me.account.createdAt", Fixture.meCreatedAt, Epoch.meCreatedAt),
            ("export.generatedAt", Fixture.exportGeneratedAt, Epoch.exportGeneratedAt),
        ]
    }

    /// 契约要求的解码器：所有真实字符串都必须能解，且数值精确。
    func testCloudJSONDecoderAcceptsEveryRealTimestamp() throws {
        let decoder = CloudJSON.makeDecoder()
        for sample in realTimestampSamples {
            let date = try decoder.decode(DateBox.self, from: boxJSON(sample.raw)).v
            XCTAssertEqual(
                date.timeIntervalSince1970, sample.epoch, accuracy: 0.0005,
                "CloudJSON 应能解析 \(sample.label)=\(sample.raw)"
            )
        }
    }

    /// 旧策略实测：
    /// - iOS 27 的 `JSONDecoder.dateDecodingStrategy = .iso8601` **接受**小数秒（与上一 wave 观察一致）；
    /// - 但在 iOS 26 及更早实现上不保证，因此 DTO 契约不应依赖它。
    ///
    /// 该断言只锁定「本机运行时」的可观测行为；一旦 macOS/iOS 27+ 改了底层解析器，
    /// 这个测试会失败并提示重新评估，而不是让契约悄悄漂移。
    func testLegacyISO8601DecoderStrategyBehaviourOnRealTimestamps() throws {
        let legacy = JSONDecoder()
        legacy.dateDecodingStrategy = .iso8601

        var accepted: [String] = []
        var rejected: [String] = []
        for sample in realTimestampSamples {
            do {
                let date = try legacy.decode(DateBox.self, from: boxJSON(sample.raw)).v
                XCTAssertEqual(
                    date.timeIntervalSince1970, sample.epoch, accuracy: 0.0005,
                    "旧策略若接受，必须解析出同一时刻：\(sample.raw)"
                )
                accepted.append(sample.label)
            } catch {
                rejected.append(sample.label)
                print("[legacy .iso8601] \(sample.label)=\(sample.raw) 抛错：\(error)")
            }
        }

        print("[legacy .iso8601] accepted=\(accepted) rejected=\(rejected)")

        if #available(iOS 27.0, *) {
            XCTAssertTrue(
                rejected.isEmpty,
                "iOS 27 实测 .iso8601 接受带毫秒的真实时间戳；被拒绝的样本：\(rejected)"
            )
        }
    }

    /// 「必然解码失败」假设只对**严格 formatter** 成立：
    /// - `[.withInternetDateTime]` 拒绝 `.SSS`；
    /// - `[.withInternetDateTime, .withFractionalSeconds]` 反过来拒绝无小数的 push 时间戳。
    /// 因此单一 ISO8601DateFormatter 无法同时覆盖两个真实格式，这正是要固定
    /// `Date.ISO8601FormatStyle()` / 自定义策略的原因。
    func testStrictISO8601FormattersCannotCoverBothRealFormats() {
        let strict = ISO8601DateFormatter()
        strict.formatOptions = [.withInternetDateTime]
        XCTAssertNil(strict.date(from: Fixture.healthServerTime))
        XCTAssertNotNil(strict.date(from: Fixture.pushServerTime))

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        XCTAssertNotNil(fractional.date(from: Fixture.healthServerTime))
        XCTAssertNil(fractional.date(from: Fixture.pushServerTime))
    }
}