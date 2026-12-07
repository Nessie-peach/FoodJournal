import Foundation

/// 云 API 客户端抽象：Coordinator 与测试都依赖该协议，不直接依赖 `URLSession`。
/// 所有实现必须是 `Sendable`（会被跨 actor 传参）。
protocol CloudAPIClientProtocol: Sendable {
    /// `GET /v1/health`
    func health() async throws -> CloudHealth
    /// `POST /v1/devices/register`
    func registerDevice(
        name: String,
        platform: String,
        appVersion: String,
        registrationToken: String
    ) async throws -> DeviceRegistration
    /// `POST /v1/sync/push`
    func push(_ request: SyncPushRequest) async throws -> SyncPushResponse
    /// `PUT /v1/meals/{id}/photos/{index}`
    func uploadPhoto(mealID: UUID, index: Int, data: Data) async throws
}

/// Cloudflare Worker 的 HTTP 客户端骨架（Sprint 1 不要求真实服务端）。
///
/// 约定：
/// - Bearer 认证；注册走 `X-Registration-Token`，不发送设备 key
/// - 客户端内**不重试**：重试与退避由 `CloudSyncCoordinator` 负责
/// - 错误只映射为 `CloudAPIError`（code / message / statusCode / requestId），
///   绝不把请求头、token、请求体或响应正文拼进错误文案
/// - 不含任何真实域名/密钥；`baseURL` 来自 `CloudAPIConfig`
struct CloudAPIClient: CloudAPIClientProtocol, @unchecked Sendable {
    private let config: CloudAPIConfig
    private let session: URLSession

    /// 请求头 / 资源超时（秒）
    static let requestTimeout: TimeInterval = 30
    static let resourceTimeout: TimeInterval = 60

    init(config: CloudAPIConfig, session: URLSession? = nil) {
        self.config = config
        self.session = session ?? Self.makeSession()
    }

    /// 默认会话：ephemeral（不落 cookie/缓存），统一超时
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }

    // MARK: - 端点

    func health() async throws -> CloudHealth {
        var request = try makeRequest(path: "v1/health", method: "GET")
        if let deviceKey = config.deviceKey, !deviceKey.isEmpty {
            request.setValue("Bearer \(deviceKey)", forHTTPHeaderField: "Authorization")
        }
        return try await send(request, as: CloudHealth.self)
    }

    func registerDevice(
        name: String,
        platform: String,
        appVersion: String,
        registrationToken: String
    ) async throws -> DeviceRegistration {
        let body = try CloudJSON.encode(
            DeviceRegistrationRequest(
                name: name, platform: platform, appVersion: appVersion
            )
        )
        var request = try makeRequest(path: "v1/devices/register", method: "POST", body: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 注册只认注册令牌，不附带（可能尚不存在的）设备 key
        request.setValue(registrationToken, forHTTPHeaderField: "X-Registration-Token")
        return try await send(request, as: DeviceRegistration.self)
    }

    func push(_ request: SyncPushRequest) async throws -> SyncPushResponse {
        guard let deviceKey = config.deviceKey, !deviceKey.isEmpty else {
            throw CloudAPIError(code: .notConfigured, message: "尚未注册设备，无法上传")
        }
        let body = try CloudJSON.encode(request)
        var urlRequest = try makeRequest(path: "v1/sync/push", method: "POST", body: body)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("Bearer \(deviceKey)", forHTTPHeaderField: "Authorization")
        return try await send(urlRequest, as: SyncPushResponse.self)
    }

    func uploadPhoto(mealID: UUID, index: Int, data: Data) async throws {
        // R18：上传前校验体积/空照片，超限直接失败并让调用方记录，不静默发送
        switch CloudPhotoPolicy.validate(data) {
        case .ok:
            break
        case .empty:
            throw CloudAPIError(code: .unknown, message: "空照片，已跳过")
        case .tooLarge(let bytes):
            throw CloudAPIError(
                code: .payloadTooLarge,
                message: "照片 \(bytes) 字节超过上限 \(CloudPhotoPolicy.maxBytes) 字节"
            )
        }
        guard let deviceKey = config.deviceKey, !deviceKey.isEmpty else {
            throw CloudAPIError(code: .notConfigured, message: "尚未注册设备，无法上传照片")
        }
        guard index >= 0 else {
            throw CloudAPIError(code: .invalidURL, message: "照片序号无效")
        }

        var request = try makeRequest(
            path: "v1/meals/\(mealID.uuidString)/photos/\(index)",
            method: "PUT",
            body: data
        )
        request.setValue(CloudPhotoPolicy.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(deviceKey)", forHTTPHeaderField: "Authorization")
        try await sendExpectingNoContent(request)
    }

    // MARK: - 请求构造

    private func makeRequest(
        path: String,
        method: String,
        body: Data? = nil
    ) throws -> URLRequest {
        let base = config.baseURL.absoluteString
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: base + "/" + path) else {
            throw CloudAPIError(code: .invalidURL, message: "端点地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = Self.requestTimeout
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    // MARK: - 发送与错误映射

    private func send<T: Decodable>(
        _ request: URLRequest, as type: T.Type
    ) async throws -> T {
        let (data, response) = try await perform(request)
        let http = try httpResponse(response)
        let requestID = http.value(forHTTPHeaderField: "X-Request-Id")
        guard (200..<300).contains(http.statusCode) else {
            throw CloudAPIError.http(
                status: http.statusCode, body: data, requestId: requestID
            )
        }
        do {
            return try CloudJSON.decode(T.self, from: data)
        } catch {
            // 不携带响应正文：可能含服务端内部信息
            throw CloudAPIError(
                code: .decoding,
                message: "响应解析失败，请检查服务端版本",
                requestId: requestID,
                statusCode: http.statusCode
            )
        }
    }

    private func sendExpectingNoContent(_ request: URLRequest) async throws {
        let (data, response) = try await perform(request)
        let http = try httpResponse(response)
        let requestID = http.value(forHTTPHeaderField: "X-Request-Id")
        guard (200..<300).contains(http.statusCode) else {
            throw CloudAPIError.http(
                status: http.statusCode, body: data, requestId: requestID
            )
        }
    }

    private func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch let error as URLError {
            throw Self.mapURLError(error)
        } catch {
            throw CloudAPIError(code: .network, message: "网络请求失败")
        }
    }

    private func httpResponse(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else {
            throw CloudAPIError(code: .network, message: "服务端响应格式无效")
        }
        return http
    }

    /// URLError → 契约错误码。文案只含错误类别，不含 URL / 请求头 / token。
    static func mapURLError(_ error: URLError) -> CloudAPIError {
        switch error.code {
        case .timedOut:
            return CloudAPIError(code: .timeout, message: "请求超时，请稍后重试")
        case .notConnectedToInternet:
            return CloudAPIError(code: .network, message: "网络不可用")
        case .networkConnectionLost:
            return CloudAPIError(code: .network, message: "网络连接中断")
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            return CloudAPIError(code: .network, message: "无法连接服务器")
        case .cancelled:
            return CloudAPIError(code: .network, message: "请求已取消")
        default:
            return CloudAPIError(code: .network, message: "网络请求失败（\(error.code.rawValue)）")
        }
    }
}

// MARK: - 注册请求体

/// 注册设备请求体（不含任何凭据；注册令牌走 header）
private struct DeviceRegistrationRequest: Codable, Equatable, Sendable {
    var name: String
    var platform: String
    var appVersion: String
}
