import SwiftUI
import SwiftData
import UIKit
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        NavigationStack {
            Form {
                GarminSection()

                HealthDataSection()

                GoalSection()

                DataManagementSection(
                    modelContext: modelContext
                )

                CloudAPISection()

                Section("LLM 模型设置") {
                    Text("识图功能需选择支持视觉（图片输入）的模型；API Key 与所有配置仅存储在本机，不会上传到任何服务器。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                LLMProviderSection(
                    title: "识图模型",
                    storageKey: LLMProviderConfig.visionStorageKey,
                    keychain: .vision
                )

                LLMProviderSection(
                    title: "建议模型",
                    storageKey: LLMProviderConfig.adviceStorageKey,
                    keychain: .advice
                )
            }
            .navigationTitle("我的")
        }
    }
}

// MARK: - 目标（每日热量缺口目标）

private struct GoalSection: View {
    @AppStorage(CalorieGap.goalStorageKey) private var goalKcal: Double = CalorieGap.defaultGoalKcal
    @AppStorage(NutritionTargetSettings.proteinFactorKey) private var proteinFactor: Double = NutritionTargetSettings.defaultProteinFactor
    @AppStorage(NutritionTargetSettings.fatRatioKey) private var fatRatio: Double = NutritionTargetSettings.defaultFatRatio

    var body: some View {
        Section {
            Stepper(value: $goalKcal, in: 0...2000, step: 50) {
                HStack {
                    Text("每日热量缺口目标")
                    Spacer()
                    Text("\(Int(goalKcal)) 千卡")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            Stepper(value: $proteinFactor, in: 1.2...2.5, step: 0.1) {
                HStack {
                    Text("蛋白系数")
                    Spacer()
                    Text(String(format: "%.1f g/kg", proteinFactor))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            Stepper(value: $fatRatio, in: 0.20...0.35, step: 0.05) {
                HStack {
                    Text("脂肪供能比")
                    Spacer()
                    Text("\(Int((fatRatio * 100).rounded()))%")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        } header: {
            Text("目标")
        } footer: {
            Text("每天希望「消耗 − 摄入」达到的热量差，用于管住嘴页的热量缺口卡。蛋白系数与脂肪供能比用于今日汇总卡的每日营养素目标：热量取近 7 日均消耗减缺口，蛋白按体重×系数，脂肪按供能比折算，碳水由剩余热量自动算出。")
                .font(.footnote)
        }
    }
}

// MARK: - 健康数据（HealthKit 同步状态与操作）

private struct HealthDataSection: View {
    @Environment(\.modelContext) private var modelContext

    @State private var state: HealthAuthorizationState = .notDetermined
    @State private var isSyncing = false
    @State private var syncResult: String?

    var body: some View {
        Section {
            permissionRow

            // 佳明同步引导：固定文案
            Text("数据来自苹果健康。请在佳明 Connect 中开启：头像 → 设置 → 已连接的设备 → 健康（Apple Health）→ 打开共享")
                .font(.footnote)
                .foregroundStyle(.secondary)

            Button {
                Task { await syncNow() }
            } label: {
                HStack {
                    if isSyncing {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text("立即同步")
                }
            }
            .disabled(isSyncing)

            if let syncResult {
                Text(syncResult)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("健康数据")
        } footer: {
            Text("App 变为前台时自动同步最近 7 天数据；也可手动立即同步。")
                .font(.footnote)
        }
        .onAppear {
            Task { await refreshState() }
        }
    }

    @ViewBuilder
    private var permissionRow: some View {
        switch state {
        case .notDetermined:
            HStack {
                Text("HealthKit 权限")
                Spacer()
                Button("去授权") {
                    Task {
                        try? await HealthKitService().requestAuthorization()
                        await refreshState()
                    }
                }
                .font(.footnote)
            }
        case .requested:
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("HealthKit 权限")
                    Spacer()
                    // 中性色：系统不告知读取授权结果，不使用「已授权/被拒绝」这类肯定判断
                    Text("已请求授权")
                        .foregroundStyle(.secondary)
                        .font(.footnote)
                }
                Text("系统不告知读取授权结果。若同步后仍无数据，请到「健康」App → 右上角头像 → 隐私与访问权限 → App → 今天吃什么 检查读取开关。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("打开健康 App") {
                    openHealthApp()
                }
                .font(.footnote)
            }
        }
    }

    /// 优先直接打开「健康」App；失败则回落到本 App 的系统设置页。
    /// 注意：只读 HealthKit 的 App 不会出现在「设置 → 今天吃什么」的权限列表里，
    /// 因此「打开系统设置」只是兜底路径，真正该去的是「健康」App。
    private func openHealthApp() {
        if let healthURL = URL(string: "x-apple-health://"),
           UIApplication.shared.canOpenURL(healthURL) {
            UIApplication.shared.open(healthURL)
        } else if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(settingsURL)
        }
    }

    private func refreshState() async {
        state = await HealthKitService().authorizationState()
    }

    private func syncNow() async {
        isSyncing = true
        syncResult = nil
        defer { isSyncing = false }
        let service = HealthKitService()
        let outcome = await service.syncRecent(days: 7, context: modelContext)
        if outcome.daysWritten > 0 {
            syncResult = "已同步 \(outcome.daysWritten) 天健康数据"
        } else {
            syncResult = "没读到数据，可能未授权，或健康内暂无数据"
        }
        await refreshState()
    }
}

// MARK: - Garmin 账号（登录 / 状态 / 同步）

private struct GarminSection: View {
    @State private var isLoggedIn = false
    @State private var emailInput = ""
    @State private var passwordInput = ""
    @State private var isLoggingIn = false
    @State private var isSyncing = false
    @State private var syncResult: String?
    @State private var alertTitle: String?
    @State private var alertMessage: String?

    private let tokenStore = GarminTokenStore.shared

    private var maskedEmail: String? {
        GarminTokenStore.shared.loadCredentials().map { GarminAccountMasker.mask($0.email) }
    }

    var body: some View {
        Section {
            if isLoggedIn {
                loggedInRows
            } else {
                loginRows
            }
        } header: {
            Text("Garmin 账号")
        } footer: {
            Text("密码仅用于首次登录换取令牌，令牌存本机钥匙串；密码本身存 Keychain 供重新登录使用。")
                .font(.footnote)
        }
        .onAppear { isLoggedIn = tokenStore.loadTokens() != nil }
        .alert(alertTitle ?? "提示", isPresented: .init(
            get: { alertTitle != nil },
            set: { if !$0 { alertTitle = nil; alertMessage = nil } }
        )) {
            Button("好的", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    // MARK: 已登录

    @ViewBuilder
    private var loggedInRows: some View {
        HStack {
            Text("连接状态")
            Spacer()
            if let maskedEmail {
                Text("已连接 \(maskedEmail)")
                    .foregroundStyle(.secondary)
                    .font(.footnote)
            } else {
                Text("已连接")
                    .foregroundStyle(.secondary)
                    .font(.footnote)
            }
        }

        Button {
            Task { await syncNow() }
        } label: {
            HStack {
                if isSyncing {
                    ProgressView()
                        .controlSize(.small)
                }
                Text("立即同步")
            }
        }
        .disabled(isSyncing)

        if let syncResult {
            Text(syncResult)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }

        Button("退出登录", role: .destructive) {
            GarminAuthService(tokenStore: tokenStore).logout()
            tokenStore.deleteCredentials()
            isLoggedIn = false
            emailInput = ""
            syncResult = nil
        }
    }

    // MARK: 未登录

    @ViewBuilder
    private var loginRows: some View {
        Text("登录后可获取 HRV、身体电量、压力、睡眠分期等佳明专有数据")
            .font(.footnote)
            .foregroundStyle(.secondary)

        TextField("账号邮箱", text: $emailInput)
            .keyboardType(.emailAddress)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()

        SecureField("密码", text: $passwordInput)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()

        Button {
            Task { await login() }
        } label: {
            HStack {
                if isLoggingIn {
                    ProgressView()
                        .controlSize(.small)
                }
                Text("登录 Garmin")
            }
        }
        .disabled(isLoggingIn || emailInput.trimmingCharacters(in: .whitespaces).isEmpty || passwordInput.isEmpty)
    }

    // MARK: 动作

    private func login() async {
        let email = emailInput.trimmingCharacters(in: .whitespaces)
        guard !email.isEmpty, !passwordInput.isEmpty else { return }
        isLoggingIn = true
        defer { isLoggingIn = false }
        do {
            _ = try await GarminAuthService(tokenStore: tokenStore).login(email: email, password: passwordInput)
            try? tokenStore.saveCredentials(.init(email: email, password: passwordInput))
            passwordInput = ""
            isLoggedIn = true
            alertTitle = "登录成功"
            alertMessage = "Garmin 账号已连接"
        } catch {
            alertTitle = "登录失败"
            alertMessage = error.localizedDescription
        }
    }

    private func syncNow() async {
        isSyncing = true
        syncResult = nil
        defer { isSyncing = false }
        // 手动同步：忽略防抖、重置熔断计数，HealthKit + Garmin 一起跑
        let outcome = await SyncCoordinator.shared.sync(trigger: .manual)
        switch outcome {
        case .skipped:
            syncResult = "同步被跳过，请稍后重试"
        case .completed(let summary, let error):
            if let error, !error.isEmpty {
                syncResult = "同步失败：\(error)"
            } else {
                syncResult = summary ?? "同步完成"
            }
        }
    }
}

// MARK: - 数据管理（导出 / 导入备份）

private struct DataManagementSection: View {
    let modelContext: ModelContext

    /// 最近一次成功导出的时间戳（0 = 从未导出）
    @AppStorage(BackupService.lastExportStorageKey) private var lastExportTimestamp: Double = 0

    @State private var isExporting = false
    @State private var exportedURL: URL?
    @State private var showImporter = false
    @State private var isImporting = false
    @State private var importReport: ImportReport?
    @State private var errorMessage: String?

    private var lastExportText: String {
        guard lastExportTimestamp > 0 else { return "从未导出" }
        return Date(timeIntervalSince1970: lastExportTimestamp)
            .formatted(date: .abbreviated, time: .shortened)
    }

    var body: some View {
        Section {
            HStack {
                Text("上次导出")
                Spacer()
                Text(lastExportText)
                    .foregroundStyle(.secondary)
                    .font(.footnote)
            }

            Button {
                runExport()
            } label: {
                HStack {
                    if isExporting {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text("导出数据")
                }
            }
            .disabled(isExporting || isImporting)

            if let exportedURL {
                ShareLink(item: exportedURL, preview: SharePreview("今天吃什么-备份")) {
                    Label("分享刚导出的备份文件", systemImage: "square.and.arrow.up")
                }
            }

            Button {
                showImporter = true
            } label: {
                HStack {
                    if isImporting {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text("导入数据")
                }
            }
            .disabled(isExporting || isImporting)
        } header: {
            Text("数据管理")
        } footer: {
            Text("侧载 App 每 7 天需重装，请定期导出备份。备份含餐食/照片/体重/小记/建议，不含模型配置与 API Key。")
                .font(.footnote)
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            handleImportResult(result)
        }
        .alert("导入完成", isPresented: .init(
            get: { importReport != nil },
            set: { if !$0 { importReport = nil } }
        )) {
            Button("好的", role: .cancel) {}
        } message: {
            Text(importReport?.summary ?? "")
        }
        .alert("操作失败", isPresented: .init(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好的", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: 导出

    private func runExport() {
        isExporting = true
        defer { isExporting = false }
        do {
            let url = try BackupService(modelContext: modelContext).export()
            lastExportTimestamp = Date().timeIntervalSince1970
            exportedURL = url
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: 导入

    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            isImporting = true
            defer { isImporting = false }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let report = try BackupService(modelContext: modelContext).importBackup(from: url)
                importReport = report
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - 单个模型配置 Section（识图 / 建议复用）

private struct LLMProviderSection: View {
    let title: String
    let keychain: KeychainStore

    @AppStorage private var configJSON: String
    @State private var manualModelInput = false
    @State private var apiKeyInput = ""
    @State private var hasStoredKey = false
    @State private var isTesting = false
    @State private var testResult: String?

    init(title: String, storageKey: String, keychain: KeychainStore) {
        self.title = title
        self.keychain = keychain
        _configJSON = AppStorage(wrappedValue: LLMProviderConfig.default.asJSON, storageKey)
    }

    /// 桥接 @AppStorage 的 JSON 字符串与 LLMProviderConfig
    private var config: LLMProviderConfig {
        get { LLMProviderConfig(json: configJSON) ?? .default }
        nonmutating set { configJSON = newValue.asJSON }
    }

    // 计算属性不能直接用作 Binding，以下为显式 Binding（set 整体回写保证持久化）
    private var presetBinding: Binding<LLMPreset> {
        Binding(
            get: { config.preset },
            set: { var c = config; c.applyPreset($0); config = c }
        )
    }

    private var baseURLBinding: Binding<String> {
        Binding(
            get: { config.baseURL },
            set: { var c = config; c.baseURL = $0; config = c }
        )
    }

    private var modelIDBinding: Binding<String> {
        Binding(
            get: { config.modelID },
            set: { var c = config; c.modelID = $0; config = c }
        )
    }

    /// 快捷选项列表；当前模型 ID 不在预设中时置顶展示，避免 Picker 显示为空
    private var modelOptions: [String] {
        var options = config.preset.quickModels
        let current = config.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty && !options.contains(current) {
            options.insert(current, at: 0)
        }
        return options
    }

    private var canTest: Bool {
        config.isEndpointConfigured
            && config.isModelConfigured
            && (hasStoredKey || !apiKeyInput.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    var body: some View {
        Section(title) {
            Picker("厂商预设", selection: presetBinding) {
                ForEach(LLMPreset.allCases) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }
            .onChange(of: config.preset) { _, newPreset in
                config.applyPreset(newPreset)
            }

            TextField("BaseURL（https://…）", text: baseURLBinding)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            modelInputRows

            SecureField("API Key", text: $apiKeyInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onChange(of: apiKeyInput) { _, newValue in
                    let trimmed = newValue.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty else { return }
                    if (try? keychain.save(trimmed)) != nil {
                        hasStoredKey = true
                    }
                }

            keyStatusRow

            Button {
                Task { await runTest() }
            } label: {
                HStack {
                    if isTesting {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text("测试连通")
                }
            }
            .disabled(!canTest || isTesting)

            if let testResult {
                Text(testResult)
                    .font(.footnote)
                    .foregroundStyle(testResult.hasPrefix("✅") ? Color.green : Color.red)
            }
        }
        .onAppear {
            hasStoredKey = keychain.hasStoredKey
        }
    }

    /// 模型 ID：预设快捷选项 Picker + 手动输入开关；custom 全手填
    @ViewBuilder
    private var modelInputRows: some View {
        if config.preset != .custom && !config.preset.quickModels.isEmpty {
            Toggle("手动输入模型 ID", isOn: $manualModelInput)
        }

        if config.preset == .custom || manualModelInput {
            TextField("模型 ID（手填）", text: modelIDBinding)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } else {
            Picker("模型 ID", selection: modelIDBinding) {
                ForEach(modelOptions, id: \.self) { model in
                    Text(model).tag(model)
                }
            }
        }
    }

    @ViewBuilder
    private var keyStatusRow: some View {
        HStack {
            Text(hasStoredKey ? "API Key 已存储" : "API Key 未存储")
                .font(.footnote)
                .foregroundStyle(hasStoredKey ? Color.green : Color.secondary)
            Spacer()
            if hasStoredKey {
                Button("清除", role: .destructive) {
                    keychain.delete()
                    hasStoredKey = false
                    apiKeyInput = ""
                }
                .font(.footnote)
            }
        }
    }

    private func runTest() async {
        let key = apiKeyInput.trimmingCharacters(in: .whitespaces)
        let stored = key.isEmpty ? (keychain.load() ?? "") : key

        isTesting = true
        testResult = nil
        defer { isTesting = false }

        guard !stored.isEmpty, config.isEndpointConfigured, config.isModelConfigured else {
            testResult = "❌ 请先填写 BaseURL、模型 ID 和 API Key"
            return
        }

        do {
            let elapsed = try await LLMClient().testConnection(config: config, apiKey: stored)
            testResult = "✅ 连接成功，耗时 \(String(format: "%.1f", elapsed)) 秒"
        } catch {
            testResult = "❌ \(error.localizedDescription)"
        }
    }
}

#Preview {
    SettingsView()
}
