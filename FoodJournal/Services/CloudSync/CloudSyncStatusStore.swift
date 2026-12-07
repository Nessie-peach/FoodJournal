import Foundation
import Observation

/// 云同步状态（`@Observable`）：设置页与状态条的唯一数据源。
///
/// 只保存可展示的摘要（数量/时间/错误文案），不保存 token、请求体或照片内容。
@MainActor
@Observable
final class CloudSyncStatusStore {
    /// 全局共享实例（App 内手动上传与设置页共用）
    static let shared = CloudSyncStatusStore()

    /// 是否正在上传（按钮禁用 / 转圈）
    private(set) var isUploading = false
    /// 待上传条数（`CloudOutbox` 未完成行数）
    private(set) var pendingCount = 0
    /// 上次成功上传时间
    private(set) var lastUploadAt: Date?
    /// 上次上传的批次 ID（排障用，不含内容）
    private(set) var lastBatchID: UUID?
    /// 上次上传成功的变更条数
    private(set) var lastUploadedCount = 0
    /// 最近一次错误（已脱敏，不含凭据/正文）
    private(set) var lastError: String?
    /// 已注册设备 ID 的展示前缀（如 `fjdev_ab12…`）
    private(set) var deviceKeyPrefix: String?
    /// 是否已发生过上传成功（区分「从未上传」与「上传过 0 条」）
    private(set) var hasUploaded = false

    init() {}

    // MARK: - 上传生命周期

    func beginUpload() {
        isUploading = true
        lastError = nil
    }

    func finishUpload(batchID: UUID?, uploaded: Int, at date: Date) {
        isUploading = false
        lastError = nil
        lastBatchID = batchID
        lastUploadedCount = uploaded
        lastUploadAt = date
        hasUploaded = true
    }

    func failUpload(error: String) {
        isUploading = false
        lastError = error
    }

    /// 非批次错误（如照片单张失败、注册失败）
    func recordError(_ message: String) {
        lastError = message
    }

    func clearError() {
        lastError = nil
    }

    // MARK: - 计数与设备

    func updatePendingCount(_ count: Int) {
        pendingCount = max(0, count)
    }

    func refreshPendingCount(using outbox: any CloudOutboxStoreProtocol) {
        do {
            updatePendingCount(try outbox.pendingCount())
        } catch {
            recordError("读取待上传队列失败")
        }
    }

    func recordRegistration(deviceKeyPrefix: String?) {
        self.deviceKeyPrefix = deviceKeyPrefix
    }

    /// 测试/切换账号时重置（不含凭据）
    func reset() {
        isUploading = false
        pendingCount = 0
        lastUploadAt = nil
        lastBatchID = nil
        lastUploadedCount = 0
        lastError = nil
        deviceKeyPrefix = nil
        hasUploaded = false
    }
}
