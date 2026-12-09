import XCTest
@testable import FoodJournal

/// 云 API 客户端：URLProtocol stub，覆盖注册/push/照片/health 与 401/403/429/5xx/超时/解码错误。
/// 断言 Authorization 头存在，但不把 token 打进失败信息。
final class CloudAPIClientTests: XCTestCase {
    private let baseURL = URL(string: "https://api.example.test")!
    private let placeholderKey = "fjdev_test_placeholder_9f3a"

    override func tearDown() {
        StubURLProtocol.setHandler(nil)
        super.tearDown()
    }

    private func makeClient(deviceKey: String? = "fjdev_test_placeholder_9f3a") -> CloudAPIClient {
        let config = CloudAPIConfig(
            baseURL: baseURL, deviceKey: deviceKey, registrationToken: nil, enabled: true
        )
        return CloudAPIClient(config: config, session: StubURLProtocol.makeSession())
    }

    /// 查询参数 → 字典（同名参数只保留最后一个；本契约没有重复参数）
    private static func queryValues(_ request: URLRequest) -> [String: String] {
        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems
        else { return [:] }
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    // MARK: - health

    func testHealthSendsBearerAndDecodes() async throws {
        let serverTime = Date(timeIntervalSince1970: 1_800_000_000)
        let expected = CloudHealth(
            status: "ok", schemaVersion: 1, serverTime: serverTime, minAppVersion: "1.0"
        )
        let expectedAuthorization = "Bearer \(placeholderKey)"
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/v1/health")
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                expectedAuthorization
            )
            return .init(status: 200, body: try CloudJSON.encode(expected))
        }

        let health = try await makeClient().health()
        XCTAssertEqual(health, expected)
    }

    // MARK: - 注册

    func testRegisterDeviceUsesRegistrationTokenHeaderAndNoDeviceKey() async throws {
        let expected = DeviceRegistration(
            deviceId: "dev-1", accountId: "acct-1",
            apiKey: "fjdev_returned_secret_value",
            apiKeyPrefix: "fjdev_retu…"
        )
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/v1/devices/register")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Registration-Token"), "reg-token-placeholder")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), "注册不发送设备 key")
            let body = try XCTUnwrap(request.bodyData)
            let json = try XCTUnwrap(
                JSONSerialization.jsonObject(with: body) as? [String: Any]
            )
            XCTAssertEqual(json["platform"] as? String, "ios")
            XCTAssertEqual(json["appVersion"] as? String, "1.2")
            XCTAssertNotNil(json["name"] as? String)
            XCTAssertNil(json["registrationToken"], "注册令牌只走 header，不写请求体")
            return .init(status: 200, body: try CloudJSON.encode(expected))
        }

        let registration = try await makeClient(deviceKey: nil).registerDevice(
            name: "Test iPhone", platform: "ios", appVersion: "1.2",
            registrationToken: "reg-token-placeholder"
        )
        XCTAssertEqual(registration, expected)
    }

    // MARK: - push

    func testPushEncodesRequestAndDecodesResponse() async throws {
        let batchID = UUID(uuidString: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE")!
        let request = SyncPushRequest(
            batchId: batchID,
            sentAt: Date(timeIntervalSince1970: 1_800_000_100),
            changes: SyncChanges(
                meals: [
                    MealDTO(
                        id: UUID(),
                        occurredAt: Date(timeIntervalSince1970: 1_800_000_000),
                        businessDay: "2026-10-27",
                        mealType: "lunch",
                        name: "午饭",
                        items: [],
                        photos: [],
                        clientUpdatedAt: Date(timeIntervalSince1970: 1_800_000_050)
                    )
                ]
            )
        )
        let response = SyncPushResponse(
            batchId: batchID,
            accepted: SyncAcceptedCounts(meals: 1),
            skipped: 0,
            conflicts: 0,
            serverTime: Date(timeIntervalSince1970: 1_800_000_200)
        )
        let expectedAuthorization = "Bearer \(placeholderKey)"
        StubURLProtocol.setHandler { urlRequest in
            XCTAssertEqual(urlRequest.httpMethod, "POST")
            XCTAssertEqual(urlRequest.url?.path, "/v1/sync/push")
            XCTAssertEqual(urlRequest.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(
                urlRequest.value(forHTTPHeaderField: "Authorization"),
                expectedAuthorization
            )
            let body = try XCTUnwrap(urlRequest.bodyData)
            let decoded = try CloudJSON.decode(SyncPushRequest.self, from: body)
            XCTAssertEqual(decoded.batchId, batchID)
            XCTAssertEqual(decoded.changes.meals.count, 1)
            XCTAssertEqual(decoded.schemaVersion, 1)
            return .init(status: 200, body: try CloudJSON.encode(response))
        }

        let result = try await makeClient().push(request)
        XCTAssertEqual(result, response)
    }

    func testPushWithoutDeviceKeyFailsAsNotConfigured() async {
        StubURLProtocol.setHandler { _ in
            XCTFail("未配置设备 key 时不应发起网络请求")
            return .init(status: 500, body: Data())
        }
        do {
            _ = try await makeClient(deviceKey: nil).push(SyncPushRequest(changes: SyncChanges()))
            XCTFail("应当抛 notConfigured")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .notConfigured)
        } catch {
            XCTFail("错误类型应为 CloudAPIError：\(error)")
        }
    }

    // MARK: - 照片

    func testUploadPhotoSendsBinaryWithContentTypeAndDigest() async throws {
        let mealID = UUID()
        let payload = Data(repeating: 0xAB, count: 128)
        let digest = CloudDigest.sha256Hex(payload)
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.url?.path, "/v1/meals/\(mealID.uuidString)/photos/0")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "X-Content-SHA256"), digest,
                "上传必须发送 32 字节 hex 小写摘要"
            )
            XCTAssertEqual(request.bodyData, payload)
            let body = CloudPhotoUploadResponse(
                mealId: mealID.uuidString, index: 0,
                contentType: CloudPhotoPolicy.contentType,
                sizeBytes: payload.count, sha256: digest
            )
            return .init(status: 200, body: try CloudJSON.encode(body))
        }

        let response = try await makeClient().uploadPhoto(
            mealID: mealID, index: 0, data: payload
        )
        XCTAssertEqual(response.sha256, digest, "必须解析并保留服务端回显的摘要")
        XCTAssertEqual(response.sizeBytes, payload.count)
    }

    func testUploadPhotoRejectsEmptyAndOversizeWithoutRequest() async {
        StubURLProtocol.setHandler { _ in
            XCTFail("非法照片不应发起网络请求")
            return .init(status: 500, body: Data())
        }
        do {
            try await makeClient().uploadPhoto(mealID: UUID(), index: 0, data: Data())
            XCTFail("空照片应失败")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .unknown)
        } catch {
            XCTFail("错误类型应为 CloudAPIError")
        }

        do {
            try await makeClient().uploadPhoto(
                mealID: UUID(), index: 0,
                data: Data(count: CloudPhotoPolicy.maxBytes + 1)
            )
            XCTFail("超限照片应失败")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .payloadTooLarge)
        } catch {
            XCTFail("错误类型应为 CloudAPIError")
        }
    }

    // MARK: - 只读端点

    /// 读取端点统一用服务端真实响应形状（`toIso` → 带 `.000Z` 毫秒）构造 stub JSON，
    /// 确保客户端不依赖「自己编码的秒级桩数据」。
    func testFetchMeDecodesAccountPrincipalAndScopes() async throws {
        let expectedAuthorization = "Bearer \(placeholderKey)"
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/v1/me")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), expectedAuthorization)
            XCTAssertNil(Self.queryValues(request)["limit"], "me 不接受分页参数")
            return .init(
                status: 200,
                body: Data(#"""
                {
                  "account": {"id": "acct-1", "type": "anonymous",
                              "createdAt": "2026-12-07T12:00:00.000Z"},
                  "principal": {"type": "device", "id": "dev-1",
                                "keyPrefix": "fjdev_ab12", "name": "iPhone",
                                "platform": "ios", "appVersion": "1.2",
                                "createdAt": "2026-12-07T12:00:00.000Z",
                                "lastSeenAt": "2026-12-08T09:30:00.000Z"},
                  "scopes": ["sync:write", "read:self"]
                }
                """#.utf8)
            )
        }

        let me = try await makeClient().fetchMe()
        XCTAssertEqual(me.account.id, "acct-1")
        XCTAssertEqual(me.account.type, "anonymous")
        XCTAssertEqual(me.principal.type, "device")
        XCTAssertEqual(me.principal.keyPrefix, "fjdev_ab12")
        XCTAssertEqual(me.principal.platform, "ios")
        XCTAssertNil(me.principal.lastUsedAt, "client key 的 lastUsedAt 在设备主体上缺失")
        XCTAssertEqual(me.scopes, ["sync:write", "read:self"])
    }

    func testFetchMealsSendsFiltersAndDecodesPageCursor() async throws {
        let expectedAuthorization = "Bearer \(placeholderKey)"
        let mealID = "00000000-0000-4000-8000-000000000001"
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/meals")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), expectedAuthorization)
            let query = Self.queryValues(request)
            XCTAssertEqual(query["limit"], "20")
            XCTAssertEqual(query["cursor"], "cur-1")
            XCTAssertEqual(query["businessDayFrom"], "2026-12-06")
            XCTAssertEqual(query["businessDayTo"], "2026-12-08")
            XCTAssertNil(query["from"], "meals 不支持 from/to，不应发送")
            return .init(
                status: 200,
                body: Data(#"""
                {
                  "schemaVersion": 1,
                  "generatedAt": "2026-12-09T08:13:35.987Z",
                  "timeZone": "UTC",
                  "businessDayBoundaryHour": 4,
                  "data": [
                    {
                      "id": "00000000-0000-4000-8000-000000000001",
                      "occurredAt": "2026-12-07T12:00:00.000Z",
                      "businessDay": "2026-12-07",
                      "mealType": "lunch",
                      "name": "牛肉面",
                      "items": [],
                      "photos": [
                        {"index": 0, "contentType": "image/jpeg", "sizeBytes": 182344,
                         "sha256": "abc123",
                         "url": "/v1/meals/00000000-0000-4000-8000-000000000001/photos/0"}
                      ],
                      "clientUpdatedAt": "2026-12-07T12:01:00.000Z",
                      "serverUpdatedAt": "2026-12-07T12:01:05.123Z"
                    }
                  ],
                  "page": {"limit": 20, "nextCursor": "next-cursor-abc"}
                }
                """#.utf8)
            )
        }

        let page = try await makeClient().fetchMeals(
            CloudListQuery(
                limit: 20, cursor: "cur-1",
                businessDayFrom: "2026-12-06", businessDayTo: "2026-12-08"
            )
        )
        XCTAssertEqual(page.data.count, 1)
        XCTAssertEqual(page.data.first?.id, mealID)
        XCTAssertEqual(page.data.first?.photos.first?.url, "/v1/meals/\(mealID)/photos/0")
        XCTAssertEqual(page.page.nextCursor, "next-cursor-abc")
        XCTAssertEqual(page.timeZone, "UTC")
        XCTAssertEqual(page.businessDayBoundaryHour, 4)
    }

    func testFetchMealDetailDecodesItemEnvelopeWithoutPage() async throws {
        let mealID = "00000000-0000-4000-8000-000000000009"
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/meals/\(mealID)")
            return .init(
                status: 200,
                body: Data(#"""
                {
                  "schemaVersion": 1,
                  "generatedAt": "2026-12-09T08:13:35.987Z",
                  "timeZone": "UTC",
                  "businessDayBoundaryHour": 4,
                  "data": {
                    "id": "00000000-0000-4000-8000-000000000009",
                    "occurredAt": "2026-12-07T12:00:00.000Z",
                    "businessDay": "2026-12-07",
                    "mealType": "lunch",
                    "name": "牛肉面",
                    "items": [],
                    "photos": [],
                    "clientUpdatedAt": "2026-12-07T12:01:00.000Z",
                    "serverUpdatedAt": "2026-12-07T12:01:05.123Z"
                  }
                }
                """#.utf8)
            )
        }

        let envelope = try await makeClient().fetchMeal(id: mealID)
        XCTAssertEqual(envelope.data.id, mealID)
        XCTAssertEqual(envelope.data.name, "牛肉面")
    }

    func testFetchMealNotFoundMapsToNotFound() async {
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/meals/missing")
            return .init(
                status: 404,
                body: Data(#"{"code":"not_found","message":"meal not found","requestId":"req-404"}"#.utf8),
                headers: ["X-Request-Id": "req-404"]
            )
        }
        do {
            _ = try await makeClient().fetchMeal(id: "missing")
            XCTFail("404 应当抛错")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .notFound, "404 必须映射为可区分的 notFound")
            XCTAssertEqual(error.statusCode, 404)
            XCTAssertEqual(error.requestId, "req-404")
        } catch {
            XCTFail("错误类型应为 CloudAPIError：\(error)")
        }
    }

    func testFetchWeightsSendsSecondPrecisionInstantRange() async throws {
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/weights")
            let query = Self.queryValues(request)
            // 服务端 parseIsoInstant 的正在要求带时区；秒级 UTC 是 push 侧同一口径
            XCTAssertEqual(query["from"], "2027-01-15T08:00:00Z")
            XCTAssertEqual(query["to"], "2027-01-16T08:00:00Z")
            XCTAssertNil(query["businessDayFrom"], "weights 不支持业务日过滤")
            return .init(
                status: 200,
                body: Data(#"""
                {
                  "schemaVersion": 1, "generatedAt": "2026-12-09T08:13:35.987Z",
                  "timeZone": "UTC", "businessDayBoundaryHour": 4,
                  "data": [
                    {"id": "w-1", "occurredAt": "2026-12-07T12:00:00.000Z",
                     "weightKg": 70.5,
                     "clientUpdatedAt": "2026-12-07T12:00:00.000Z",
                     "serverUpdatedAt": "2026-12-07T12:00:01.000Z"}
                  ],
                  "page": {"limit": 100, "nextCursor": null}
                }
                """#.utf8)
            )
        }

        let page = try await makeClient().fetchWeights(
            CloudListQuery(
                from: Date(timeIntervalSince1970: 1_800_000_000),
                to: Date(timeIntervalSince1970: 1_800_086_400)
            )
        )
        XCTAssertEqual(page.data.first?.weightKg, 70.5)
        XCTAssertNil(page.page.nextCursor, "nextCursor 为 null 表示最后一页")
    }

    func testFetchJournalsSendsBusinessDayRange() async throws {
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/journals")
            let query = Self.queryValues(request)
            XCTAssertEqual(query["businessDayFrom"], "2026-12-07")
            XCTAssertEqual(query["businessDayTo"], "2026-12-08")
            return .init(
                status: 200,
                body: Data(#"""
                {
                  "schemaVersion": 1, "generatedAt": "2026-12-09T08:13:35.987Z",
                  "timeZone": "UTC", "businessDayBoundaryHour": 4,
                  "data": [
                    {"id": "j-1", "businessDay": "2026-12-07",
                     "date": "2026-12-07T04:00:00.000Z", "text": "今天还行",
                     "clientUpdatedAt": "2026-12-07T12:00:00.000Z",
                     "serverUpdatedAt": "2026-12-07T12:00:01.000Z"}
                  ],
                  "page": {"limit": 100, "nextCursor": null}
                }
                """#.utf8)
            )
        }

        let page = try await makeClient().fetchJournals(
            CloudListQuery(businessDayFrom: "2026-12-07", businessDayTo: "2026-12-08")
        )
        XCTAssertEqual(page.data.first?.text, "今天还行")
        XCTAssertEqual(page.data.first?.businessDay, "2026-12-07")
    }

    func testFetchAdvicesSendsChannelFilter() async throws {
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/advices")
            XCTAssertEqual(Self.queryValues(request)["channel"], "exercise")
            return .init(
                status: 200,
                body: Data(#"""
                {
                  "schemaVersion": 1, "generatedAt": "2026-12-09T08:13:35.987Z",
                  "timeZone": "UTC", "businessDayBoundaryHour": 4,
                  "data": [
                    {"id": "a-1", "businessDay": "2026-12-07",
                     "date": "2026-12-07T04:00:00.000Z", "content": "多走路",
                     "generatedAt": "2026-12-07T04:00:03.000Z",
                     "modelTag": "glm-4.7", "channel": "exercise",
                     "clientUpdatedAt": "2026-12-07T04:00:03.000Z",
                     "serverUpdatedAt": "2026-12-07T04:00:04.000Z"}
                  ],
                  "page": {"limit": 100, "nextCursor": null}
                }
                """#.utf8)
            )
        }

        let page = try await makeClient().fetchAdvices(CloudListQuery(channel: .exercise))
        XCTAssertEqual(page.data.first?.channel, "exercise")
        XCTAssertEqual(page.data.first?.modelTag, "glm-4.7")
    }

    func testFetchHealthSnapshotsDecodesNestedWorkouts() async throws {
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/health-snapshots")
            let query = Self.queryValues(request)
            XCTAssertEqual(query["from"], "2027-01-15T08:00:00Z")
            return .init(
                status: 200,
                body: Data(#"""
                {
                  "schemaVersion": 1, "generatedAt": "2026-12-09T08:13:35.987Z",
                  "timeZone": "UTC", "businessDayBoundaryHour": 4,
                  "data": [
                    {
                      "id": "s-1", "date": "2026-12-07T00:00:00.000Z",
                      "healthKit": {"activeKcal": 620},
                      "garmin": {"hrvLastNightAvg": 46},
                      "workouts": [
                        {"id": "w-1", "uuid": "WORKOUT-1", "activityType": "37",
                         "durationMinutes": 32, "energyKcal": 280,
                         "startAt": "2026-12-07T07:40:00.000Z",
                         "clientUpdatedAt": "2026-12-07T08:00:00.000Z",
                         "serverUpdatedAt": "2026-12-07T08:00:02.000Z"}
                      ],
                      "syncedAt": "2026-12-07T08:00:00.000Z",
                      "clientUpdatedAt": "2026-12-07T08:00:00.000Z",
                      "serverUpdatedAt": "2026-12-07T08:00:02.000Z"
                    }
                  ],
                  "page": {"limit": 100, "nextCursor": "cursor-2"}
                }
                """#.utf8)
            )
        }

        let page = try await makeClient().fetchHealthSnapshots(
            CloudListQuery(from: Date(timeIntervalSince1970: 1_800_000_000))
        )
        XCTAssertEqual(page.data.first?.workouts.count, 1)
        XCTAssertEqual(page.data.first?.workouts.first?.activityType, "37")
        XCTAssertEqual(page.data.first?.healthKit?["activeKcal"], CloudJSONValue.number(620))
        XCTAssertEqual(page.page.nextCursor, "cursor-2")
    }

    func testFetchWorkoutsDecodesList() async throws {
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/workouts")
            return .init(
                status: 200,
                body: Data(#"""
                {
                  "schemaVersion": 1, "generatedAt": "2026-12-09T08:13:35.987Z",
                  "timeZone": "UTC", "businessDayBoundaryHour": 4,
                  "data": [
                    {"id": "w-1", "uuid": "WORKOUT-1", "activityType": "running",
                     "durationMinutes": 30, "energyKcal": null,
                     "startAt": "2026-12-07T07:40:00.000Z",
                     "clientUpdatedAt": "2026-12-07T08:00:00.000Z",
                     "serverUpdatedAt": "2026-12-07T08:00:02.000Z"}
                  ],
                  "page": {"limit": 100, "nextCursor": null}
                }
                """#.utf8)
            )
        }

        let page = try await makeClient().fetchWorkouts(CloudListQuery())
        XCTAssertEqual(page.data.first?.uuid, "WORKOUT-1")
        XCTAssertNil(page.data.first?.energyKcal)
    }

    func testFetchExportDecodesNestedDataAndSendsFlags() async throws {
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/export")
            let query = Self.queryValues(request)
            XCTAssertEqual(query["includeDeleted"], "true")
            XCTAssertEqual(query["includePhotos"], "false")
            return .init(
                status: 200,
                body: Data(#"""
                {
                  "schemaVersion": 1,
                  "generatedAt": "2026-12-09T08:13:35.987Z",
                  "timeZone": "UTC",
                  "businessDayBoundaryHour": 4,
                  "data": {
                    "meals": [
                      {"id": "m-1", "occurredAt": "2026-12-07T12:00:00.000Z",
                       "businessDay": "2026-12-07", "mealType": "lunch", "name": "牛肉面",
                       "items": [], "photos": [],
                       "clientUpdatedAt": "2026-12-07T12:01:00.000Z",
                       "serverUpdatedAt": "2026-12-07T12:01:05.123Z",
                       "deletedAt": "2026-12-08T00:00:00.000Z"}
                    ],
                    "weights": [],
                    "journals": [],
                    "advices": [],
                    "healthSnapshots": [
                      {"id": "s-1", "date": "2026-12-07T00:00:00.000Z",
                       "healthKit": null, "garmin": null, "workouts": [],
                       "syncedAt": "2026-12-07T08:00:00.000Z",
                       "clientUpdatedAt": "2026-12-07T08:00:00.000Z",
                       "serverUpdatedAt": "2026-12-07T08:00:02.000Z",
                       "deletedAt": null}
                    ],
                    "workouts": []
                  }
                }
                """#.utf8)
            )
        }

        let envelope = try await makeClient().fetchExport(includeDeleted: true, includePhotos: false)
        XCTAssertEqual(envelope.data.meals.count, 1)
        XCTAssertEqual(envelope.data.meals.first?.id, "m-1")
        XCTAssertNotNil(envelope.data.meals.first?.deletedAt, "includeDeleted=true 时墓碑带 deletedAt")
        XCTAssertEqual(envelope.data.healthSnapshots.count, 1)
        XCTAssertNil(envelope.data.healthSnapshots.first?.healthKit)
        XCTAssertTrue(envelope.data.weights.isEmpty)
    }

    func testFetchListRejectsOutOfRangeLimitWithoutRequest() async {
        StubURLProtocol.setHandler { _ in
            XCTFail("limit 非法时不应发起网络请求")
            return .init(status: 500, body: Data())
        }
        for limit in [0, 201] {
            do {
                _ = try await makeClient().fetchMeals(CloudListQuery(limit: limit))
                XCTFail("limit=\(limit) 应失败")
            } catch let error as CloudAPIError {
                XCTAssertEqual(error.code, .unknown)
            } catch {
                XCTFail("错误类型应为 CloudAPIError：\(error)")
            }
        }
    }

    func testReadWithoutDeviceKeyFailsAsNotConfigured() async {
        StubURLProtocol.setHandler { _ in
            XCTFail("未配置设备 key 时不应发起网络请求")
            return .init(status: 500, body: Data())
        }
        do {
            _ = try await makeClient(deviceKey: nil).fetchMe()
            XCTFail("应当抛 notConfigured")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .notConfigured)
        } catch {
            XCTFail("错误类型应为 CloudAPIError：\(error)")
        }
    }

    // MARK: - 状态码映射

    func testHTTPStatusCodesMapToContractErrors() async {
        let statuses: [(Int, CloudAPIErrorCode)] = [
            (400, .badRequest),
            (401, .unauthorized),
            (403, .forbidden),
            (404, .notFound),
            (409, .conflict),
            (413, .payloadTooLarge),
            (415, .unsupportedMediaType),
            (422, .validationFailed),
            (429, .rateLimited),
            (500, .server),
            (503, .server),
        ]
        for (status, expected) in statuses {
            StubURLProtocol.setHandler { _ in
                .init(
                    status: status,
                    body: Data(#"{"code":"x","message":"服务端消息","requestId":"req-1"}"#.utf8),
                    headers: ["X-Request-Id": "req-1"]
                )
            }
            do {
                _ = try await makeClient().health()
                XCTFail("HTTP \(status) 应失败")
            } catch let error as CloudAPIError {
                XCTAssertEqual(error.code, expected, "HTTP \(status)")
                XCTAssertEqual(error.statusCode, status)
                XCTAssertEqual(error.requestId, "req-1")
            } catch {
                XCTFail("错误类型应为 CloudAPIError：HTTP \(status)")
            }
        }
    }

    func testTimeoutMapsToTimeout() async {
        StubURLProtocol.setHandler { _ in throw URLError(.timedOut) }
        do {
            _ = try await makeClient().health()
            XCTFail("应当超时")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .timeout)
        } catch {
            XCTFail("错误类型应为 CloudAPIError")
        }
    }

    func testOfflineMapsToNetwork() async {
        StubURLProtocol.setHandler { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await makeClient().health()
            XCTFail("应当网络失败")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .network)
        } catch {
            XCTFail("错误类型应为 CloudAPIError")
        }
    }

    func testDecodingFailureMapsToDecoding() async {
        StubURLProtocol.setHandler { _ in .init(status: 200, body: Data("not json".utf8)) }
        do {
            _ = try await makeClient().health()
            XCTFail("应当解码失败")
        } catch let error as CloudAPIError {
            XCTAssertEqual(error.code, .decoding)
        } catch {
            XCTFail("错误类型应为 CloudAPIError")
        }
    }

    func testErrorsNeverContainToken() async {
        StubURLProtocol.setHandler { _ in
            .init(status: 401, body: Data(#"{"code":"unauthorized","message":"unauthorized"}"#.utf8))
        }
        do {
            _ = try await makeClient().push(SyncPushRequest(changes: SyncChanges()))
            XCTFail("应当 401")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains(placeholderKey))
            XCTAssertFalse(error.localizedDescription.contains("Bearer"))
        }
    }

    // MARK: - 端点

    func testEndpointWithPathKeepsBasePath() async throws {
        let config = CloudAPIConfig(
            baseURL: URL(string: "https://api.example.test/edge")!,
            deviceKey: placeholderKey,
            registrationToken: nil,
            enabled: true
        )
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/edge/v1/health")
            return .init(
                status: 200,
                body: try CloudJSON.encode(
                    CloudHealth(status: "ok", schemaVersion: 1, serverTime: .now)
                )
            )
        }
        _ = try await CloudAPIClient(config: config, session: StubURLProtocol.makeSession()).health()
    }

    func testNormalizedBaseURLRejectsInvalidInput() {
        XCTAssertEqual(
            CloudAPIConfig.normalizedBaseURL("api.example.com")?.absoluteString,
            "https://api.example.com"
        )
        XCTAssertEqual(
            CloudAPIConfig.normalizedBaseURL("https://api.example.com/")?.absoluteString,
            "https://api.example.com"
        )
        XCTAssertNil(CloudAPIConfig.normalizedBaseURL(""))
        XCTAssertNil(CloudAPIConfig.normalizedBaseURL("ftp://api.example.com"))
        XCTAssertNil(CloudAPIConfig.normalizedBaseURL("not a url"))
    }

    func testDeviceKeyPrefixNeverExposesFullKey() {
        XCTAssertEqual(
            CloudAPIConfig.deviceKeyPrefix("fjdev_abcdefghijklmnop", length: 10),
            "fjdev_abcd…"
        )
        XCTAssertNil(CloudAPIConfig.deviceKeyPrefix(nil))
        XCTAssertNil(CloudAPIConfig.deviceKeyPrefix(""))
    }
}

// MARK: - URLProtocol stub

/// 进程内 URLProtocol：只记录/回复测试数据，不访问真实网络。
final class StubURLProtocol: URLProtocol {
    struct StubResponse {
        var status: Int
        var body: Data
        var headers: [String: String] = [:]
    }

    typealias Handler = @Sendable (URLRequest) throws -> StubResponse

    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedHandler: Handler?

    static func setHandler(_ handler: Handler?) {
        lock.lock()
        storedHandler = handler
        lock.unlock()
    }

    private static var handler: Handler? {
        lock.lock()
        defer { lock.unlock() }
        return storedHandler
    }

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        configuration.timeoutIntervalForRequest = 5
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let stub = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: stub.status,
                httpVersion: "HTTP/1.1",
                headerFields: stub.headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !stub.body.isEmpty {
                client?.urlProtocol(self, didLoad: stub.body)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - 读取 URLProtocol 收到的请求体

private extension URLRequest {
    /// `URLSession` 走 URLProtocol 时通常把 body 转成 `httpBodyStream`
    var bodyData: Data? {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
