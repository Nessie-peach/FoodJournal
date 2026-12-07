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

    func testUploadPhotoSendsBinaryWithContentType() async throws {
        let mealID = UUID()
        let payload = Data(repeating: 0xAB, count: 128)
        StubURLProtocol.setHandler { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.url?.path, "/v1/meals/\(mealID.uuidString)/photos/0")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
            XCTAssertEqual(request.bodyData, payload)
            return .init(status: 204, body: Data())
        }

        try await makeClient().uploadPhoto(mealID: mealID, index: 0, data: payload)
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

    // MARK: - 状态码映射

    func testHTTPStatusCodesMapToContractErrors() async {
        let statuses: [(Int, CloudAPIErrorCode)] = [
            (401, .unauthorized),
            (403, .forbidden),
            (404, .notFound),
            (409, .conflict),
            (413, .payloadTooLarge),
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
