import Foundation

/// 云同步客户端配置（Sprint 1 骨架，不连接真实 Cloudflare Worker）。
///
/// 敏感信息分两处存放：
/// - `deviceKey` / `registrationToken` 只进 Keychain；
/// - `enabled` / `endpoint` / `photoUploadEnabled` / `deviceId` / 上次上传时间进 `UserDefaults`（`@AppStorage` 同键）。
///
/// 任何凭据都不得写入 `UserDefaults`、源码、测试快照或日志；展示只允许前缀。
struct CloudAPIConfig: Equatable, Sendable {
    /// 端点（设置页可改；默认占位域名，未部署服务端前不可用）
    var baseURL: URL
    /// 设备 key（注册成功后由服务端下发一次；Bearer 认证用）
    var deviceKey: String?
    /// 注册令牌（首次注册设备用；注册成功后由用户自行清除）
    var registrationToken: String?
    /// 云同步总开关（默认关；不自动上传）
    var enabled: Bool
    /// 餐食照片二进制上传开关（默认关：额外占用云端存储，且涉及隐私）
    ///
    /// 与 `enabled` 同属「非敏感配置」，存 `UserDefaults`。协调器**每个上传批次开始时**
    /// 通过 `isPhotoUploadEnabled(in:)` 重新读取，改开关后下一次上传即生效，无需重启。
    var photoUploadEnabled: Bool

    // MARK: - 常量与存储 key

    /// 占位端点：真实 Worker 部署后再由用户在设置页改成自己的域名
    static let defaultEndpointString = "https://api.example.com"
    /// 占位端点 URL
    static let defaultBaseURL = URL(string: defaultEndpointString)!

    /// 设置页 / CloudSyncCoordinator 共用的 `UserDefaults` key（与 `@AppStorage` 对齐）
    enum StorageKey {
        static let enabled = "cloud.enabled"
        static let endpoint = "cloud.endpoint"
        static let deviceId = "cloud.deviceId"
        static let lastUploadAt = "cloud.lastUploadAt"
        static let lastFullUploadAt = "cloud.lastFullUploadAt"
        /// 照片二进制上传开关（默认 `false`；未写入时读取为 false）
        static let photoUploadEnabled = "cloud.photoUploadEnabled"
    }

    /// 设备 key 的 Keychain 条目（service 固定，account 区分用途）
    static let deviceKeyKeychain = KeychainStore(
        service: "com.pigeon.foodjournal.cloud", account: "deviceKey"
    )
    /// 注册令牌的 Keychain 条目
    static let registrationTokenKeychain = KeychainStore(
        service: "com.pigeon.foodjournal.cloud", account: "registrationToken"
    )

    // MARK: - 便捷属性

    var hasDeviceKey: Bool {
        guard let deviceKey else { return false }
        return !deviceKey.isEmpty
    }

    var hasRegistrationToken: Bool {
        guard let registrationToken else { return false }
        return !registrationToken.isEmpty
    }

    /// 端点是否仍是占位地址（用于设置页提示「未配置真实服务端」）
    var isPlaceholderEndpoint: Bool {
        baseURL.host == CloudAPIConfig.defaultBaseURL.host
    }

    // MARK: - 构造 / 加载 / 保存

    init(
        baseURL: URL = CloudAPIConfig.defaultBaseURL,
        deviceKey: String? = nil,
        registrationToken: String? = nil,
        enabled: Bool = false,
        photoUploadEnabled: Bool = false
    ) {
        self.baseURL = baseURL
        self.deviceKey = deviceKey
        self.registrationToken = registrationToken
        self.enabled = enabled
        self.photoUploadEnabled = photoUploadEnabled
    }

    /// 从 `UserDefaults` + Keychain 读取；端点非法时回落到占位地址，避免 UI 崩溃
    static func load(from defaults: UserDefaults = .standard) -> CloudAPIConfig {
        let rawEndpoint = defaults.string(forKey: StorageKey.endpoint) ?? ""
        let baseURL = normalizedBaseURL(rawEndpoint) ?? defaultBaseURL
        return CloudAPIConfig(
            baseURL: baseURL,
            deviceKey: deviceKeyKeychain.load(),
            registrationToken: registrationTokenKeychain.load(),
            enabled: defaults.bool(forKey: StorageKey.enabled),
            photoUploadEnabled: isPhotoUploadEnabled(in: defaults)
        )
    }

    /// 照片上传开关的读取接口（默认关）。
    ///
    /// 只读 `UserDefaults`、不碰 Keychain：协调器在每个上传批次开始时调用，
    /// 保证设置页改动在下一次上传即生效（不在协调器初始化时缓存）。
    static func isPhotoUploadEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: StorageKey.photoUploadEnabled)
    }

    /// 只把非敏感配置写入 `UserDefaults`；凭据必须走 Keychain
    func saveNonSensitive(to defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: StorageKey.enabled)
        defaults.set(baseURL.absoluteString, forKey: StorageKey.endpoint)
        defaults.set(photoUploadEnabled, forKey: StorageKey.photoUploadEnabled)
    }

    /// 保存设备 key（注册成功回调里调用）
    func saveDeviceKey(_ key: String) throws {
        try Self.deviceKeyKeychain.save(key)
    }

    /// 保存注册令牌（用户输入时调用；不要写入 UserDefaults）
    func saveRegistrationToken(_ token: String) throws {
        try Self.registrationTokenKeychain.save(token)
    }

    /// 清除本机保存的注册令牌（注册成功后建议清除，令牌只在首次注册时使用）
    static func clearRegistrationToken() {
        registrationTokenKeychain.delete()
    }

    // MARK: - 校验与展示

    /// 规范化端点输入：允许省略 `https://`；只接受 http/https 且必须有 host。
    /// 返回 nil 表示输入不可用（调用方保留旧值并提示，不静默写入坏地址）。
    static func normalizedBaseURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty
        else {
            return nil
        }
        // 去掉末尾斜杠，保证拼接 `/v1/...` 时不会出现双斜杠
        return URL(string: url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
            ?? url
    }

    /// 设备 key 的展示前缀（如 `fjdev_ab12…`）：只用于 UI 与日志确认，不暴露完整 key。
    static func deviceKeyPrefix(_ key: String?, length: Int = 10) -> String? {
        guard let key, !key.isEmpty else { return nil }
        let prefix = key.prefix(max(1, length))
        return "\(prefix)…"
    }

    /// 端点展示文案（去掉可能的尾部斜杠）
    var endpointDisplay: String {
        baseURL.absoluteString
    }
}
