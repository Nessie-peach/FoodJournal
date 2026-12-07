import SwiftUI

/// App 顶部 Tab
enum AppTab: Hashable {
    case home
    case journal
    case stats
    case settings
}

struct ContentView: View {
    // selectedTab 提升于此：备份提醒横幅（今日页）点击可跳转「我的」
    @State private var selectedTab: AppTab = .home
    /// 通知点击路由：点击 23:30 提醒直达小记 tab
    @State private var router = NotificationRouter.shared
    /// 当前业务日锚点（R1）：跨 04:00 或回前台时更新，作为 `HomeView` 的 `.id`，
    /// 强制重建整个今日页，让 `@Query` 用新区间重新 init（只在子视图加 .id 不会重建它的查询）。
    @State private var businessDayAnchor: Date = LogicalDay.businessDay(of: .now)
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $selectedTab) {
            HomeView(selectedTab: $selectedTab, businessDayAnchor: businessDayAnchor)
                .id(businessDayAnchor)
                .tabItem { Label("今日", systemImage: "house.fill") }
                .tag(AppTab.home)
            JournalView(selectedTab: $selectedTab)
                .tabItem { Label("小记", systemImage: "pencil.and.list.clipboard") }
                .tag(AppTab.journal)
            StatsView()
                .tabItem { Label("统计", systemImage: "chart.bar.fill") }
                .tag(AppTab.stats)
            SettingsView()
                .tabItem { Label("我的", systemImage: "person.crop.circle") }
                .tag(AppTab.settings)
        }
        .onChange(of: router.pendingJournalGeneration) { _, pending in
            if pending { selectedTab = .journal }
        }
        .onChange(of: scenePhase) { _, phase in
            // 回前台先对齐一次业务日，避免整夜挂起后仍显示昨天
            if phase == .active { refreshBusinessDayAnchor() }
        }
        .task {
            // 定时等到下一个 04:00 再刷新；循环保证长时间停留前台也能跨日
            while !Task.isCancelled {
                let seconds = BusinessDayClock.secondsUntilNextBoundary(after: .now)
                do {
                    try await Task.sleep(for: .seconds(seconds))
                } catch {
                    return // 任务被取消（视图消失）
                }
                refreshBusinessDayAnchor()
            }
        }
    }

    /// 业务日变化时更新锚点（`.id` 随之变化，今日页整体重建、查询区间刷新）
    private func refreshBusinessDayAnchor() {
        let current = LogicalDay.businessDay(of: .now)
        if current != businessDayAnchor {
            businessDayAnchor = current
        }
    }
}

#Preview {
    ContentView()
}
