import SwiftUI
import SwiftData
import UserNotifications

/// 小记页：当日小记编辑器（自动保存）+ AI 建议（channel = journal）+ 历史建议 + 23:30 提醒
struct JournalView: View {
    @Environment(\.modelContext) private var modelContext
    /// 空态「去设置」跳转「我的」tab（复用 selectedTab 机制）
    @Binding var selectedTab: AppTab

    /// 建议模型配置（@AppStorage JSON，与「我的-建议模型」共享）
    @AppStorage(LLMProviderConfig.adviceStorageKey) private var adviceConfigJSON = "{}"

    // MARK: 小记编辑
    @State private var journalText = ""
    /// 最近一次落库的文本（避免加载时与空文本触发无意义保存）
    @State private var lastSavedText = ""
    @State private var savedAt: Date?
    @State private var autosaveTask: Task<Void, Never>?
    /// 编辑器所属业务日锚点（R1）：保存一律写到这个业务日，不因跨 04:00 而漂移到新一天
    @State private var editorBusinessDayAnchor = LogicalDay.businessDay(of: .now)
    /// 跨日后仍有未保存修改时的提示（不静默写进新一天）
    @State private var crossDayNotice: String?
    /// 小记读写错误文案（保存失败不能假装成功）
    @State private var journalError: String?
    @FocusState private var editorFocused: Bool
    @Environment(\.scenePhase) private var scenePhase

    // MARK: AI 建议
    @State private var cachedAdvice: DailyAdvice?
    @State private var isGenerating = false
    @State private var generationTask: Task<Void, Never>?
    @State private var errorMessage: String?

    // MARK: 历史建议
    @State private var historyAdvice: [DailyAdvice] = []
    @State private var expandedAdviceIDs: Set<UUID> = []

    // MARK: 通知
    @State private var notifStatus: UNAuthorizationStatus = .notDetermined

    /// 通知路由（点击 23:30 提醒自动生成建议 / 次日补生成横幅）
    @State private var router = NotificationRouter.shared

    private var isAdviceConfigured: Bool {
        let config = LLMProviderConfig(json: adviceConfigJSON) ?? .default
        return config.isEndpointConfigured && config.isModelConfigured && KeychainStore.advice.hasStoredKey
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if let message = router.catchupMessage {
                        catchupBanner(message)
                    }
                    if let notice = crossDayNotice {
                        crossDayBanner(notice)
                    }
                    editorCard
                    adviceCard
                    historySection
                    notificationSection
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
            }
            .navigationTitle("小记")
            .onAppear {
                loadToday()
                loadCachedAdvice()
                loadHistory()
                refreshNotificationStatus()
                consumePendingGeneration()
            }
            .onDisappear {
                // 失焦/离开页面兜底保存
                autosaveTask?.cancel()
                saveJournal()
            }
            .onChange(of: router.pendingJournalGeneration) { _, pending in
                guard pending else { return }
                consumePendingGeneration()
            }
            .onChange(of: scenePhase) { _, phase in
                // 回前台校验业务日（R1）
                if phase == .active { checkBusinessDayRollover() }
            }
            .task {
                // 定时等到下一个 04:00 后校验一次，长时间停留前台也能感知跨日
                while !Task.isCancelled {
                    let seconds = BusinessDayClock.secondsUntilNextBoundary(after: .now)
                    do {
                        try await Task.sleep(for: .seconds(seconds))
                    } catch {
                        return
                    }
                    checkBusinessDayRollover()
                }
            }
        }
    }

    // MARK: - 待生成标记（通知直达）

    private func consumePendingGeneration() {
        guard router.pendingJournalGeneration else { return }
        router.pendingJournalGeneration = false
        generateAdvice()
    }

    // MARK: - 补生成横幅

    private func catchupBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .foregroundStyle(.purple)
            Text(message)
                .font(.subheadline)
            Spacer()
            Button {
                router.catchupMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 16)
    }

    // MARK: - 小记编辑器

    private var editorCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("今日小记")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let savedAt {
                    Text("已保存 \(HealthCardFormat.clockText(savedAt))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Button {
                    saveJournal()
                } label: {
                    Label("保存", systemImage: "square.and.arrow.down")
                        .font(.subheadline)
                }
                .buttonStyle(.bordered)
                .disabled(journalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          && lastSavedText.isEmpty)
            }

            ZStack(alignment: .topLeading) {
                TextEditor(text: $journalText)
                    .focused($editorFocused)
                    .frame(minHeight: 140)
                    .scrollContentBackground(.hidden)
                if journalText.isEmpty {
                    Text("记录今天的运动、工作、心情…")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 8)
                        .padding(.leading, 4)
                        .allowsHitTesting(false)
                }
            }
            .padding(8)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
            .onChange(of: journalText) { _, newValue in
                guard newValue != lastSavedText else { return }
                scheduleAutosave()
            }
            .onChange(of: editorFocused) { _, focused in
                // 失焦即保存（含取消未触发的延迟任务）
                if !focused { saveJournal() }
            }

            if let journalError {
                Text(journalError)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 16)
    }

    /// 输入停止 1 秒后自动保存
    private func scheduleAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            saveJournal()
        }
    }

    /// upsert 当日小记（一个业务日一篇）；无内容且无既有记录时跳过。
    /// 保存归属固定为**编辑器业务日锚点**（R1）：跨 04:00 后不会把昨天的草稿写进新一天。
    /// - Returns: 是否已成功落库（或本来无需保存）。失败时返回 false 并保留 `journalError`，
    ///   调用方据此决定能否安全地 `loadToday()`（B3）。
    @discardableResult
    private func saveJournal() -> Bool {
        autosaveTask?.cancel()
        let text = journalText
        guard text != lastSavedText else { return true }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && lastSavedText.isEmpty {
            return true
        }
        do {
            _ = try JournalRepository(context: modelContext)
                .save(text: text, forBusinessDay: editorBusinessDayAnchor)
            lastSavedText = text
            savedAt = .now
            journalError = nil
            return true
        } catch {
            // 保存失败不打断输入，但必须显式提示（不静默假装已保存）
            journalError = "小记保存失败：\(error.localizedDescription)"
            return false
        }
    }

    private func loadToday() {
        let anchor = LogicalDay.businessDay(of: .now)
        editorBusinessDayAnchor = anchor
        do {
            let journal = try JournalRepository(context: modelContext)
                .journal(forBusinessDay: anchor)
            journalText = journal?.text ?? ""
            lastSavedText = journalText
            journalError = nil
        } catch {
            journalText = ""
            lastSavedText = ""
            journalError = "小记读取失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 业务日切换（R1）

    /// 校验当前业务日是否已变化：无未保存修改时直接重载新一天；
    /// 有未保存修改时保留编辑内容并提示「仍保存到前一天」，由用户显式切换。
    private func checkBusinessDayRollover() {
        let current = LogicalDay.businessDay(of: .now)
        guard current != editorBusinessDayAnchor else { return }
        if journalText == lastSavedText {
            crossDayNotice = nil
            loadToday()
        } else {
            crossDayNotice = "已跨日，当前未保存的内容仍会保存到 \(Self.dayText(editorBusinessDayAnchor))"
        }
    }

    /// 跨日提示条：可一键保存到旧业务日并切到新一天
    private func crossDayBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "moon.stars")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
            Spacer()
            Button("保存并切换到新一天") {
                saveAndSwitchToNewDay()
            }
            .font(.caption)
        }
        .padding(12)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 16)
    }

    /// 跨日「保存并切换到新一天」：保存成功才清提示并重载新一天。
    /// 失败时草稿与提示原样保留、`journalError` 保留，且**禁止** `loadToday()`——
    /// 重载会用库内旧文本覆盖 `journalText` 并清空错误条目（B3 丢稿根因）。
    private func saveAndSwitchToNewDay() {
        let succeeded = saveJournal()
        let outcome = JournalCrossDaySave.outcome(
            journalText: journalText,
            lastSavedText: lastSavedText,
            journalError: journalError,
            crossDayNotice: crossDayNotice,
            saveSucceeded: succeeded
        )
        journalText = outcome.journalText
        lastSavedText = outcome.lastSavedText
        journalError = outcome.journalError
        crossDayNotice = outcome.crossDayNotice
        if outcome.reloadDay { loadToday() }
    }

    private static func dayText(_ anchor: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日"
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter.string(from: anchor)
    }

    // MARK: - AI 建议卡

    private var adviceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .foregroundStyle(.purple)
                Text("AI 健康建议")
                    .font(.subheadline.weight(.semibold))
            }

            if isGenerating {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("正在结合今日小记与数据生成建议…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("取消", role: .cancel) {
                        generationTask?.cancel()
                        isGenerating = false
                    }
                    .font(.subheadline)
                }
            } else if !isAdviceConfigured {
                Text("建议模型未配置，请先到「我的」填写模型与 API Key")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    selectedTab = .settings
                } label: {
                    Label("去配置", systemImage: "gearshape")
                }
                .buttonStyle(.borderedProminent)
            } else if let advice = cachedAdvice {
                adviceContent(advice, showRegenerate: true)
            } else {
                Text("结合今日小记与饮食、健康数据，生成专属于今天的建议")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    generateAdvice()
                } label: {
                    Label("生成今日建议", systemImage: "sparkles")
                }
                .buttonStyle(.borderedProminent)
            }

            if let errorMessage, !isGenerating {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 16)
    }

    /// 建议全文：四个小标题加粗分段 + 生成时间 + 可选重新生成
    private func adviceContent(_ advice: DailyAdvice, showRegenerate: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            let sections = AdviceService.parseSections(from: advice.content)
            ForEach(sections.indices, id: \.self) { index in
                let section = sections[index]
                VStack(alignment: .leading, spacing: 4) {
                    if !section.title.isEmpty {
                        Text(section.title)
                            .font(.subheadline.weight(.bold))
                    }
                    Text(section.body)
                        .font(.subheadline)
                        .foregroundStyle(section.title.isEmpty ? .primary : .secondary)
                }
            }

            HStack {
                Text("生成于 \(HealthCardFormat.clockText(advice.generatedAt))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                if showRegenerate {
                    Button {
                        generateAdvice()
                    } label: {
                        Label("重新生成", systemImage: "arrow.clockwise")
                            .font(.subheadline)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private func loadCachedAdvice() {
        // 建议归属业务日（凌晨 04:00 前算前一业务日）
        cachedAdvice = try? AdviceRepository(context: modelContext)
            .advice(for: LogicalDay.businessDay(of: .now), channel: DailyAdvice.Channel.journal)
    }

    private func generateAdvice() {
        guard !isGenerating else { return }
        let config = LLMProviderConfig(json: adviceConfigJSON) ?? .default
        guard config.isEndpointConfigured, config.isModelConfigured,
              let apiKey = KeychainStore.advice.load() else { return }

        errorMessage = nil
        isGenerating = true
        let context = modelContext
        let text = journalText
        let adviceDay = LogicalDay.businessDay(of: .now)
        generationTask = Task {
            do {
                let content = try await AdviceService().generateAdvice(
                    businessDay: adviceDay,
                    context: context,
                    config: config,
                    apiKey: apiKey,
                    channel: DailyAdvice.Channel.journal,
                    journalText: text
                )
                guard !Task.isCancelled else { return }
                let saved = try AdviceRepository(context: context).upsert(
                    date: adviceDay,
                    channel: DailyAdvice.Channel.journal,
                    content: content,
                    modelTag: config.modelID
                )
                cachedAdvice = saved
                loadHistory()
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled {
                    errorMessage = error.localizedDescription
                }
            }
            isGenerating = false
        }
    }

    // MARK: - 历史建议

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("历史建议")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)

            if historyAdvice.isEmpty {
                Text("近 30 天暂无历史建议")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(historyAdvice) { advice in
                    historyRow(advice)
                }
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 16)
    }

    private func historyRow(_ advice: DailyAdvice) -> some View {
        let isExpanded = expandedAdviceIDs.contains(advice.id)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                if isExpanded {
                    expandedAdviceIDs.remove(advice.id)
                } else {
                    expandedAdviceIDs.insert(advice.id)
                }
            } label: {
                HStack {
                    Text(Self.dayTitle(advice.date))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                adviceContent(advice, showRegenerate: false)
            } else {
                Text(String(advice.content.prefix(60)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }

    /// 近 30 个业务日的 journal 渠道建议按业务日去重（每个业务日取最新一条），倒序；
    /// 取数窗口按业务日锚点换算（[锚点日 04:00, 次日 04:00) 半开），当前业务日已在顶部展示，不重复
    private func loadHistory() {
        let calendar = Calendar.current
        let todayBusinessDay = LogicalDay.businessDay(of: .now)
        guard let fromAnchor = calendar.date(byAdding: .day, value: -30, to: todayBusinessDay),
              let endAnchor = calendar.date(byAdding: .day, value: 1, to: todayBusinessDay) else { return }
        let all = (try? AdviceRepository(context: modelContext)
            .fetch(businessDaysFrom: fromAnchor, to: endAnchor)) ?? []
        var seenDays: Set<Date> = []
        var latestPerDay: [DailyAdvice] = []
        for advice in all.sorted(by: { $0.generatedAt > $1.generatedAt })
        where advice.channel == DailyAdvice.Channel.journal {
            // 建议按业务日锚点（00:00）落库，直接取其日历日即业务日，不可再过 businessDay(of:)
            //（锚点 hour < 4 会被二次减一天）
            let day = calendar.startOfDay(for: advice.date)
            if seenDays.insert(day).inserted {
                latestPerDay.append(advice)
            }
        }
        historyAdvice = latestPerDay.filter { calendar.startOfDay(for: $0.date) != todayBusinessDay }
    }

    /// 日期 →「MM月dd日」（固定 locale，结果稳定）
    private static func dayTitle(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM月dd日"
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter.string(from: date)
    }

    // MARK: - 通知权限区

    private var notificationSection: some View {
        Group {
            switch notifStatus {
            case .notDetermined:
                HStack(spacing: 8) {
                    Image(systemName: "bell.badge")
                        .foregroundStyle(.orange)
                    Text("开启提醒，每天 23:30 记录小记并生成建议")
                        .font(.subheadline)
                    Spacer()
                    Button("开启") {
                        enableReminder()
                    }
                    .buttonStyle(.borderedProminent)
                    .font(.subheadline)
                }
                .frameCardStyle()
            case .denied:
                HStack(spacing: 8) {
                    Image(systemName: "bell.slash")
                        .foregroundStyle(.secondary)
                    Text("通知已关闭，去系统设置开启后可每天 23:30 提醒")
                        .font(.subheadline)
                    Spacer()
                    Button("去设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.bordered)
                    .font(.subheadline)
                }
                .frameCardStyle()
            default:
                EmptyView()
            }
        }
    }

    private func enableReminder() {
        Task {
            let granted = await NotificationService.requestAuthorizationIfNeeded()
            if granted {
                await NotificationService.scheduleDailyReminder()
            }
            await MainActor.run { refreshNotificationStatus() }
        }
    }

    private func refreshNotificationStatus() {
        Task { @MainActor in
            notifStatus = await NotificationService.authorizationStatus()
        }
    }
}

// MARK: - 跨日保存状态迁移（可单测）

/// 跨日「保存并切换到新一天」的状态迁移。
/// 抽成纯函数是因为 SwiftUI View 的 `@State` 无法直接单测，而这里正是 B3 的丢稿点：
/// 旧实现先 `saveJournal()`（失败只设错误）再无条件 `loadToday()`，用库内旧文本覆盖草稿。
enum JournalCrossDaySave {
    struct Outcome: Equatable {
        var journalText: String
        var lastSavedText: String
        var journalError: String?
        var crossDayNotice: String?
        var reloadDay: Bool
    }

    /// - Parameter saveSucceeded: `JournalView.saveJournal()` 的返回值。
    /// - 成功：清空跨日提示与错误，允许重载新一天。
    /// - 失败：草稿 / 已保存基线 / 跨日提示全部原样保留，错误保留（缺失则补通用文案），
    ///   且 `reloadDay == false`。
    static func outcome(
        journalText: String,
        lastSavedText: String,
        journalError: String?,
        crossDayNotice: String?,
        saveSucceeded: Bool
    ) -> Outcome {
        guard saveSucceeded else {
            return Outcome(
                journalText: journalText,
                lastSavedText: lastSavedText,
                journalError: journalError ?? "小记保存失败",
                crossDayNotice: crossDayNotice,
                reloadDay: false
            )
        }
        return Outcome(
            journalText: journalText,
            lastSavedText: journalText,
            journalError: nil,
            crossDayNotice: nil,
            reloadDay: true
        )
    }
}

// MARK: - 小工具

private extension View {
    /// 提示条统一样式
    func frameCardStyle() -> some View {
        self
            .padding(12)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 16)
    }
}

#Preview {
    JournalView(selectedTab: .constant(.home))
        .modelContainer(for: [Meal.self, FoodItem.self, WeightRecord.self, DailyJournal.self, DailyAdvice.self, DailyHealthSnapshot.self], inMemory: true)
}
