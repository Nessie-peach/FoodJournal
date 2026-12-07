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

    /// 全局状态（`@Observable`，body 内读取自动追踪）
    private var status: CloudSyncStatusStore { CloudSyncStatusStore.shared }

    @State private var endpointDraft = ""
    @State private var registrationToken = ""
    @State private var deviceKey: String?
    @State private var isRegistering = false
    @State private var feedback: String?
    @State private var errorMessage: String?
    @State private var didLoad = false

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

            Text("上传范围：餐食（含菜品、照片元数据）、体重、小记、AI 建议、健康快照。不包含：佳明账号密码/令牌、LLM API Key、照片原图（Sprint 1 只上传元数据）。设备 key 仅存本机 Keychain。")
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
}
