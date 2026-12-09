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
    ///
    /// 发送二进制 + `X-Content-SHA256`，并解析服务端回显的 `{mealId,index,contentType,sizeBytes,sha256}`；
    /// 摘要或字节数不一致时抛 `CloudAPIError(code: .photoIntegrityMismatch)`（不可重试）。
    @discardableResult
    func uploadPhoto(mealID: UUID, index: Int, data: Data) async throws -> CloudPhotoUploadResponse

    // MARK: - 只读端点（GET /v1/*；只返回模型，不做任何本地持久化）

    /// `GET /v1/me`：账户 / 主体 / scope
    func fetchMe() async throws -> CloudMe
    /// `GET /v1/meals`：游标分页，支持 `businessDayFrom/To`
    func fetchMeals(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudMeal>
    /// `GET /v1/meals/{id}`：单条详情，`data` 为对象（无 `page`）
    func fetchMeal(id: String) async throws -> CloudEnvelope<CloudMeal>
    /// `GET /v1/weights`：游标分页，支持 `from/to`
    func fetchWeights(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudWeight>
    /// `GET /v1/journals`：游标分页，支持 `businessDayFrom/To`
    func fetchJournals(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudJournal>
    /// `GET /v1/advices`：游标分页，支持 `businessDayFrom/To` + `channel`
    func fetchAdvices(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudAdvice>
    /// `GET /v1/health-snapshots`：游标分页，`data[].workouts` 内嵌同日运动
    func fetchHealthSnapshots(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudHealthSnapshot>
    /// `GET /v1/workouts`：游标分页，支持 `from/to`
    func fetchWorkouts(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudWorkout>
    /// `GET /v1/export`：全量快照（不分页；`data` 为各实体集合）
    func fetchExport(includeDeleted: Bool, includePhotos: Bool) async throws -> CloudEnvelope<CloudExportData>
}

// MARK: - 读取查询参数

/// 建议渠道（服务端 `parseAdviceChannel` 只接受 `journal` / `exercise`，其他值 400）
enum CloudAdviceChannel: String, Codable, Equatable, Sendable, CaseIterable {
    case journal
    case exercise
}

/// 读取端点的查询参数集合。各端点只取自己支持的字段：
/// - meals / journals / advices：`businessDayFrom` / `businessDayTo`（`YYYY-MM-DD`，`To` 排他）
/// - weights / health-snapshots / workouts：`from` / `to`（ISO8601，`to` 排他）
/// - advices：额外 `channel`
/// - 全部列表：`limit`（1–200，缺省 100）/ `cursor`
struct CloudListQuery: Equatable, Sendable {
    /// 每页条数；服务端上限 200
    var limit: Int?
    /// 上一页的 `page.nextCursor`（不透明，原样回传）
    var cursor: String?
    var businessDayFrom: String?
    var businessDayTo: String?
    var from: Date?
    var to: Date?
    var channel: CloudAdviceChannel?

    init(
        limit: Int? = nil,
        cursor: String? = nil,
        businessDayFrom: String? = nil,
        businessDayTo: String? = nil,
        from: Date? = nil,
        to: Date? = nil,
        channel: CloudAdviceChannel? = nil
    ) {
        self.limit = limit
        self.cursor = cursor
        self.businessDayFrom = businessDayFrom
        self.businessDayTo = businessDayTo
        self.from = from
        self.to = to
        self.channel = channel
    }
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

    @discardableResult
    func uploadPhoto(mealID: UUID, index: Int, data: Data) async throws -> CloudPhotoUploadResponse {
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

        // 摘要在本机算一次：既作为请求头（服务端据此拒绝被改写的字节），也用于校验响应。
        let digest = CloudDigest.sha256Hex(data)

        var request = try makeRequest(
            path: "v1/meals/\(mealID.uuidString)/photos/\(index)",
            method: "PUT",
            body: data
        )
        request.setValue(CloudPhotoPolicy.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(deviceKey)", forHTTPHeaderField: "Authorization")
        request.setValue(digest, forHTTPHeaderField: "X-Content-SHA256")

        let response = try await send(request, as: CloudPhotoUploadResponse.self)

        // 服务端把实际落库的摘要/字节数回显给客户端；不一致说明本次上传内容与本地不同，
        // 不能当作成功（否则本地照片与云端内容悄悄分叉），且重试同一个字节也不会有不同结果。
        guard response.sha256.caseInsensitiveCompare(digest) == .orderedSame else {
            throw CloudAPIError(
                code: .photoIntegrityMismatch,
                message: "服务端摘要 \(CloudPhotoUploadResponse.shortDigest(response.sha256))"
                    + " 与本地 \(CloudPhotoUploadResponse.shortDigest(digest)) 不一致"
            )
        }
        guard response.sizeBytes == data.count else {
            throw CloudAPIError(
                code: .photoIntegrityMismatch,
                message: "服务端记录 \(response.sizeBytes) 字节，本地 \(data.count) 字节"
            )
        }
        return response
    }

    // MARK: - 只读端点（GET /v1/*）

    func fetchMe() async throws -> CloudMe {
        try await get(path: "v1/me", query: [], as: CloudMe.self)
    }

    func fetchMeals(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudMeal> {
        let items = try Self.queryItems(query, businessDay: true, instant: false, channel: false)
        return try await get(path: "v1/meals", query: items, as: CloudListEnvelope<CloudMeal>.self)
    }

    func fetchMeal(id: String) async throws -> CloudEnvelope<CloudMeal> {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard !id.isEmpty,
              let encoded = id.addingPercentEncoding(withAllowedCharacters: allowed)
        else {
            throw CloudAPIError(code: .invalidURL, message: "餐食标识无效")
        }
        return try await get(path: "v1/meals/\(encoded)", query: [], as: CloudEnvelope<CloudMeal>.self)
    }

    func fetchWeights(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudWeight> {
        let items = try Self.queryItems(query, businessDay: false, instant: true, channel: false)
        return try await get(path: "v1/weights", query: items, as: CloudListEnvelope<CloudWeight>.self)
    }

    func fetchJournals(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudJournal> {
        let items = try Self.queryItems(query, businessDay: true, instant: false, channel: false)
        return try await get(path: "v1/journals", query: items, as: CloudListEnvelope<CloudJournal>.self)
    }

    func fetchAdvices(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudAdvice> {
        let items = try Self.queryItems(query, businessDay: true, instant: false, channel: true)
        return try await get(path: "v1/advices", query: items, as: CloudListEnvelope<CloudAdvice>.self)
    }

    func fetchHealthSnapshots(
        _ query: CloudListQuery
    ) async throws -> CloudListEnvelope<CloudHealthSnapshot> {
        let items = try Self.queryItems(query, businessDay: false, instant: true, channel: false)
        return try await get(
            path: "v1/health-snapshots", query: items,
            as: CloudListEnvelope<CloudHealthSnapshot>.self
        )
    }

    func fetchWorkouts(_ query: CloudListQuery) async throws -> CloudListEnvelope<CloudWorkout> {
        let items = try Self.queryItems(query, businessDay: false, instant: true, channel: false)
        return try await get(path: "v1/workouts", query: items, as: CloudListEnvelope<CloudWorkout>.self)
    }

    func fetchExport(
        includeDeleted: Bool, includePhotos: Bool
    ) async throws -> CloudEnvelope<CloudExportData> {
        let items = [
            URLQueryItem(name: "includeDeleted", value: includeDeleted ? "true" : "false"),
            URLQueryItem(name: "includePhotos", value: includePhotos ? "true" : "false"),
        ]
        return try await get(
            path: "v1/export", query: items, as: CloudEnvelope<CloudExportData>.self
        )
    }

    /// 只读 GET：统一 Bearer 设备 key（不重试、不落库、不写缓存）
    private func get<T: Decodable>(
        path: String, query: [URLQueryItem], as type: T.Type
    ) async throws -> T {
        guard let deviceKey = config.deviceKey, !deviceKey.isEmpty else {
            throw CloudAPIError(code: .notConfigured, message: "尚未注册设备，无法读取云端数据")
        }
        var request = try makeRequest(path: path, method: "GET", query: query)
        request.setValue("Bearer \(deviceKey)", forHTTPHeaderField: "Authorization")
        return try await send(request, as: T.self)
    }

    /// 组装查询参数。`limit` 在网络请求前校验（服务端同样只接受 1–200，非法会 400）；
    /// 每个端点只发送自己支持的参数，多余字段静默忽略（避免误发服务端不认识的参数）。
    private static func queryItems(
        _ query: CloudListQuery,
        businessDay: Bool,
        instant: Bool,
        channel: Bool
    ) throws -> [URLQueryItem] {
        var items: [URLQueryItem] = []

        if let limit = query.limit {
            guard (1...200).contains(limit) else {
                throw CloudAPIError(code: .unknown, message: "limit 必须在 1…200 之间")
            }
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        if let cursor = query.cursor, !cursor.isEmpty {
            items.append(URLQueryItem(name: "cursor", value: cursor))
        }
        if businessDay {
            if let from = query.businessDayFrom, !from.isEmpty {
                items.append(URLQueryItem(name: "businessDayFrom", value: from))
            }
            if let to = query.businessDayTo, !to.isEmpty {
                items.append(URLQueryItem(name: "businessDayTo", value: to))
            }
        }
        if instant {
            if let from = query.from {
                items.append(URLQueryItem(name: "from", value: CloudDateFormat.instantString(from)))
            }
            if let to = query.to {
                items.append(URLQueryItem(name: "to", value: CloudDateFormat.instantString(to)))
            }
        }
        if channel, let channel = query.channel {
            items.append(URLQueryItem(name: "channel", value: channel.rawValue))
        }
        return items
    }

    // MARK: - 请求构造

    private func makeRequest(
        path: String,
        method: String,
        query: [URLQueryItem] = [],
        body: Data? = nil
    ) throws -> URLRequest {
        let base = config.baseURL.absoluteString
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var components = URLComponents(string: base + "/" + path) else {
            throw CloudAPIError(code: .invalidURL, message: "端点地址无效")
        }
        if !query.isEmpty {
            components.queryItems = query
        }
        guard let url = components.url else {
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
