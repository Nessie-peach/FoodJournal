import Foundation
import SwiftData

// MARK: - 邮箱脱敏

/// 展示用邮箱脱敏：本地部分保留前 7 位（不足全保留）+ "***" + 域名。
/// 例：user@example.com → user***@example.com
enum GarminAccountMasker {
    static func mask(_ email: String) -> String {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let at = trimmed.lastIndex(of: "@") else { return "***" }
        let local = String(trimmed[trimmed.startIndex..<at])
        let domain = String(trimmed[at...])
        guard !local.isEmpty else { return "***" + domain }
        let prefix = String(local.prefix(7))
        return prefix + "***" + domain
    }
}

// MARK: - 同步结果

/// 近 N 天 Garmin 同步结果：成功写入天数 + 无数据天数 + 各天失败原因清单（中文）
///
/// B4：三种情形必须可区分——
/// - `daysWritten`：至少一个字段落库的天数
/// - `noDataDays`：当天确实没有记录（不是失败，不得计入熔断）
/// - `failures`：真实错误（鉴权 / 网络 / 解析 / 写入），**只在没有一天写入成功时**才填充
struct GarminSyncOutcome: Equatable, Sendable {
    var daysWritten: Int = 0
    /// 当天确实无数据的天数（既非成功也非失败）
    var noDataDays: Int = 0
    /// 真实错误条目「MM-dd：原因」；只要有一天成功写入就保持为空，
    /// 避免部分成功被 SyncCoordinator 判为整体失败（触发熔断）
    var failures: [String] = []
    /// 部分成功时附带的端点级错误（该天已有字段落库，仅作提示，不计入失败）
    var warnings: [String] = []

    var summaryText: String {
        if !failures.isEmpty {
            return "同步失败：" + failures.joined(separator: "；")
        }
        var parts: [String] = []
        if daysWritten > 0 { parts.append("已同步 \(daysWritten) 天 Garmin 数据") }
        if noDataDays > 0 { parts.append("\(noDataDays) 天无数据") }
        if !warnings.isEmpty { parts.append("部分端点失败：" + warnings.joined(separator: "；")) }
        return parts.isEmpty ? "Garmin 暂无可同步的数据" : parts.joined(separator: "，")
    }
}

// MARK: - 可注入的依赖（便于测试全失败/部分失败/401 语义）

/// 单日 Garmin 数据拉取（生产实现为 `GarminDataClient`）
@MainActor
protocol GarminDataFetching {
    func fetchDaily(date: Date) async throws -> GarminDailyData
}

extension GarminDataClient: GarminDataFetching {}

/// 登录态与免密重登（生产实现见 `GarminAuthSession`）
@MainActor
protocol GarminSessionProviding {
    var isLoggedIn: Bool { get }
    /// 用 Keychain 中的凭据免密重登一次；无凭据或失败返回 false
    func reloginIfPossible() async -> Bool
}

/// 生产实现：包一层 `GarminAuthService` + `GarminTokenStore`
@MainActor
struct GarminAuthSession: GarminSessionProviding {
    let auth: GarminAuthService
    let tokenStore: GarminTokenStore

    var isLoggedIn: Bool { auth.isLoggedIn }

    func reloginIfPossible() async -> Bool {
        guard let credentials = tokenStore.loadCredentials() else { return false }
        do {
            _ = try await auth.login(email: credentials.email, password: credentials.password)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - 同步服务

/// Garmin 数据落库衔接：拉取近 N 天 GarminDailyData → GarminSnapshotFields → 字段级合并写入快照。
/// 仅写 Garmin 专有字段，不覆盖 HealthKit 同步的既有字段。
///
/// 失败语义（R3 + B4）：
/// - 当天没有任何有效字段 → **不写空快照**：确实无记录计入 `noDataDays`，真实错误计入 `errorEntries`
/// - 部分成功（有字段 + 端点 errors）→ 正常写已有字段，端点错误仅作 `warnings`
/// - 只有所有天都因真实错误失败时，`failures` 才非空（避免误触发 SyncCoordinator 熔断）
/// - 仅鉴权失败（401/403 / token 失效）且本机存有登录凭据 → 免密重登一次后重试该天
@MainActor
final class GarminSyncService {
    private let dataClient: any GarminDataFetching
    private let session: any GarminSessionProviding

    init(auth: GarminAuthService? = nil, tokenStore: GarminTokenStore = .shared) {
        let authService = auth ?? GarminAuthService(tokenStore: tokenStore)
        self.dataClient = GarminDataClient(auth: authService)
        self.session = GarminAuthSession(auth: authService, tokenStore: tokenStore)
    }

    /// 测试注入入口：假 fetcher + 假登录态
    init(dataClient: any GarminDataFetching, session: any GarminSessionProviding) {
        self.dataClient = dataClient
        self.session = session
    }

    /// 拉取最近 N 天（含今天）Garmin 数据并逐日落库。
    /// 单天失败不影响其余天；**仅鉴权失败**（401/403、token 失效）时尝试免密重登一次。
    ///
    /// B4 失败语义：
    /// - 当天没有任何有效字段：区分「确实没有记录」（`noDataDays`）与「真实错误」（`failures`）
    /// - 部分成功（至少一天写入）：真实错误降级为 `warnings`，`failures` 保持为空
    /// - 只有一天都没写进去时，真实错误才进入 `failures`
    @discardableResult
    func syncRecent(days: Int = 7, context: ModelContext) async -> GarminSyncOutcome {
        guard session.isLoggedIn else { return GarminSyncOutcome() }

        let repository = HealthSnapshotRepository(context: context)
        let calendar = Calendar.current
        let now = Date()
        var daysWritten = 0
        var noDataDays = 0
        var errorEntries: [String] = []
        var reloginAttempted = false

        for offset in stride(from: days - 1, through: 0, by: -1) {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: now) else { continue }
            var data: GarminDailyData?
            var fetchError: Error?

            do {
                data = try await dataClient.fetchDaily(date: day)
            } catch {
                fetchError = error
            }

            // 免密重登只针对真正的鉴权失败：401/403、明确的 token 失效信号。
            // 不再因为「当天没有数据」或网络波动重登，避免放大登录频率（B4）
            if !reloginAttempted, Self.indicatesAuthFailure(error: fetchError, data: data) {
                reloginAttempted = true
                if await session.reloginIfPossible() {
                    do {
                        data = try await dataClient.fetchDaily(date: day)
                        fetchError = nil
                    } catch {
                        fetchError = error
                    }
                }
            }

            // 没有任何有效字段：不写空快照，但要区分「无数据」与「真实失败」
            guard let data, data.hasAnyValue else {
                if let fetchError {
                    errorEntries.append("\(Self.dayText(day))：\(GarminDataClient.errorSummary(fetchError))")
                } else if let endpointErrors = data?.errors, !endpointErrors.isEmpty {
                    if endpointErrors.allSatisfy(Self.isMissingRecordMessage) {
                        // 端点 404/204：该日确实没有记录，属于无数据而非失败
                        noDataDays += 1
                    } else {
                        errorEntries.append("\(Self.dayText(day))：" + endpointErrors.joined(separator: "；"))
                    }
                } else {
                    noDataDays += 1
                }
                continue
            }

            do {
                try repository.upsertGarmin(
                    date: day,
                    fields: GarminSnapshotFields(from: data),
                    syncedAt: now
                )
                daysWritten += 1
            } catch {
                errorEntries.append("\(Self.dayText(day))：写入失败（\(error.localizedDescription)）")
                continue
            }

            // 部分端点失败：字段已落库，错误仅作提示，不计入整体失败
            if let errors = data.errors, !errors.isEmpty {
                errorEntries.append("\(Self.dayText(day))：" + errors.joined(separator: "；"))
            }
        }

        // B4：部分成功不得判为整体失败。只有一天都没写进去时，真实错误才进入 failures
        let failures = daysWritten == 0 ? errorEntries : []
        let warnings = daysWritten > 0 ? errorEntries : []
        return GarminSyncOutcome(
            daysWritten: daysWritten,
            noDataDays: noDataDays,
            failures: failures,
            warnings: warnings
        )
    }

    // MARK: - 失败分类

    /// 本次拉取是否属于「真正的鉴权失败」——只有这类失败值得免密重登一次
    private static func indicatesAuthFailure(error: Error?, data: GarminDailyData?) -> Bool {
        if let error, isAuthError(error) { return true }
        // 五个端点各自容错，鉴权失败会以错误摘要字符串的形式落在 errors 里
        guard let data, !data.hasAnyValue, let errors = data.errors, !errors.isEmpty else {
            return false
        }
        return errors.contains(where: isAuthMessage)
    }

    private static func isAuthError(_ error: Error) -> Bool {
        guard let authError = error as? GarminAuthError else { return false }
        switch authError {
        case .notLoggedIn, .invalidCredentials:
            return true
        case .other(let detail):
            return isAuthMessage(detail)
        case .network, .challenge:
            return false
        }
    }

    /// 错误摘要里出现 401/403 或明确的未登录提示
    private static func isAuthMessage(_ message: String) -> Bool {
        message.contains("HTTP 401") || message.contains("HTTP 403") || message.contains("尚未登录")
    }

    /// 端点返回 404/204：该日没有记录，属于「无数据」而不是失败
    private static func isMissingRecordMessage(_ message: String) -> Bool {
        message.contains("HTTP 404") || message.contains("HTTP 204")
    }

    /// 日期 →「MM-dd」（固定 locale，结果稳定）
    private static func dayText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd"
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter.string(from: date)
    }
}
