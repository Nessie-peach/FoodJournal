import SwiftUI
import SwiftData
import UIKit

/// 设置页「云同步」分区（Sprint 1 骨架）：
/// 启用开关、端点、注册令牌、设备注册、状态与手动上传。
///
/// 安全约定：
/// - 设备 key / 注册令牌只进 Keychain；界面不回显完整 key，只显示前缀
/// - 不在日志或错误文案里输出 token
/// - 默认关闭，不自动上传；首次上传需用户点「立即上传」
@MainActor
struct CloudAPISection: View {
    @Environment(\.modelContext) private var modelContext

    @AppStorage(CloudAPIConfig.StorageKey.enabled) private var enabled = false
    @AppStorage(CloudAPIConfig.StorageKey.endpoint) private var endpoint = CloudAPIConfig.defaultEndpointString
    @AppStorage(CloudAPIConfig.StorageKey.deviceId) private var deviceId = ""
    @AppStorage(CloudAPIConfig.StorageKey.lastUploadAt) private var lastUploadAt: Double = 0
    @AppStorage(CloudAPIConfig.StorageKey.photoUploadEnabled) private var photoUploadEnabled = false

    /// 全局状态（`@Observable`，body 内读取自动追踪）
    private var status: CloudSyncStatusStore { CloudSyncStatusStore.shared }

    @State private var endpointDraft = ""
    @State private var registrationToken = ""
    @State private var deviceKey: String?
    @State private var isRegistering = false
    @State private var feedback: String?
    @State private var errorMessage: String?
    @State private var didLoad = false

    // 连接测试 / 云端概览各自独立的局部 loading 与结果状态。
    // 刻意不复用 `status.isUploading`：那是上传状态机，混用会把「读」和「写」的状态耦合在一起（B5）。
    @State private var isTestingConnection = false
    @State private var healthReport: CloudHealthReport?
    @State private var healthTestError: String?
    @State private var isLoadingOverview = false
    @State private var overview: CloudOverview?
    @State private var overviewError: String?

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    private var currentConfig: CloudAPIConfig {
        CloudAPIConfig(
            baseURL: CloudAPIConfig.normalizedBaseURL(endpoint) ?? CloudAPIConfig.defaultBaseURL,
            deviceKey: deviceKey,
            registrationToken: nil,
            enabled: enabled
        )
    }

    private var isRegistered: Bool { deviceKey?.isEmpty == false }

    var body: some View {
        Section {
            Toggle("启用云同步", isOn: $enabled)
                .onChange(of: enabled) { _, isOn in
                    if !isOn {
                        status.clearError()
                    }
                }

            Toggle(isOn: $photoUploadEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("上传餐食照片到云端")
                    Text("额外占用云端存储；仅在「启用云同步」时生效。关闭时只上传照片元数据（尺寸/摘要）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            endpointRow

            registrationTokenRow

            Button {
                registerDevice()
            } label: {
                HStack {
                    if isRegistering { ProgressView().controlSize(.small) }
                    Text(isRegistered ? "重新注册设备" : "注册设备")
                }
            }
            .disabled(isRegistering || registrationToken.trimmingCharacters(in: .whitespaces).isEmpty)

            statusRows

            Button {
                uploadNow()
            } label: {
                HStack {
                    if status.isUploading { ProgressView().controlSize(.small) }
                    Text("立即上传")
                }
            }
            .disabled(status.isUploading || !enabled)

            connectionTestRows

            overviewRows

            if let feedback {
                Text(feedback)
                    .font(.footnote)
                    .foregroundStyle(.green)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            Text("上传范围：餐食（含菜品、照片元数据）、体重、小记、AI 建议、健康快照。不包含：佳明账号密码/令牌、LLM API Key。照片原图默认不上传，只有打开上方「上传餐食照片到云端」后才上传。设备 key 仅存本机 Keychain。")
                .font(.footnote)
                .foregroundStyle(.secondary)

            Button("删除云端数据（Phase 3 未实现）") {}
                .disabled(true)
        } header: {
            Text("云同步")
        } footer: {
            Text("服务端尚未部署；端点默认是占位地址。数据只在你点「立即上传」时发送，失败会按指数退避重试。")
                .font(.footnote)
        }
        .onAppear(perform: loadStoredValues)
    }

    // MARK: - 行

    private var endpointRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("端点")
                Spacer()
                TextField(CloudAPIConfig.defaultEndpointString, text: $endpointDraft)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .onSubmit(saveEndpoint)
            }
            if currentConfig.isPlaceholderEndpoint {
                Text("当前为占位端点，尚未部署服务端。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var registrationTokenRow: some View {
        HStack {
            SecureField("注册令牌（只存 Keychain）", text: $registrationToken)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("保存") { saveRegistrationToken() }
                .disabled(registrationToken.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    @ViewBuilder
    private var statusRows: some View {
        LabeledContent("状态") {
            Text(isRegistered ? "已注册" : "未注册")
                .foregroundStyle(isRegistered ? .green : .secondary)
        }
        if let prefix = CloudAPIConfig.deviceKeyPrefix(deviceKey) {
            LabeledContent("设备 key", value: prefix)
        }
        if !deviceId.isEmpty {
            LabeledContent("设备 ID", value: String(deviceId.prefix(8)) + "…")
        }
        LabeledContent("待上传", value: "\(status.pendingCount) 条")
        LabeledContent("上次上传") {
            Text(lastUploadText)
                .foregroundStyle(.secondary)
        }
        if let lastError = status.lastError {
            Text(lastError)
                .font(.footnote)
                .foregroundStyle(.red)
        }
    }

    private var lastUploadText: String {
        guard lastUploadAt > 0 else { return "从未上传" }
        let date = Date(timeIntervalSince1970: lastUploadAt)
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    // MARK: - 连接测试 / 云端概览

    /// 连接测试：`GET /v1/health`。只读、无副作用。
    @ViewBuilder
    private var connectionTestRows: some View {
        Button {
            testConnection()
        } label: {
            HStack {
                if isTestingConnection { ProgressView().controlSize(.small) }
                Text("测试连接")
            }
        }
        .disabled(isTestingConnection)

        if let healthReport {
            LabeledContent("服务状态", value: healthReport.status)
            LabeledContent("契约版本", value: "v\(healthReport.schemaVersion)")
            LabeledContent("服务器时间", value: healthReport.serverTimeText)
            LabeledContent("最低 App 版本", value: healthReport.minAppVersionText)
        }
        if let healthTestError {
            Text(healthTestError)
                .font(.footnote)
                .foregroundStyle(.red)
        }
    }

    /// 云端只读概览：`GET /v1/me` + `GET /v1/export`。结果仅在内存展示。
    @ViewBuilder
    private var overviewRows: some View {
        Button {
            loadOverview()
        } label: {
            HStack {
                if isLoadingOverview { ProgressView().controlSize(.small) }
                Text("读取云端数据概览")
            }
        }
        .disabled(isLoadingOverview)

        if let overview {
            LabeledContent("账号类型", value: overview.accountTypeText)
            LabeledContent("设备 key", value: overview.keyPrefix)
            LabeledContent("权限范围", value: overview.scopesText)
            LabeledContent("数据生成时间", value: overview.generatedAtText)
            LabeledContent("餐食", value: "\(overview.counts.meals) 条")
            LabeledContent("体重", value: "\(overview.counts.weights) 条")
            LabeledContent("小记", value: "\(overview.counts.journals) 条")
            LabeledContent("AI 建议", value: "\(overview.counts.advices) 条")
            LabeledContent("健康快照", value: "\(overview.counts.healthSnapshots) 条")
            LabeledContent("运动", value: "\(overview.counts.workouts) 条")
            if overview.counts.isEmpty {
                Text("云端暂无数据")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text("概览只在本次会话内存展示：不写入本地数据库，不与本地数据合并，也不覆盖任何本地记录。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if let overviewError {
            Text(overviewError)
                .font(.footnote)
                .foregroundStyle(.red)
        }
    }

    // MARK: - 动作

    private func loadStoredValues() {
        guard !didLoad else { return }
        didLoad = true
        endpointDraft = endpoint
        deviceKey = CloudAPIConfig.deviceKeyKeychain.load()
        if let prefix = CloudAPIConfig.deviceKeyPrefix(deviceKey) {
            status.recordRegistration(deviceKeyPrefix: prefix)
        }
        refreshPendingCount()
    }

    private func refreshPendingCount() {
        let outbox = CloudOutboxStore(context: modelContext)
        status.refreshPendingCount(using: outbox)
    }

    private func saveEndpoint() {
        guard let url = CloudAPIConfig.normalizedBaseURL(endpointDraft) else {
            errorMessage = "端点地址无效，请填写 https:// 开头的完整地址"
            feedback = nil
            return
        }
        endpoint = url.absoluteString
        endpointDraft = url.absoluteString
        errorMessage = nil
        feedback = "端点已保存"
    }

    private func saveRegistrationToken() {
        let token = registrationToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        do {
            try CloudAPIConfig.registrationTokenKeychain.save(token)
            registrationToken = ""
            errorMessage = nil
            feedback = "注册令牌已存入 Keychain"
        } catch {
            errorMessage = "注册令牌保存失败"
            feedback = nil
        }
    }

    private func registerDevice() {
        let token = registrationToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (CloudAPIConfig.registrationTokenKeychain.load() ?? "")
            : registrationToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            errorMessage = "请先填写注册令牌"
            return
        }
        guard let baseURL = CloudAPIConfig.normalizedBaseURL(endpoint) else {
            errorMessage = "端点地址无效"
            return
        }

        isRegistering = true
        errorMessage = nil
        feedback = nil
        let config = CloudAPIConfig(
            baseURL: baseURL,
            deviceKey: nil,
            registrationToken: token,
            enabled: enabled
        )
        let client = CloudAPIClient(config: config)

        Task {
            defer { isRegistering = false }
            do {
                let registration = try await client.registerDevice(
                    name: UIDevice.current.name,
                    platform: "ios",
                    appVersion: appVersion,
                    registrationToken: token
                )
                try CloudAPIConfig.deviceKeyKeychain.save(registration.apiKey)
                deviceKey = registration.apiKey
                deviceId = registration.deviceId
                CloudAPIConfig.clearRegistrationToken()
                status.recordRegistration(
                    deviceKeyPrefix: CloudAPIConfig.deviceKeyPrefix(registration.apiKey)
                )
                feedback = "设备已注册：\(registration.apiKeyPrefix)"
            } catch {
                errorMessage = CloudSyncCoordinator.errorMessage(error)
            }
        }
    }

    private func uploadNow() {
        guard enabled else {
            errorMessage = "请先启用云同步"
            return
        }
        guard currentConfig.hasDeviceKey else {
            errorMessage = "请先注册设备"
            return
        }
        guard let baseURL = CloudAPIConfig.normalizedBaseURL(endpoint) else {
            errorMessage = "端点地址无效"
            return
        }
        saveEndpoint()

        let config = CloudAPIConfig(
            baseURL: baseURL,
            deviceKey: deviceKey,
            registrationToken: nil,
            enabled: enabled
        )
        let outbox = CloudOutboxStore(context: modelContext)
        let coordinator = CloudSyncCoordinator(
            context: modelContext,
            client: CloudAPIClient(config: config),
            status: status,
            outbox: outbox
        )
        errorMessage = nil
        feedback = nil

        Task {
            do {
                let count = try await coordinator.syncNow()
                lastUploadAt = Date().timeIntervalSince1970
                feedback = count > 0 ? "已上传 \(count) 条变更" : "没有待上传变更"
            } catch {
                // isUploading 由协调器统一收尾（成功/失败/抛错都复位），视图层不再驱动状态机
                errorMessage = CloudSyncCoordinator.errorMessage(error)
            }
        }
    }

    /// 用当前端点（优先使用输入框里的草稿）+ 已保存的设备 key 构造客户端（不落任何配置）
    private func makeCloudClient() -> CloudAPIClient? {
        let draft = endpointDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = draft.isEmpty ? endpoint : draft
        guard let baseURL = CloudAPIConfig.normalizedBaseURL(source) else { return nil }
        return CloudAPIClient(config: CloudAPIConfig(
            baseURL: baseURL,
            deviceKey: deviceKey,
            registrationToken: nil,
            enabled: enabled,
            photoUploadEnabled: photoUploadEnabled
        ))
    }

    /// 连接测试：独立 loading 状态，不触碰上传状态机。
    private func testConnection() {
        guard let client = makeCloudClient() else {
            healthReport = nil
            healthTestError = "端点地址无效，请填写 https:// 开头的完整地址"
            return
        }
        isTestingConnection = true
        healthReport = nil
        healthTestError = nil

        Task {
            defer { isTestingConnection = false }
            switch await CloudReadOnlyProbe.checkHealth(using: client) {
            case .success(let report):
                healthReport = report
            case .failure(let message):
                healthTestError = message
            }
        }
    }

    /// 云端概览：只读，结果仅存于视图状态；失败只影响本区块。
    private func loadOverview() {
        guard let client = makeCloudClient() else {
            overview = nil
            overviewError = "端点地址无效，请填写 https:// 开头的完整地址"
            return
        }
        isLoadingOverview = true
        overview = nil
        overviewError = nil

        Task {
            defer { isLoadingOverview = false }
            switch await CloudReadOnlyProbe.loadOverview(using: client) {
            case .success(let value):
                overview = value
            case .failure(let message):
                overviewError = message
            }
        }
    }
}

// MARK: - 只读诊断模型（连接测试 / 云端概览）

/// `GET /v1/health` 的可展示摘要：时间按设备本地时区格式化。
struct CloudHealthReport: Equatable {
    var status: String
    var schemaVersion: Int
    var serverTime: Date
    var minAppVersion: String?

    init(health: CloudHealth) {
        status = health.status
        schemaVersion = health.schemaVersion
        serverTime = health.serverTime
        minAppVersion = health.minAppVersion
    }

    var serverTimeText: String {
        serverTime.formatted(date: .abbreviated, time: .standard)
    }

    var minAppVersionText: String {
        guard let minAppVersion, !minAppVersion.isEmpty else { return "未提供" }
        return minAppVersion
    }
}

/// 云端只读概览：把 `CloudMe` 与 `CloudExportData` 收敛成纯展示数据。
///
/// **只读保证**：本类型只有值语义字段，不持有 `ModelContext`，也不执行任何写库操作；
/// 概览结果只在视图 `@State` 里存活，不写 SwiftData、不与本地数据合并。
struct CloudOverview: Equatable {
    struct Counts: Equatable {
        var meals = 0
        var weights = 0
        var journals = 0
        var advices = 0
        var healthSnapshots = 0
        var workouts = 0

        init(data: CloudExportData) {
            meals = data.meals.count
            weights = data.weights.count
            journals = data.journals.count
            advices = data.advices.count
            healthSnapshots = data.healthSnapshots.count
            workouts = data.workouts.count
        }

        var total: Int {
            meals + weights + journals + advices + healthSnapshots + workouts
        }

        /// 空数据必须给出明确文案，不能显示 0 条却像加载失败
        var isEmpty: Bool { total == 0 }
    }

    var accountType: String
    var keyPrefix: String
    var scopes: [String]
    var generatedAt: Date
    var counts: Counts

    init(me: CloudMe, export: CloudExportData, generatedAt: Date) {
        accountType = me.account.type
        keyPrefix = me.principal.keyPrefix
        scopes = me.scopes
        self.generatedAt = generatedAt
        counts = Counts(data: export)
    }

    var accountTypeText: String {
        switch accountType {
        case "anonymous": return "匿名设备"
        case "user": return "用户"
        default: return accountType
        }
    }

    var scopesText: String {
        scopes.isEmpty ? "无" : scopes.joined(separator: "、")
    }

    var generatedAtText: String {
        generatedAt.formatted(date: .abbreviated, time: .standard)
    }
}

/// 连接测试结果（成功 / 可读错误文案）
enum CloudHealthOutcome: Equatable {
    case success(CloudHealthReport)
    case failure(String)
}

/// 云端概览结果（成功 / 可读错误文案）
enum CloudOverviewOutcome: Equatable {
    case success(CloudOverview)
    case failure(String)
}

/// 只读诊断入口：调用现有只读端点，把结果收敛为可展示状态。
///
/// 失败文案统一走 `CloudSyncCoordinator.errorMessage`（已区分 notConfigured / forbidden /
/// unauthorized / 网络错误），不拼接 URL、请求头或 token。
enum CloudReadOnlyProbe {
    static func checkHealth(using client: any CloudAPIClientProtocol) async -> CloudHealthOutcome {
        do {
            return .success(CloudHealthReport(health: try await client.health()))
        } catch {
            return .failure(CloudSyncCoordinator.errorMessage(error))
        }
    }

    /// 依次读取账户与全量导出；任一失败即本区块失败，但不影响其它区块。
    static func loadOverview(using client: any CloudAPIClientProtocol) async -> CloudOverviewOutcome {
        do {
            let me = try await client.fetchMe()
            let export = try await client.fetchExport(includeDeleted: false, includePhotos: false)
            return .success(
                CloudOverview(me: me, export: export.data, generatedAt: export.generatedAt)
            )
        } catch {
            return .failure(CloudSyncCoordinator.errorMessage(error))
        }
    }
}
