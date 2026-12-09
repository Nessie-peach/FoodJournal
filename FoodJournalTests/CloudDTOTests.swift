import XCTest
@testable import FoodJournal

/// 云端 DTO 契约：golden JSON、ISO8601、业务日、nil vs 0、HRV 口径、channel、运动解析、照片元数据
final class CloudDTOTests: XCTestCase {
    private var calendar: Calendar { Calendar.current }

    private func date(_ m: Int, _ d: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        TestSupport.date(y: m, d: d, hour: hour, minute: minute)
    }

    // MARK: - Golden JSON

    func testMealDTOGoldenJSONDecodes() throws {
        let json = """
        {
          "id": "7B5B0D1E-3D5B-4A8A-9A5D-2B7C9E1F0A11",
          "occurredAt": "2026-10-27T18:32:00Z",
          "businessDay": "2026-10-27",
          "mealType": "dinner",
          "name": "麦当劳巨无霸套餐",
          "items": [
            {
              "id": "C1D2E3F4-0000-4000-8000-000000000001",
              "name": "巨无霸",
              "calories": 550,
              "protein": 25,
              "carbs": 45,
              "fat": 30,
              "source": "official"
            }
          ],
          "photos": [
            { "index": 0, "contentType": "image/jpeg", "sizeBytes": 182344, "sha256": "abc123" }
          ],
          "clientUpdatedAt": "2026-10-27T11:59:00Z"
        }
        """

        let dto = try CloudJSON.decode(MealDTO.self, from: Data(json.utf8))
        XCTAssertEqual(dto.id, UUID(uuidString: "7B5B0D1E-3D5B-4A8A-9A5D-2B7C9E1F0A11"))
        XCTAssertEqual(dto.businessDay, "2026-10-27")
        XCTAssertEqual(dto.mealType, "dinner")
        XCTAssertEqual(dto.name, "麦当劳巨无霸套餐")
        XCTAssertEqual(dto.items.count, 1)
        XCTAssertEqual(dto.items.first?.calories, 550)
        XCTAssertEqual(dto.items.first?.source, "official")
        XCTAssertEqual(dto.photos.first?.index, 0)
        XCTAssertEqual(dto.photos.first?.sizeBytes, 182344)
        XCTAssertEqual(dto.photos.first?.sha256, "abc123")
        XCTAssertEqual(dto.photos.first?.contentType, "image/jpeg")
    }

    func testMealDTOIsCodableAndKeepsISO8601Dates() throws {
        let dto = MealDTO(
            id: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
            occurredAt: date(10, 27, 18, 32),
            businessDay: "2026-10-27",
            mealType: "dinner",
            name: "晚饭",
            items: [FoodItemDTO(id: UUID(), name: "米饭", calories: 200, protein: 4, carbs: 44, fat: 1, source: nil)],
            photos: [],
            clientUpdatedAt: date(10, 27, 18, 40)
        )

        let data = try CloudJSON.encode(dto)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("2026-10-27T"), "日期应为 ISO8601，实际：\(text)")
        XCTAssertTrue(text.contains("Z"), "ISO8601 应带时区标识")

        let decoded = try CloudJSON.decode(MealDTO.self, from: data)
        XCTAssertEqual(decoded, dto, "编解码往返应保持一致（ISO8601 精度到秒）")
    }

    func testEnvelopeCarriesSchemaAndBoundary() throws {
        let meal = MealDTO(
            id: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
            occurredAt: date(10, 27, 12),
            businessDay: "2026-10-27",
            mealType: "lunch",
            name: "午饭",
            items: [],
            photos: [],
            clientUpdatedAt: date(10, 27, 12)
        )
        let envelope = CloudEnvelope(data: meal, generatedAt: date(10, 27, 13))
        XCTAssertEqual(envelope.schemaVersion, 1)
        XCTAssertEqual(envelope.businessDayBoundaryHour, LogicalDay.boundaryHour)
        XCTAssertEqual(envelope.timeZone, TimeZone.current.identifier)

        let data = try CloudJSON.encode(envelope)
        let decoded = try CloudJSON.decode(CloudEnvelope<MealDTO>.self, from: data)
        XCTAssertEqual(decoded, envelope)
    }

    // MARK: - 业务日 vs 自然日

    func testBusinessDayStringUsesLogicalDayBoundary() {
        XCTAssertEqual(CloudDateFormat.businessDayString(date(10, 27, 3, 59)), "2026-10-26", "03:59 归前一业务日")
        XCTAssertEqual(CloudDateFormat.businessDayString(date(10, 27, 4, 0)), "2026-10-27", "04:00 起归当天")
        XCTAssertEqual(CloudDateFormat.businessDayString(date(10, 27, 23, 59)), "2026-10-27")

        // 健康快照用自然日，不参与 04:00 分界
        XCTAssertEqual(CloudDateFormat.calendarDayString(date(10, 27, 3, 59)), "2026-10-27")
        XCTAssertEqual(CloudDateFormat.calendarDayString(date(10, 27, 23, 59)), "2026-10-27")
    }

    func testMealDTOBusinessDayComesFromMealDate() {
        let meal = Meal(
            date: date(10, 27, 1, 30),
            mealType: .dinner,
            name: "夜宵",
            items: []
        )
        let dto = MealDTO(meal: meal, clientUpdatedAt: date(10, 27, 1, 35))
        XCTAssertEqual(dto.businessDay, "2026-10-26")
        XCTAssertEqual(dto.occurredAt, meal.date)
    }

    // MARK: - nil vs 0

    func testGarminOnlySnapshotHasNilHealthKitObject() {
        let snapshot = DailyHealthSnapshot(
            date: date(10, 27, 9),
            activeKcal: 0,
            restingKcal: 0,
            sleepMinutes: 0,
            avgHR: 0,
            hrvMS: nil,
            syncedAt: date(10, 27, 9)
        )
        snapshot.hrvLastNightAvg = 46
        snapshot.stressAvg = 31

        let dto = HealthSnapshotDTO(snapshot: snapshot, clientUpdatedAt: date(10, 27, 9))
        XCTAssertNil(dto.healthKit, "无 HealthKit 数据时不应输出全 0 对象")
        XCTAssertEqual(dto.garmin?.hrvLastNightAvg, 46)
        XCTAssertEqual(dto.garmin?.stressAvg, 31)
        XCTAssertEqual(dto.garmin?.hrvMetric, "RMSSD")
        XCTAssertEqual(dto.date, calendar.startOfDay(for: date(10, 27, 9)), "快照 date 应为自然日")
    }

    func testHealthKitSnapshotMapsZeroToNilAndKeepsValues() {
        let snapshot = DailyHealthSnapshot(
            date: date(10, 27, 20),
            activeKcal: 620,
            restingKcal: 1650,
            sleepMinutes: 412,
            sleepStart: date(10, 26, 23, 41),
            sleepEnd: date(10, 27, 7, 12),
            avgHR: 68,
            hrvMS: 42,
            hrvSource: HRVSource.appleSDNN.rawValue,
            syncedAt: date(10, 27, 8)
        )

        let dto = HealthSnapshotDTO(snapshot: snapshot, clientUpdatedAt: date(10, 27, 8))
        XCTAssertEqual(dto.healthKit?.activeKcal, 620)
        XCTAssertEqual(dto.healthKit?.restingKcal, 1650)
        XCTAssertEqual(dto.healthKit?.sleepMinutes, 412)
        XCTAssertEqual(dto.healthKit?.avgHR, 68)
        XCTAssertEqual(dto.healthKit?.hrvMS, 42)
        XCTAssertEqual(dto.healthKit?.hrvSource, "apple-sdnn")
        XCTAssertNil(dto.garmin, "没有佳明字段时 garmin 应为 nil")
    }

    func testPartialHealthKitDataMapsMissingMetricsToNil() {
        // 只有睡眠：活动/静息/心率在模型里都是 0，DTO 必须输出 nil 而不是 0
        let snapshot = DailyHealthSnapshot(
            date: date(10, 27, 8),
            activeKcal: 0,
            restingKcal: 0,
            sleepMinutes: 380,
            avgHR: 0,
            hrvMS: nil,
            syncedAt: date(10, 27, 8)
        )
        let dto = HealthSnapshotDTO(snapshot: snapshot, clientUpdatedAt: date(10, 27, 8))
        XCTAssertNotNil(dto.healthKit)
        XCTAssertEqual(dto.healthKit?.sleepMinutes, 380)
        XCTAssertNil(dto.healthKit?.activeKcal)
        XCTAssertNil(dto.healthKit?.restingKcal)
        XCTAssertNil(dto.healthKit?.avgHR)
        XCTAssertNil(dto.healthKit?.hrvMS)
        XCTAssertNil(dto.healthKit?.hrvSource)
    }

    func testNoDataSnapshotHasNeitherSource() {
        let snapshot = DailyHealthSnapshot(
            date: date(10, 27, 8),
            activeKcal: 0,
            restingKcal: 0,
            sleepMinutes: 0,
            avgHR: 0,
            hrvMS: nil,
            syncedAt: date(10, 27, 8)
        )
        XCTAssertFalse(snapshot.hasHealthKitData)
        XCTAssertFalse(snapshot.hasGarminData)
        XCTAssertFalse(snapshot.hasAnyData)

        let dto = HealthSnapshotDTO(snapshot: snapshot, clientUpdatedAt: date(10, 27, 8))
        XCTAssertNil(dto.healthKit)
        XCTAssertNil(dto.garmin)
        XCTAssertTrue(dto.workouts.isEmpty)
    }

    // MARK: - HRV 口径

    func testHrvSourcesStaySeparatedWhenBothPresent() {
        let snapshot = DailyHealthSnapshot(
            date: date(10, 27, 8),
            activeKcal: 500,
            sleepMinutes: 400,
            avgHR: 62,
            hrvMS: 42,
            hrvSource: HRVSource.appleSDNN.rawValue,
            syncedAt: date(10, 27, 8)
        )
        snapshot.hrvLastNightAvg = 46
        snapshot.hrvWeeklyAvg = 44
        snapshot.hrvBaselineLow = 38
        snapshot.hrvBaselineHigh = 52

        let dto = HealthSnapshotDTO(snapshot: snapshot, clientUpdatedAt: date(10, 27, 8))
        XCTAssertEqual(dto.healthKit?.hrvMS, 42)
        XCTAssertEqual(dto.healthKit?.hrvSource, "apple-sdnn", "HealthKit 只能是 SDNN 口径")
        XCTAssertEqual(dto.garmin?.hrvLastNightAvg, 46)
        XCTAssertEqual(dto.garmin?.hrvMetric, "RMSSD", "佳明 HRV 固定 RMSSD，与 SDNN 分对象")
    }

    // MARK: - channel

    func testAdviceChannelPreserved() throws {
        let advice = DailyAdvice(
            id: UUID(uuidString: "33333333-3333-4333-8333-333333333333")!,
            date: date(10, 27, 8),
            content: "今天多走路",
            generatedAt: date(10, 27, 8, 5),
            modelTag: "glm-4.7",
            channel: DailyAdvice.Channel.exercise
        )
        let dto = AdviceDTO(advice: advice, clientUpdatedAt: date(10, 27, 8, 6))
        XCTAssertEqual(dto.channel, "exercise")
        XCTAssertEqual(dto.businessDay, "2026-10-27")

        let round = try CloudJSON.decode(AdviceDTO.self, from: try CloudJSON.encode(dto))
        XCTAssertEqual(round.channel, "exercise", "上传/读取都应保留渠道")
        XCTAssertEqual(round.modelTag, "glm-4.7")
    }

    // MARK: - 运动记录解析

    func testWorkoutsAreParsedFromSnapshotJSON() throws {
        let workouts = [
            WorkoutRecord(
                uuid: "W-1", activityType: "37", durationMinutes: 32,
                energyKcal: 280, startDate: date(10, 27, 7, 40)
            ),
            WorkoutRecord(
                uuid: "W-2", activityType: "20", durationMinutes: 25,
                energyKcal: nil, startDate: date(10, 27, 19, 10)
            ),
        ]
        let json = try XCTUnwrap(WorkoutCodec.encode(workouts))
        let snapshot = DailyHealthSnapshot(
            date: date(10, 27, 8),
            activeKcal: 300,
            sleepMinutes: 400,
            avgHR: 60,
            workoutsJSON: json,
            syncedAt: date(10, 27, 8)
        )

        let dto = HealthSnapshotDTO(snapshot: snapshot, clientUpdatedAt: date(10, 27, 8))
        XCTAssertEqual(dto.workouts.count, 2)
        XCTAssertEqual(dto.workouts.first?.id, "W-1")
        XCTAssertEqual(dto.workouts.first?.uuid, "W-1")
        XCTAssertEqual(dto.workouts.first?.activityType, "37")
        XCTAssertEqual(dto.workouts.first?.durationMinutes, 32)
        XCTAssertEqual(dto.workouts.first?.energyKcal, 280)
        XCTAssertNil(dto.workouts.last?.energyKcal, "缺失消耗应保持 nil，不用 0")
    }

    // MARK: - 照片元数据

    func testPhotoMetadataIndexesAndDigest() {
        let first = Data("封面".utf8)
        let second = Data("第二张".utf8)
        let third = Data("第三张".utf8)
        let meal = Meal(
            date: date(10, 27, 12),
            mealType: .lunch,
            name: "午饭",
            photoData: first,
            additionalPhotos: [second, third],
            items: []
        )
        let dto = MealDTO(meal: meal, clientUpdatedAt: date(10, 27, 12))
        XCTAssertEqual(dto.photos.map(\.index), [0, 1, 2])
        XCTAssertEqual(dto.photos[0].sizeBytes, first.count)
        XCTAssertEqual(dto.photos[0].sha256, CloudDigest.sha256Hex(first))
        XCTAssertEqual(dto.photos[1].sha256, CloudDigest.sha256Hex(second))
        XCTAssertEqual(dto.photos[2].contentType, "image/jpeg")
    }

    func testPhotoMetadataSkipsMissingCover() {
        let extra = Data("只有补充照片".utf8)
        let meal = Meal(
            date: date(10, 27, 12),
            mealType: .lunch,
            name: "午饭",
            photoData: nil,
            additionalPhotos: [extra],
            items: []
        )
        let dto = MealDTO(meal: meal, clientUpdatedAt: date(10, 27, 12))
        XCTAssertEqual(dto.photos.count, 1)
        XCTAssertEqual(dto.photos[0].index, 0, "首图缺失时其余照片顶上，index 仍从 0 开始")
        XCTAssertEqual(dto.photos[0].sizeBytes, extra.count)
    }

    func testPhotoPolicyRejectsEmptyAndOversize() {
        XCTAssertEqual(CloudPhotoPolicy.validate(Data()), .empty)
        XCTAssertEqual(CloudPhotoPolicy.validate(Data(count: 1)), .ok)
        XCTAssertEqual(CloudPhotoPolicy.validate(Data(count: CloudPhotoPolicy.maxBytes)), .ok)
        XCTAssertEqual(
            CloudPhotoPolicy.validate(Data(count: CloudPhotoPolicy.maxBytes + 1)),
            .tooLarge(bytes: CloudPhotoPolicy.maxBytes + 1)
        )
        XCTAssertNotNil(CloudPhotoPolicy.validate(Data(count: CloudPhotoPolicy.maxBytes + 1)).errorMessage)
    }

    // MARK: - R34 Garmin 补充字段

    func testGarminExtraMetricsRoundTrip() throws {
        let extra = GarminExtraMetrics(
            steps: 8421, activeKcal: 610, restingKcal: 1602, sleepTotalMin: 405,
            lightSleepMin: 221, avgSleepStress: 22, stressMax: 78,
            bodyBatteryCharged: 45, bodyBatteryDrained: 38,
            hrvStatus: "BALANCED", restingHeartRate: 54
        )
        let json = try XCTUnwrap(try extra.jsonString())
        XCTAssertEqual(GarminExtraMetrics.decode(json), extra)
        XCTAssertNil(try GarminExtraMetrics().jsonString(), "全空不写 JSON")
        XCTAssertNil(GarminExtraMetrics.decode("not json"))
    }

    func testSnapshotWithOnlyExtraMetricsCountsAsGarminData() throws {
        let extra = GarminExtraMetrics(steps: 9000, activeKcal: 500)
        let snapshot = DailyHealthSnapshot(
            date: date(10, 27, 9),
            activeKcal: 0,
            sleepMinutes: 0,
            avgHR: 0,
            garminExtraJSON: try XCTUnwrap(try extra.jsonString()),
            syncedAt: date(10, 27, 9)
        )
        XCTAssertFalse(snapshot.hasHealthKitData)
        XCTAssertTrue(snapshot.hasGarminData)
        XCTAssertTrue(snapshot.hasAnyData)

        let dto = HealthSnapshotDTO(snapshot: snapshot, clientUpdatedAt: date(10, 27, 9))
        XCTAssertNil(dto.healthKit)
        XCTAssertEqual(dto.garmin?.steps, 9000)
        XCTAssertEqual(dto.garmin?.activeKcal, 500)
    }

    // MARK: - Push 请求/响应

    func testSyncPushRequestAndResponseCodable() throws {
        let request = SyncPushRequest(
            batchId: UUID(uuidString: "44444444-4444-4444-8444-444444444444")!,
            sentAt: date(10, 27, 12),
            changes: SyncChanges(
                meals: [],
                deletions: [SyncDeletion(entityType: "meal", id: "X", clientUpdatedAt: date(10, 27, 12))]
            )
        )
        let decoded = try CloudJSON.decode(SyncPushRequest.self, from: try CloudJSON.encode(request))
        XCTAssertEqual(decoded, request)
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertFalse(decoded.changes.isEmpty)

        let response = SyncPushResponse(
            batchId: request.batchId,
            accepted: SyncAcceptedCounts(deletions: 1),
            skipped: 0,
            conflicts: 0,
            serverTime: date(10, 27, 12)
        )
        let decodedResponse = try CloudJSON.decode(SyncPushResponse.self, from: try CloudJSON.encode(response))
        XCTAssertEqual(decodedResponse, response)
        XCTAssertEqual(decodedResponse.accepted.total, 1)
    }

    func testEmptyChangesIsEmpty() {
        XCTAssertTrue(SyncChanges().isEmpty)
        XCTAssertEqual(SyncChanges().totalCount, 0)
    }

    // MARK: - 错误模型

    func testErrorMappingByStatusCode() {
        XCTAssertEqual(CloudAPIError.code(forStatusCode: 400), .badRequest)
        XCTAssertEqual(CloudAPIError.code(forStatusCode: 401), .unauthorized)
        XCTAssertEqual(CloudAPIError.code(forStatusCode: 403), .forbidden)
        XCTAssertEqual(CloudAPIError.code(forStatusCode: 404), .notFound)
        XCTAssertEqual(CloudAPIError.code(forStatusCode: 409), .conflict)
        XCTAssertEqual(CloudAPIError.code(forStatusCode: 413), .payloadTooLarge)
        XCTAssertEqual(CloudAPIError.code(forStatusCode: 415), .unsupportedMediaType)
        XCTAssertEqual(CloudAPIError.code(forStatusCode: 422), .validationFailed)
        XCTAssertEqual(CloudAPIError.code(forStatusCode: 429), .rateLimited)
        XCTAssertEqual(CloudAPIError.code(forStatusCode: 500), .server)
        XCTAssertEqual(CloudAPIError.code(forStatusCode: 503), .server)
        XCTAssertEqual(CloudAPIError.code(forStatusCode: 418), .unknown)
    }

    /// E6：可重试 / 不可重试的分类必须与服务端语义一致
    func testRetryabilityClassification() {
        // 可重试：条件可能自行恢复
        for code in [CloudAPIErrorCode.timeout, .network, .rateLimited, .server] {
            XCTAssertTrue(CloudAPIError(code: code, message: "x").isRetryable, "\(code) 应可重试")
        }
        // 不可重试：请求本身/凭据/契约问题，重试只会重复同一个失败
        let permanent: [CloudAPIErrorCode] = [
            .badRequest, .unauthorized, .forbidden, .notFound, .conflict,
            .unsupportedMediaType, .payloadTooLarge, .validationFailed,
            .decoding, .invalidURL, .notConfigured, .photoIntegrityMismatch,
            .pushRejected, .unknown,
        ]
        for code in permanent {
            XCTAssertFalse(
                CloudAPIError(code: code, message: "x").isRetryable, "\(code) 不应自动重试"
            )
        }
    }

    // MARK: - E5：注册响应 scopes

    func testDeviceRegistrationDecodesScopes() throws {
        let json = #"""
        {"deviceId":"dev-1","accountId":"acct-1","apiKey":"fjdev_secret_value",
         "apiKeyPrefix":"fjdev_secr…","scopes":["sync:write","read:self"]}
        """#
        let registration = try CloudJSON.decode(DeviceRegistration.self, from: Data(json.utf8))
        XCTAssertEqual(registration.deviceId, "dev-1")
        XCTAssertEqual(registration.scopes, ["sync:write", "read:self"])
    }

    func testDeviceRegistrationWithoutScopesDefaultsToEmpty() throws {
        let json = #"""
        {"deviceId":"dev-1","accountId":"acct-1","apiKey":"fjdev_secret_value",
         "apiKeyPrefix":"fjdev_secr…"}
        """#
        let registration = try CloudJSON.decode(DeviceRegistration.self, from: Data(json.utf8))
        XCTAssertEqual(registration.scopes, [], "旧服务端缺 scopes 时必须向后兼容")
        // 编码往返保留空数组（不产生额外字段语义）
        let round = try CloudJSON.decode(
            DeviceRegistration.self, from: try CloudJSON.encode(registration)
        )
        XCTAssertEqual(round, registration)
    }

    func testHTTPErrorDecodesServerBodyWithoutLeakingSecrets() {
        let body = Data(#"{"code":"rate_limited","message":"请求过于频繁","requestId":"req-1"}"#.utf8)
        let error = CloudAPIError.http(status: 429, body: body)
        XCTAssertEqual(error.code, .rateLimited)
        XCTAssertEqual(error.statusCode, 429)
        XCTAssertEqual(error.requestId, "req-1")
        XCTAssertEqual(error.message, "请求过于频繁")
        XCTAssertFalse(error.localizedDescription.contains("Bearer"))
    }

    // MARK: - 服务端时间戳解码（毫秒容错）

    /// 服务端 `toIso`（`server/src/util/time.ts`）输出带 3 位毫秒；`/v1/health` 的
    /// `serverTime` 就是该格式。此用例用服务端真实字符串锁死格式，不依赖客户端自编码的桩数据。
    /// 回退实证：换成 `.iso8601` 后，该用例在严格 Foundation 运行时（拒绝小数秒）会失败；
    /// 本机 iOS 27 运行时的 `.iso8601` 已放宽到接受小数秒，故该条断言在回退下仍通过（见报告）。
    func testHealthDecodesServerMillisTimestamp() throws {
        let json = #"""
        {
          "status": "ok",
          "schemaVersion": 1,
          "serverTime": "2026-12-07T12:00:00.000Z",
          "minAppVersion": "1.2"
        }
        """#
        let health = try CloudJSON.decode(CloudHealth.self, from: Data(json.utf8))
        XCTAssertEqual(health.status, "ok")
        XCTAssertEqual(health.schemaVersion, 1)
        XCTAssertEqual(health.serverTime, Date(timeIntervalSince1970: 1_796_644_800))
        XCTAssertEqual(health.minAppVersion, "1.2")
    }

    func testDecoderAcceptsSecondPrecisionTimestamp() throws {
        let json = #"""
        {"status":"ok","schemaVersion":1,"serverTime":"2026-12-07T12:00:00Z"}
        """#
        let health = try CloudJSON.decode(CloudHealth.self, from: Data(json.utf8))
        XCTAssertEqual(health.serverTime, Date(timeIntervalSince1970: 1_796_644_800))
        XCTAssertNil(health.minAppVersion, "缺失的 minAppVersion 保持 nil，不报错")
    }

    func testDecoderAcceptsTimezoneOffset() throws {
        // 2026-12-07T20:00:00+08:00 与 2026-12-07T12:00:00Z 是同一时刻
        let json = #"""
        {"status":"ok","schemaVersion":1,"serverTime":"2026-12-07T20:00:00+08:00"}
        """#
        let health = try CloudJSON.decode(CloudHealth.self, from: Data(json.utf8))
        XCTAssertEqual(health.serverTime, Date(timeIntervalSince1970: 1_796_644_800))
    }

    func testDecoderAcceptsSixDigitFractionalSeconds() throws {
        let json = #"""
        {"status":"ok","schemaVersion":1,"serverTime":"2026-12-07T12:00:00.123456Z"}
        """#
        let health = try CloudJSON.decode(CloudHealth.self, from: Data(json.utf8))
        XCTAssertEqual(
            health.serverTime.timeIntervalSince1970, 1_796_644_800.123456, accuracy: 0.000_001
        )
    }

    func testInvalidTimestampThrowsInsteadOfSilentlyUsingNow() {
        let json = #"""
        {"status":"ok","schemaVersion":1,"serverTime":"2026-12-07 12:00:00"}
        """#
        XCTAssertThrowsError(try CloudJSON.decode(CloudHealth.self, from: Data(json.utf8))) { error in
            guard case DecodingError.dataCorrupted(let context) = error else {
                return XCTFail("应为 DecodingError.dataCorrupted，实际：\(String(describing: error))")
            }
            XCTAssertTrue(
                context.debugDescription.contains("2026-12-07 12:00:00"),
                "错误应包含无法解析的原始时间戳，实际：\(context.debugDescription)"
            )
        }
    }

    // MARK: - 读取侧 DTO 形状

    func testReadMealDecodesServerShapeWithMillisPhotoURLAndUnknownFields() throws {
        let json = #"""
        {
          "id": "00000000-0000-4000-8000-000000000001",
          "occurredAt": "2026-12-07T12:00:00.000Z",
          "businessDay": "2026-12-07",
          "mealType": "lunch",
          "name": "牛肉面",
          "items": [
            {"id": "f1", "name": "牛肉面", "calories": 520, "protein": 28,
             "carbs": 60, "fat": 16, "source": null}
          ],
          "photos": [
            {"index": 0, "contentType": "image/jpeg", "sizeBytes": 182344,
             "sha256": "abc123",
             "url": "/v1/meals/00000000-0000-4000-8000-000000000001/photos/0"}
          ],
          "clientUpdatedAt": "2026-12-07T12:01:00.000Z",
          "serverUpdatedAt": "2026-12-07T12:01:05.123Z",
          "photosInlineBase64": null
        }
        """#
        let meal = try CloudJSON.decode(CloudMeal.self, from: Data(json.utf8))
        XCTAssertEqual(meal.id, "00000000-0000-4000-8000-000000000001")
        XCTAssertEqual(meal.occurredAt, Date(timeIntervalSince1970: 1_796_644_800))
        XCTAssertEqual(meal.photos.first?.url, "/v1/meals/00000000-0000-4000-8000-000000000001/photos/0")
        XCTAssertEqual(meal.serverUpdatedAt.timeIntervalSince1970, 1_796_644_865.123, accuracy: 0.000_001)
        XCTAssertNil(meal.deletedAt, "列表/详情不带 deletedAt；导出未删行为 null")
        XCTAssertNil(meal.items.first?.source, "source 显式为 null 时保持 nil")
    }

    func testReadListEnvelopeDecodesPageAndMillisTimestamps() throws {
        let json = #"""
        {
          "schemaVersion": 1,
          "generatedAt": "2026-12-09T08:13:35.987Z",
          "timeZone": "UTC",
          "businessDayBoundaryHour": 4,
          "data": [
            {
              "id": "00000000-0000-4000-8000-000000000002",
              "occurredAt": "2026-12-07T12:00:00.000Z",
              "weightKg": 70.5,
              "clientUpdatedAt": "2026-12-07T12:00:00.000Z",
              "serverUpdatedAt": "2026-12-07T12:00:01.000Z"
            }
          ],
          "page": {"limit": 100, "nextCursor": "eyJ2IjoxfQ"}
        }
        """#
        let envelope = try CloudJSON.decode(CloudListEnvelope<CloudWeight>.self, from: Data(json.utf8))
        XCTAssertEqual(envelope.schemaVersion, 1)
        XCTAssertEqual(envelope.timeZone, "UTC")
        XCTAssertEqual(envelope.businessDayBoundaryHour, 4)
        XCTAssertEqual(envelope.data.map(\.weightKg), [70.5])
        XCTAssertEqual(envelope.page.limit, 100)
        XCTAssertEqual(envelope.page.nextCursor, "eyJ2IjoxfQ")
    }

    func testReadSnapshotKeepsRawHealthJSONAndNestedWorkouts() throws {
        let json = #"""
        {
          "id": "00000000-0000-4000-8000-000000000003",
          "date": "2026-12-07T00:00:00.000Z",
          "healthKit": {"activeKcal": 620, "hrvMS": 42, "hrvSource": "apple-sdnn"},
          "garmin": null,
          "workouts": [
            {"id": "w1", "uuid": "WORKOUT-1", "activityType": "37",
             "durationMinutes": 32, "energyKcal": null,
             "startAt": "2026-12-07T07:40:00.000Z",
             "clientUpdatedAt": "2026-12-07T08:00:00.000Z",
             "serverUpdatedAt": "2026-12-07T08:00:02.000Z"}
          ],
          "syncedAt": "2026-12-07T08:00:00.000Z",
          "clientUpdatedAt": "2026-12-07T08:00:00.000Z",
          "serverUpdatedAt": "2026-12-07T08:00:02.000Z"
        }
        """#
        let snapshot = try CloudJSON.decode(CloudHealthSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snapshot.healthKit?["activeKcal"], CloudJSONValue.number(620))
        XCTAssertEqual(snapshot.healthKit?["hrvSource"], CloudJSONValue.string("apple-sdnn"))
        XCTAssertNil(snapshot.garmin, "garmin 为 null 时保持 nil")
        XCTAssertEqual(snapshot.workouts.count, 1)
        XCTAssertNil(snapshot.workouts.first?.energyKcal, "缺失消耗保持 nil，不用 0")
    }
}
