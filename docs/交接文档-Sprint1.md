# Sprint 1 交接文档：本地数据契约、CloudOutbox 与数据质量修复

> 交接对象：coding subagent
> 子代理模型：`deepseek/deepseek-flash`，effort = `max`（用户原指定 `deepseek/deepseek-v4.1-flash-1017` 未在本机配置；已确认改用当前 flash 别名）
> 环境修正：本机 `brew` 目录不可写，XcodeGen 已下载到 `$TMPDIR/xcodegen/xcodegen/bin/xcodegen`；生成工程请用该绝对路径，不要 `brew install`。

## 0. 验收结果（2026-10-28）

**Sprint 1 已完成并通过完整测试**：

- `xcodebuild test`：**331 单元测试 + 1 UI 测试全部通过**，`TEST SUCCEEDED`（iPhone 17 / iOS 27 模拟器）。交接时点为 292 tests；已随 R1 双重换算与 B-extra 修复更新为当前真值。
- 已实现：CloudDTO、CloudOutbox/Store、Repository 入队、R1/R3/R4/R7/R10/R11/R17/R18（体积上限）/R26/R34、CloudAPIConfig/Client、CloudSyncCoordinator/StatusStore、CloudAPISection；新增 DTO/Outbox/Client/Coordinator 测试。
- 工作区代码在交接时**未提交 git**；现已提交到本地分支 `fix/today-entry-and-api`（未推送）。
- 延后项（不阻塞 Sprint 2A）：R2（统计日期选择器归零）、R18 的 externalStorage/文件存储、R24 Garmin token 刷新串行化。**R31 / B-extra 已于后续提交 `b0c118f` 完成**（保存失败不 dismiss + 错误条 + 日志，含单测），完整手工 UI 验证仍待真机。
- 已知环境：本机 `xcodegen` 用用户临时目录版本；`brew` 不可写。iOS 测试命令见第 7 节。

> 以下为 Sprint 1 历史接手记录，保留供追溯；其中提到的编译错误与 4 个失败均已修复。

## 0.1 历史接手记录

前一个子代理在 73/80 步失败，工作区已有以下改动，不要重做：

- 已新增：`FoodJournal/Services/CloudSync/CloudDTO.swift`、`CloudOutboxStore.swift`、`FoodJournal/Models/CloudOutbox.swift`、`FoodJournal/Utilities/BusinessDayClock.swift`。
- 已新增测试：`FoodJournalTests/CloudDTOTests.swift`、`CloudOutboxTests.swift`。
- 已修改：`ContentView`（业务日锚点 + `.id`）、`HomeView`/`ExerciseView`/`JournalView`（R1/R4）、`DailyHealthSnapshot`（`hasHealthKitData`/`GarminExtraMetrics`/`garminExtraJSON`）、`HealthSnapshotRepository`（R10/R11/R34 + outbox）、`HealthKitService`（R26）、`GarminDataClient`/`GarminSyncService`（R3）、`BackupService`（R7）、`NutritionTargets`/`StatsAggregation`/`TrendPreview`（R4）、`TestSupport`/`FoodJournalApp`（CloudOutbox 容器）。
- 已知编译错误：`FoodJournal/Views/Home/HomeView.swift:187-188` 报 `cannot find 'businessDayAnchor' in scope`。原因是 `businessDayAnchor` 只作为 init 参数，没有存成 `private let businessDayAnchor: Date`。先修这个。
- 尚未创建：`CloudAPIConfig.swift`、`CloudAPIClient.swift`、`CloudSyncCoordinator.swift`、`CloudSyncStatusStore.swift`、`CloudAPISection.swift`、`CloudAPIClientTests.swift`、`CloudSyncCoordinatorTests.swift`。
- 前一次 `xcodebuild test` 在 HomeView 编译错误处失败，因此后续测试尚未执行；不要假设测试通过。
- 工程文件已用 XcodeGen 重新生成；新增文件需再次 `"$TMPDIR/xcodegen/xcodegen/bin/xcodegen" generate`。
- 最新测试结果（2026-10-28）：**仅剩 4 个失败**，其余测试通过：
  1. `CloudSyncCoordinatorTests.testUploadPendingPushesMealDTOAndClearsOutbox`：测试期望 `clientUpdatedAt == now(13:00)`，但 outbox 实际入队时间是真实当前时间；`CloudSyncCoordinator.buildBatch` 已正确使用 `row.enqueuedAt`。**改测试**：用 outbox 行的 `enqueuedAt` 断言，或让测试以固定时间入队；不要改回 `Date.now`。
  2. `CloudSyncCoordinatorTests.testErrorMessagesDoNotLeakCredentials`：`errorMessage(URLError(.timedOut))` 返回了 `请求超时：请求超时，请稍后重试`。**改实现**：URLError 分支返回 `mapURLError(urlError).message`（不带 code 前缀）；CloudAPIError 分支保持现有脱敏文案。
  3. `HRVSourceLabelTests.testRepositoryPersistsAndSwitchesHRVSource`：旧断言期望 Garmin upsert 把 `hrvSource` 改成 `garmin-hrv`。**新语义（R11）**：`hrvSource` 只描述 `hrvMS`（Apple SDNN），Garmin HRV 用 `hrvLastNightAvg`/DTO `hrvMetric=RMSSD`；Garmin upsert 后 `hrvSource` 应保持 `apple-sdnn`，`hrvLastNightAvg==36`。改测试/重命名。
  4. `HRVSourceLabelTests.testUpsertNilSourceDoesNotWipeExistingLabel`：同上，Garmin-only 快照的 `hrvSource` 应为 `nil`；HealthKit 无 HRV 的 upsert 不应写入/恢复 Garmin 口径。按新语义重写该测试。
> 仓库：`<repo-root>`
> 基线：`main` @ `05c896c`
> 本会话只做规划与设计；你负责编码。不要修改 `docs/`，不要提交 git。
> 关联文档：`docs/架构解析.md`（现状/风险 R1–R36）、`docs/下一阶段工作计划.md`（整体路线）

---

## 1. 任务边界

### 1.1 本 Sprint 要完成

1. **Cloud DTO 契约**：与 SwiftData `@Model` 解耦的 Codable/Sendable DTO，覆盖餐食、菜品、照片元数据、体重、小记、建议、健康快照、运动、push 请求/响应、错误。
2. **CloudOutbox**：本地待上传变更队列；Repository 写入/删除后入队；支持合并、重试、幂等批次。
3. **数据质量修复**：修掉会把错误数据带上云端的 R1/R3/R4/R7/R10/R11/R17/R18/R24/R26/R31/R34（定义见第 5 节）。
4. **CloudAPIClient 骨架**：设备注册、push、照片上传、health 检查；Bearer、超时、错误映射；不要求真实 Cloudflare Worker。
5. **CloudSyncCoordinator + CloudSyncStatusStore + CloudAPISection 骨架**：手动上传、进度、错误、开关、设备 key 前缀；测试用 mock，不发真实网络。
6. **测试**：新增 DTO/outbox/client/coordinator 测试；现有测试不回归。
7. **构建**：`xcodegen generate` + `xcodebuild test` 通过（或明确记录环境阻塞）。

### 1.2 本 Sprint 不做

- 不创建/部署 Cloudflare Worker；不写 `server/`；不调用真实 API。
- 不实现用户登录/AuthProvider 具体 provider。
- 不实现只读 client key 的服务端逻辑（DTO/接口预留即可）。
- 不实现照片 R2 上传（客户端接口与 mock 可以预留）。
- 不做 LLM 重构、Garmin 登录流程重写、UI 大改版。
- 不提交 git；不修改 `docs/`、`README.md`、`project.yml`（除非 XcodeGen 必须）。
- 不引入第三方 Swift 依赖。

### 1.3 完成定义（DoD）

- 新增/修改文件能编译；`xcodebuild test` 通过（至少新增测试 + 现有测试）。
- `CloudOutbox` 与 Repository 入队有测试，删除/重试/合并行为明确。
- Garmin 全失败不会写空快照；Garmin-only 快照不会被当作有效 HealthKit 数据。
- 健康快照日期归一化；HRV 来源不混用；备份保留 `channel`。
- `CloudAPIClient` 的 401/403/429/5xx/超时/解码错误有测试；错误不含 token。
- `CloudSyncCoordinator` 用 mock 客户端跑通“取 outbox → 组 DTO → push → 删除 outbox / 失败重试”。
- 代码中无真实 API Key、设备 key、注册令牌；无 `print` 敏感内容。
- 最终报告列出：修改文件、测试命令/结果、已知问题、下一步建议。

---

## 2. 必读顺序

1. `README.md`：构建、测试、公开仓库约定。
2. `docs/架构解析.md`：分层、Models、Repositories、业务日、R1–R36。
3. `docs/下一阶段工作计划.md`：云端 API 总方案、Sprint 1/2 拆解。
4. 本文件：具体实现规格。

关键现有文件：

```text
FoodJournal/
├── FoodJournalApp.swift
├── Models/{Meal,FoodItem,WeightRecord,DailyJournal,DailyAdvice,DailyHealthSnapshot}.swift
├── Repositories/{Meal,Weight,Journal,Advice,HealthSnapshot}Repository.swift
├── Services/
│   ├── HealthKitService.swift
│   ├── Garmin/{GarminDataClient,GarminSyncService,GarminAuthService,GarminTokenStore}.swift
│   ├── BackupService.swift
│   ├── SyncCoordinator.swift
│   └── LLM/KeychainStore.swift
├── Utilities/{LogicalDay,MealType,ImageCompression,NumberParsing}.swift
├── Views/Home/{HomeView,ExerciseView,MealEditView}.swift
├── Views/Journal/JournalView.swift
├── Views/Stats/StatsView.swift
└── Views/Settings/SettingsView.swift
```

---

## 3. 代码风格与约束

- Swift 6，iOS 26，SwiftUI + SwiftData；保持现有 `@MainActor`/Repository/纯函数风格。
- 新增纯逻辑优先放 `Utilities/` 或 `Services/CloudSync/`，可单测；不要在 View 里堆网络/日期逻辑。
- 新代码避免 `try?` 吞错；关键路径返回 `Result`/`throws`，UI 显示错误。
- 日期：业务日用 `LogicalDay`；健康快照自然日用 `Calendar.startOfDay`；不要引入第二套口径。
- 金额/营养：沿用 `Double`；缺失用 `nil`，不要用 0 冒充缺失。
- 测试：新增 `FoodJournalTests/Cloud*Tests.swift`；现有 `TestSupport.makeContainer()` 要注册新模型。
- 公开仓库：不写任何 token/key/账号/UDID；日志只打印 key 前缀（如 `fjdev_ab12…`）。
- 不提交 git；完成后把 diff 留给会话审查。

---

## 4. 新增/修改文件清单

### 4.1 新增

```text
FoodJournal/Models/CloudOutbox.swift
FoodJournal/Services/CloudSync/CloudDTO.swift
FoodJournal/Services/CloudSync/CloudAPIConfig.swift
FoodJournal/Services/CloudSync/CloudAPIClient.swift
FoodJournal/Services/CloudSync/CloudOutboxStore.swift
FoodJournal/Services/CloudSync/CloudSyncCoordinator.swift
FoodJournal/Services/CloudSync/CloudSyncStatusStore.swift
FoodJournal/Views/Settings/CloudAPISection.swift
FoodJournal/Utilities/BusinessDayClock.swift              # R1 可测辅助
FoodJournalTests/CloudDTOTests.swift
FoodJournalTests/CloudOutboxTests.swift
FoodJournalTests/CloudAPIClientTests.swift
FoodJournalTests/CloudSyncCoordinatorTests.swift
```

### 4.2 修改

```text
FoodJournal/FoodJournalApp.swift                 # 容器注册 CloudOutbox；scenePhase 刷新/触发
FoodJournal/Models/DailyHealthSnapshot.swift     # hasHealthKitData / Garmin extra JSON
FoodJournal/Repositories/MealRepository.swift    # 入队
FoodJournal/Repositories/WeightRepository.swift  # 入队
FoodJournal/Repositories/JournalRepository.swift # 入队
FoodJournal/Repositories/AdviceRepository.swift  # 入队
FoodJournal/Repositories/HealthSnapshotRepository.swift # 日期归一化 / Garmin extra / 入队
FoodJournal/Services/HealthKitService.swift      # 日期 / 睡眠合并 / 入队由 Repository 负责
FoodJournal/Services/Garmin/GarminDataClient.swift   # hasAnyValue / 错误
FoodJournal/Services/Garmin/GarminSyncService.swift  # 失败语义 / 重登
FoodJournal/Services/Garmin/GarminAuthService.swift  # 可选：刷新串行化
FoodJournal/Services/BackupService.swift         # AdviceBackup.channel
FoodJournal/Views/Home/HomeView.swift            # R1/R4
FoodJournal/Views/Home/ExerciseView.swift        # R1/R4
FoodJournal/Views/Home/MealEditView.swift        # R31 保存失败
FoodJournal/Views/Journal/JournalView.swift      # R1 保存归属
FoodJournal/Views/Stats/StatsView.swift          # R2 可选 / R4
FoodJournal/Views/Settings/SettingsView.swift    # 挂载 CloudAPISection
FoodJournalTests/TestSupport.swift               # 注册 CloudOutbox
```

> 若某文件不在你的写入范围，先停下并报告，不要绕过。

---

## 5. 实现规格

### 5.1 `CloudDTO.swift`

#### 5.1.1 基础类型

```swift
struct CloudEnvelope<Payload: Codable & Sendable>: Codable, Sendable {
    let schemaVersion: Int
    let generatedAt: Date
    let timeZone: String
    let businessDayBoundaryHour: Int
    let data: Payload
}
```

- `schemaVersion = 1`；`businessDayBoundaryHour = LogicalDay.boundaryHour`。
- JSON 日期用 ISO8601（含时区偏移）；统一 `JSONEncoder/Decoder` 配置，避免每个调用方各自设置。
- `timeZone` 用 `TimeZone.current.identifier`。
- 所有 DTO `Codable, Equatable, Sendable`（照片/健康数据都要跨 actor）。

#### 5.1.2 DTO 清单

| 类型 | 字段（至少） |
|---|---|
| `MealDTO` | `id: UUID`、`occurredAt: Date`、`businessDay: String`、`mealType: String`、`name: String`、`items: [FoodItemDTO]`、`photos: [PhotoDTO]`、`clientUpdatedAt: Date` |
| `FoodItemDTO` | `id: UUID`、`name`、`calories`、`protein`、`carbs`、`fat`、`source: String?` |
| `PhotoDTO` | `index: Int`、`contentType: String`、`sizeBytes: Int`、`sha256: String`（本地可先传空/计算后填） |
| `WeightDTO` | `id`、`occurredAt`、`weightKg`、`clientUpdatedAt` |
| `JournalDTO` | `id`、`businessDay`、`date`、`text`、`clientUpdatedAt` |
| `AdviceDTO` | `id`、`businessDay`、`date`、`content`、`generatedAt`、`modelTag`、`channel`、`clientUpdatedAt` |
| `HealthSnapshotDTO` | `id`、`date`、`healthKit: HealthKitMetricsDTO?`、`garmin: GarminMetricsDTO?`、`workouts: [WorkoutDTO]`、`syncedAt`、`clientUpdatedAt` |
| `HealthKitMetricsDTO` | `activeKcal`、`restingKcal`、`sleepMinutes`、`sleepStart`、`sleepEnd`、`avgHR`、`hrvMS`、`hrvSource`；全部 `Optional`，缺失 `nil` |
| `GarminMetricsDTO` | `hrvLastNightAvg`、`hrvWeeklyAvg`、`hrvBaselineLow/High`、`hrvMetric = "RMSSD"`、`bodyBatteryCurrent`、`stressAvg`、`deepSleepMin`、`remSleepMin`、`sleepScore`、`steps`、`activeKcal`、`restingKcal`、`sleepTotalMin`、`lightSleepMin`、`avgSleepStress`、`stressMax`、`bodyBatteryCharged/Drained`、`hrvStatus`、`restingHeartRate`；全部 `Optional` |
| `WorkoutDTO` | `id: String`、`uuid`、`activityType`、`durationMinutes`、`energyKcal: Double?`、`startAt` |
| `SyncPushRequest` | `batchId: UUID`、`sentAt`、`schemaVersion`、`changes: SyncChanges` |
| `SyncChanges` | `meals`、`weights`、`journals`、`advices`、`healthSnapshots`、`workouts`、`deletions` |
| `SyncPushResponse` | `batchId`、`accepted`（各表计数）、`skipped`、`conflicts`、`serverTime` |
| `DeviceRegistration` | `deviceId`、`accountId`、`apiKey`、`apiKeyPrefix` |
| `CloudHealth` | `status`、`schemaVersion`、`serverTime`、`minAppVersion` |
| `CloudAPIError` | `code`、`message`、`requestId`、`statusCode` |

#### 5.1.3 映射规则

- `businessDay` 用 `LogicalDay.businessDay(of:)` 转换 `yyyy-MM-dd`（固定 `Calendar.current`/locale）。
- `Meal.items` 顺序与 `position` 保持一致（按 UUID 或原数组顺序）；照片首图 index 0。
- `DailyHealthSnapshot` → `HealthKitMetricsDTO`/`GarminMetricsDTO`：
  - HealthKit 字段无数据 → `nil`；`activeKcal=0` 且 `restingKcal=0` 且 `sleepMinutes=0` 且 `avgHR=0` 且 `hrvMS=nil` 时，`healthKit = nil`。
  - Garmin 字段全空 → `garmin = nil`。
  - `hrvSource` 只属于 HealthKit；Garmin 用 `hrvMetric = "RMSSD"`。
- `WorkoutRecord` 从 `workoutsJSON` 解码（ISO8601），再映射 `WorkoutDTO`。
- `PhotoDTO.sha256`：Sprint 1 可先计算 `Data` 的 SHA-256（CryptoKit）；若实现成本高，可先留空并在 coordinator 上传前补；但必须为后续 R2 去重留字段。
- DTO 不包含任何凭据、Key、Garmin 密码/token、LLM 配置。

### 5.2 `CloudOutbox.swift` + `CloudOutboxStore.swift`

```swift
@Model
final class CloudOutbox {
    @Attribute(.unique) var id: UUID
    var entityType: String      // meal / weight / journal / advice / healthSnapshot / workout
    var entityID: String        // UUID.uuidString；Workout 用 uuid
    var operation: String       // upsert / delete
    var enqueuedAt: Date
    var attempts: Int
    var nextAttemptAt: Date?
    var lastError: String?
}
```

`CloudOutboxStore`（`@MainActor`，持有 `ModelContext`）：

- `enqueue(entityType:entityID:operation:)`：同 `(entityType, entityID)` 已有未完成行时合并（delete 优先/最新 operation），否则插入。
- `nextBatch(limit: Int, now: Date)`：`nextAttemptAt == nil || nextAttemptAt <= now`，按 `enqueuedAt` 排序。
- `markCompleted(_ ids: [UUID])`：删除行并 save。
- `markFailed(_ id: UUID, error: String, nextAttemptAt: Date)`：`attempts += 1`，写 `lastError`/`nextAttemptAt`，save。
- `pendingCount()`：未完成数量。
- 入队与业务写入同一次 `context.save()`，避免丢 outbox；若 Repository 已经 save，再入队并单独 save 也可，但要测试。

### 5.3 Repository 入队

| Repository | 入队时机 |
|---|---|
| `MealRepository.insert` | insert 后 enqueue meal upsert |
| `MealRepository.update` | save 后 enqueue meal upsert |
| `MealRepository.delete` | enqueue meal delete，再 delete，最后 save |
| `WeightRepository.insert/delete` | 同上 |
| `JournalRepository.save/delete` | 同上；`save` 的 entityID 用 journal.id |
| `AdviceRepository.upsert/save/delete` | upsert 成功后的 advice.id |
| `HealthSnapshotRepository.upsert/upsertGarmin` | 成功后 enqueue healthSnapshot upsert；`syncedAt` 作为时间 |

- 不要求每个 FoodItem 单独入队；meal 级 upsert 会带全部 items。
- `BackupService.import` 直接写 `ModelContext`，Sprint 1 不强制接入 outbox；在 `CloudSyncCoordinator.enqueueAll()` 中做首次全量入队即可。
- `CloudOutbox` 加入 `FoodJournalApp` 的 `ModelContainer` 与 `TestSupport.makeContainer`。

### 5.4 数据质量修复（必须）

#### R1 跨 04:00 不换日（**状态：已完成**，`e2d2d9f` + `7f54a7b`）

> 复核结论（2026-12-07）：业务日锚点贯通 `ContentView` → `HomeView`/`ExerciseView`/`JournalView`；仓储区间查询改业务日口径后修掉了「锚点 00:00 再减一天」的双重换算（曾导致凌晨记录漏出今日列表）。单测：`TodayQueryRangeTests`、`LogicalDayTests`、`BusinessDayClockTests`，另有 UI 回归「录入一餐后今日列表可见」。

- 新增 `Utilities/BusinessDayClock.swift`：
  ```swift
  enum BusinessDayClock {
      static func nextBoundary(after now: Date, calendar: Calendar = .current) -> Date
      static func isSameBusinessDay(_ a: Date, _ b: Date, calendar: Calendar = .current) -> Bool
  }
  ```
  `nextBoundary` 返回下一个 04:00；测试 03:59/04:00/23:59。
- `HomeView`/`ExerciseView`：
  - `HomeView` 的 `@Query` 在 `init` 计算；只在子视图加 `.id` 不会重建它的查询。按以下方式实现：
    - 在 `ContentView` 维护 `@State private var businessDayAnchor = LogicalDay.businessDay(of: .now)`；用 `Task.sleep` 到 `BusinessDayClock.nextBoundary` 后更新；给 `HomeView` 传 anchor，并对 `HomeView(...).id(businessDayAnchor)`，让 HomeView 整体重建、`@Query` 重新 init。
    - `HomeView.init` 增加 `businessDayAnchor: Date = .now` 参数，用它构建 `todayMeals`/`todaySnapshots`/`recentMeals`/`recentSnapshots`/`weekSnapshots` 的查询区间；**同时必须把它存成 `private let businessDayAnchor: Date`**，因为 `body` 里还要把它传给 `ExerciseView` / `.id`。只做 init 参数会编译失败（`cannot find 'businessDayAnchor' in scope`）。
    - `ExerciseView` 自己也有 `@Query`；在 `HomeView` 重建后，进入迈开腿模式时重新创建；如仍不重建，单独给 `ExerciseView(...).id(businessDayAnchor)`。
  - `scenePhase == .active` 时也刷新一次；跨日测试至少覆盖 `BusinessDayClock` 纯函数与手动切换。
- `JournalView`：
  - `loadToday()` 记录 `editorBusinessDayAnchor`。
  - `saveJournal()` 保存到 `editorBusinessDayAnchor`，不要用 `.now` 重新算。
  - 当前业务日变化且 `journalText == lastSavedText` 时重新加载；若有未保存修改，保留编辑内容并显示“已跨日，保存到昨天”之类的提示（不得静默写进新一天）。
- 添加纯逻辑测试；UI 行为至少手工验证/说明。

#### R3 Garmin 全端点失败被当成功

- `GarminDailyData` 增加 `var hasAnyValue: Bool`（任一非 nil 字段）。
- `GarminSyncService.syncRecent`：
  - `fetchDaily` 返回后若 `!data.hasAnyValue`：视为失败；首次失败且有 credentials 时重登一次并重试；仍为空则记录 failure，不 `upsertGarmin`，不增加 `daysWritten`。
  - 部分成功（有值 + errors）：`upsertGarmin` 写已有字段；failure 列表记录错误；`daysWritten` 只在该天有值时 +1；由 `SyncCoordinator` 汇总为失败。
  - 401/令牌失败应触发一次重登（当前 `fetchDaily` 吞错，导致分支不可达）。
- 为了可测，给 `GarminSyncService` 注入 `GarminDataClient` 协议/闭包（可新增 `GarminDataFetching` protocol），测试全失败/部分失败/401。

#### R4 Garmin-only 零快照

- `DailyHealthSnapshot` 增加计算属性：
  ```swift
  var hasHealthKitData: Bool {
      activeKcal != 0 || restingKcal != 0 || sleepMinutes > 0 || avgHR > 0 || hrvMS != nil
  }
  var hasAnyData: Bool { hasHealthKitData || hasGarminData }
  var hasGarminData: Bool { /* 任一 Garmin 字段非空 */ }
  ```
- `CalorieGapCard`/`HomeView`：只有 `hasHealthKitData` 的快照才作为消耗；否则“待同步”。
- `ExerciseView`：`hasAnyData` 判断空态；Garmin-only 仍显示 Garmin 卡，但 HealthKit 卡显示未同步。
- `TrendPreview`/`StatsAggregation.dailyPoints`/`NutritionTargets.averageBurn`：无 HealthKit 数据时 burn 用 `nil`，不要 0。
- 测试：Garmin-only 快照不显示 0 消耗；健康快照正常显示。

#### R7 备份 channel

- `AdviceBackup` 增加 `var channel: String?`；`buildPayload` 导出 `channel`；`importAdvices` 用 `backup.channel ?? DailyAdvice.Channel.journal`。
- 旧备份无字段可解码；新备份保留 exercise/journal。
- 更新 `BackupServiceTests`。

#### R10 快照日期归一化

- `HealthSnapshotRepository.upsert`/`upsertGarmin` 入口 `let day = calendar.startOfDay(for: date)`，查询/写入都用 `day`；更新 existing 时也把 `existing.date = day`。
- `HealthKitService`/`GarminSyncService` 仍可传带时分的 day，Repository 统一归一化。
- 测试：同一自然日不同时间 upsert 只有一行，`date` 为 00:00。

#### R11 HRV 来源

- 保留 `DailyHealthSnapshot.hrvMS`（Apple SDNN）与 `hrvLastNightAvg`（Garmin RMSSD）。
- `hrvSource` 只描述 `hrvMS`；`upsertGarmin` 不要因为 Garmin HRV 覆盖 `hrvSource`（或明确只在 `hrvMS != nil` 时写）。
- DTO 分 `healthKit.hrvSource` 与 `garmin.hrvMetric`；展示沿用 `ExerciseCardLogic` 的优先 Garmin 逻辑。
- 测试：同日两源并存时不混标。

#### R17 错误可见

- 新增云相关路径不用 `try?` 吞错；`CloudSyncStatusStore` 记录 `lastError`。
- 现有代码只修 `MealEditView.save`、`GarminSyncService`、`CloudSyncCoordinator` 等关键路径；不做全仓重构。

#### R18 照片体积

- Sprint 1 不改 SwiftData 存储格式（externalStorage 延后）。
- 上传前检查 `Data.count <= 5MB`；超过则跳过并记录错误；继续使用 `ImageCompression.compress`（1024px/0.6）。
- 添加照片大小/空照片测试。

#### R24 Garmin token 刷新串行化（可选但建议）

- 若 `GarminAuthService` 的 `currentAccessToken`/`forceRefreshAccessToken` 可能并发，增加 actor/单个 in-flight Task，确保同一时刻只交换一次。
- 若实现风险大，至少加注释/测试覆盖串行调用；在报告中说明未做部分。

#### R26 睡眠/运动合并

- `attributeSleep`：先合并且重叠的 `SleepInterval`，再累计分钟，避免重叠样本重复计数。
- `mergeWorkouts`：同 uuid 用 incoming 的值更新 duration/energy/start（HealthKit 是源），而不是永远保留旧值。
- 测试重叠睡眠、同 uuid 更新。

#### R31 保存失败不 dismiss

- `MealEditView.save()`：将 `repository.insert/update` 的 `try?` 改为 `do/catch`；失败时设置 `saveError` 并显示 alert，不 dismiss。
- 成功才 `dismiss()`。
- 可加 `@State private var saveError: String?` 与 `.alert`。

#### R34 Garmin 字段补全（**状态：已完成**，`10a1112`）

> 复核结论（2026-12-07）：`GarminExtraMetrics` 已落库 steps/activeKcal/restingKcal/睡眠分期/压力/bodyBattery/hrvStatus/静息心率，`GarminMetricsDTO` 一并输出——**不再是「拉取但丢弃」**。剩余缺口：这些值只存在 `garminExtraJSON`（未拆列），且 UI 未逐项展示。

- `DailyHealthSnapshot` 增加 `var garminExtraJSON: String?`（轻量迁移，可选）。
- 新增 `GarminExtraMetrics: Codable`（字段：`steps`、`activeKcal`、`restingKcal`、`sleepTotalMin`、`lightSleepMin`、`avgSleepStress`、`stressMax`、`bodyBatteryCharged/Drained`、`hrvStatus`、`restingHeartRate`）。
- `GarminSnapshotFields` 增加 `extraJSON`；`upsertGarmin` 写入；`GarminSyncService` 从 `GarminDailyData` 映射。
- `CloudDTO` 的 `GarminMetricsDTO` 解析该 JSON；UI 暂不必全部展示（至少 DTO/数据完整）。
- 测试：extra JSON 往返；全字段映射。

#### R2 统计日期选择器（可选，低风险）

- `StatsView.datePickerSheet` 选择日期后把 `anchorDate` 归一化到当天 12:00，避免 00:00 被 `businessDayRange(of:)` 二次减一天。
- 加 `StatsAggregation` 边界测试；若时间不足可在报告中标记 deferred，但不能引入回归。

### 5.5 `CloudAPIConfig.swift` / `CloudAPIClient.swift`

#### 配置

```swift
struct CloudAPIConfig: Equatable {
    var baseURL: URL
    var deviceKey: String?
    var registrationToken: String?
    var enabled: Bool
}
```

- `baseURL` 默认 `https://api.example.com`（占位，设置页可改）。
- 设备 key 存 Keychain：`KeychainStore(service: "com.pigeon.foodjournal.cloud")`，account `deviceKey`；注册令牌 account `registrationToken`。
- `@AppStorage`：`cloud.enabled`、`cloud.endpoint`、`cloud.deviceId`、`cloud.lastUploadAt`、`cloud.lastFullUploadAt`。
- 不要把 key 写 UserDefaults。

#### Client

```swift
protocol CloudAPIClientProtocol: Sendable {
    func health() async throws -> CloudHealth
    func registerDevice(name: String, platform: String, appVersion: String,
                        registrationToken: String) async throws -> DeviceRegistration
    func push(_ request: SyncPushRequest) async throws -> SyncPushResponse
    func uploadPhoto(mealID: UUID, index: Int, data: Data) async throws
}
```

- `CloudAPIClient` 用 `URLSessionConfiguration.ephemeral`，请求超时 30s，资源 60s。
- `Authorization: Bearer <deviceKey>`；注册用 `X-Registration-Token`。
- 端点：
  - `GET /v1/health`
  - `POST /v1/devices/register`
  - `POST /v1/sync/push`
  - `PUT /v1/meals/{id}/photos/{index}`
- 状态码映射：401 `unauthorized`、403 `forbidden`、404 `notFound`、409 `conflict`、413 `payloadTooLarge`、429 `rateLimited`、5xx `server`、超时 `timeout`、URL 错误 `network`、解码 `decoding`。
- 错误信息不得包含 token/body；`CloudAPIError` 只含 code/message/statusCode/requestId。
- 解码使用统一 `JSONDecoder`（ISO8601）；未知字段忽略。
- 不在 client 内重试；由 coordinator 负责。

### 5.6 `CloudSyncCoordinator.swift` / `CloudSyncStatusStore.swift`

`CloudSyncStatusStore`（`@MainActor @Observable`）：

```swift
final class CloudSyncStatusStore {
    static let shared = CloudSyncStatusStore()
    private(set) var isUploading = false
    private(set) var pendingCount = 0
    private(set) var lastUploadAt: Date?
    private(set) var lastError: String?
    private(set) var lastBatchID: UUID?
}
```

`CloudSyncCoordinator`（`@MainActor`）：

- 依赖注入：`ModelContext`、`any CloudAPIClientProtocol`、`CloudSyncStatusStore`、`CloudOutboxStore`。
- `enqueueAll()`：扫描全部业务模型，入队 upsert（用于首次上传）；分页/分批，避免内存峰值。
- `uploadPending()`：
  1. 取 `nextBatch(limit: 100)`。
  2. 按实体类型加载当前对象；若已删除，发送 deletion。
  3. 构造 `SyncPushRequest`；`batchId = UUID()`。
  4. `client.push`；成功 `markCompleted`，失败 `markFailed` + 指数退避（1m/5m/15m/1h）。
  5. 对 meal upsert，调用 `uploadPhotos(for:)`（Sprint 1 用 mock/预留；真实上传等服务端）。
  6. 更新状态。
- 不自动全量上传；设置页/手动触发。
- 测试用 mock client，验证请求内容、outbox 清理、失败重试。

### 5.7 `CloudAPISection.swift` + Settings

最小 UI：

- 开关：启用云同步（默认关）。
- 端点：TextField（默认 `https://api.example.com`）。
- 注册令牌：SecureField（不显示已存值；只显示“已存储”）。
- 注册按钮：调用 `registerDevice`；成功后保存 device key 到 Keychain，显示设备 ID 前缀。
- 状态：未注册/已注册；待上传数；上次上传；错误。
- “立即上传”按钮：`CloudSyncCoordinator.enqueueAll()` + `uploadPending()`；上传中禁用。
- 隐私说明：列出上传范围；明确不含 Garmin 密码/LLM Key。
- 不做“删除云端数据”按钮（服务端未实现；可显示 disabled/Phase 3）。
- 挂载到 `SettingsView`（建议放在 DataManagement 之后）。

### 5.8 测试

新增：

- `CloudDTOTests`：golden JSON、ISO8601、businessDay、nil vs 0、HRV 来源、channel、Workout 解析、照片元数据。
- `CloudOutboxTests`：enqueue/merge/delete 优先/nextBatch/markCompleted/markFailed/retry。
- `CloudAPIClientTests`：使用 `URLProtocol` stub；register/push/photo/health；401/403/429/500/超时/解码失败；断言 Authorization 头但不打印 token。
- `CloudSyncCoordinatorTests`：in-memory 容器；mock client；成功/失败/重试；outbox 清空；请求 DTO 正确。
- 现有测试更新：`TestSupport` 注册 `CloudOutbox`；`HealthSnapshotRepositoryTests` 日期归一化；`BackupServiceTests` channel；`GarminServiceTests` 失败语义；`HealthKitAggregationTests` 睡眠合并；`MealEditView` 无 UI 测试可略。

运行：

```bash
cd <repo-root>
xcodegen generate
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project FoodJournal.xcodeproj -scheme FoodJournal \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath .build/DerivedData \
  OTHER_SWIFT_FLAGS='-Xfrontend -disable-sandbox' test
```

如果模拟器名称不存在，先用 `xcrun simctl list devices available` 找可用设备；不要修改 README 命令。

---

## 6. 实施顺序

1. `CloudDTO` + tests（无依赖）。
2. `CloudOutbox` + `CloudOutboxStore` + `TestSupport`/container（依赖 DTO 的 entity 类型字符串可用）。
3. Repository 入队 + tests。
4. 数据质量修复：R10/R11/R34（模型/仓储）→ R4（展示/聚合）→ R3（Garmin）→ R7（备份）→ R1（BusinessDayClock/Views）→ R26/R31/R18/R24。
5. `CloudAPIConfig`/`CloudAPIClient` + tests。
6. `CloudSyncCoordinator`/`CloudSyncStatusStore` + tests。
7. `CloudAPISection` + Settings。
8. 全量测试 + 修复回归；写最终报告。

如果时间/步骤不够，优先保证 1–4 可编译、测试通过；5–7 可交付骨架但必须标明未完成项。

---

## 7. 验收命令

```bash
# 生成工程（新增文件后必须）
xcodegen generate

# 全量测试
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project FoodJournal.xcodeproj -scheme FoodJournal \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath .build/DerivedData \
  OTHER_SWIFT_FLAGS='-Xfrontend -disable-sandbox' test

# 静态检查
git diff --check
./tools/scan-secrets.sh
```

> 不要提交；不要修改 docs/。`scan-secrets.sh` 若扫描到历史/本地测试 token，先确认是否为占位符。

---

## 8. 最终报告格式

请按以下结构返回：

1. **完成情况**：Sprint 1 各项（DTO/outbox/数据质量/client/coordinator/UI）完成/未完成。
2. **修改文件**：按新增/修改分组。
3. **测试结果**：命令 + 通过/失败数；失败原因。
4. **已知问题/延后项**：明确哪些 R 项未完全修复，为什么。
5. **安全**：确认无凭据/密钥入库；日志是否脱敏。
6. **下一步建议**：是否可以进入 Sprint 2（Cloudflare server），需要用户提供什么（域名/区域/账号 ID）。
7. **Subagent reference**：若工具返回，附上以便后续 review。

---

## 9. 禁止事项

- 不要提交 git、不要推送、不要创建 PR。
- 不要修改 `docs/`、`README.md`、`project.yml`（除非 XcodeGen 必须；若必须，说明原因）。
- 不要接入真实 Cloudflare API/生产密钥。
- 不要把设备 key、注册令牌、API Key 写入源码、测试快照、日志、UserDefaults。
- 不要为了“让测试通过”删除/跳过现有测试。
- 不要大范围重构与 Sprint 1 无关的代码。
- 不要在未验证的情况下声称测试通过；必须给出实际命令与结果。
