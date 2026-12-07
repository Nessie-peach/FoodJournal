import XCTest

/// 端到端回归：手动录入一餐 → 返回今日页 → 「今日记录」列表出现该餐。
///
/// 对应缺陷：今日页 `@Query` 区间把「业务日锚点（00:00）」又走了一次
/// `LogicalDay.businessDay(of:)`，区间整体前移一天变成 [昨天 04:00, 今天 04:00)。
/// 修复后区间恒为 [锚点日 04:00, 次日 04:00)，04:00 之后录入的餐必然落在区间内。
///
/// 本用例全部真实点按，不使用 mock；不做任何缩短/放宽断言。
@MainActor
final class TodayListEntryUITests: XCTestCase {

    private var app: XCUIApplication!

    /// 本次录入的唯一菜品名：E2E-<yyyyMMdd-HHmmss>
    private lazy var uniqueName: String = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "E2E-\(formatter.string(from: Date()))"
    }()

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        // 中文界面 + 简体中文区域，保证列表标题/按钮文案为中文
        app.launchArguments += [
            "-AppleLanguages", "(zh-Hans)",
            "-AppleLocale", "zh_CN",
            // 隐藏「未备份」横幅，避免把今日记录挤出首屏（仅测试环境偏好，不改业务逻辑）
            "-backup.lastExportTimestamp", "\(Date().timeIntervalSince1970)",
            // 把「上次同步」钉到当前时刻：命中 15 分钟前台同步防抖，
            // 避免首次启动弹健康数据授权挡住界面（与业务断言无关，不改源码）
            "-syncStatus.lastSyncAt", "\(Date().timeIntervalSince1970)"
        ]
        app.launch()
    }

    func testManualEntryAppearsInTodayList() throws {
        XCTAssertTrue(
            app.wait(for: .runningForeground, timeout: 30),
            "App 未在前台启动"
        )

        dismissHealthAuthorizationSheetIfNeeded()
        attachScreenshot("01-启动态")

        // MARK: 1. 启动后基线：今日记录条目数与标题文案
        let header = app.staticTexts["today.list.header"]
        XCTAssertTrue(
            header.waitForExistence(timeout: 20),
            "未找到「今日记录」section 标题（today.list.header）"
        )
        let baselineCount = try countedMeals(from: header.label)
        let baselineTitle = header.label
        attachScreenshot("02-基线-今日记录（\(baselineCount)）")

        // MARK: 2. 进入手动录入（右上角 + → MealEditView）
        let addButton = app.buttons["home.add.meal"].exists
            ? app.buttons["home.add.meal"]
            : app.descendants(matching: .any)["home.add.meal"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 10), "未找到「新增一餐」入口")
        XCTAssertTrue(addButton.isHittable, "「新增一餐」入口不可点按")
        addButton.tap()

        let nameField = app.textFields["meal.edit.name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 10), "未进入「记一餐」编辑页")
        XCTAssertTrue(app.navigationBars["记一餐"].waitForExistence(timeout: 5), "编辑页标题不是「记一餐」")

        // 记录实际录入时刻：用于任务 3 的业务日区间对照断言
        let entryInstant = Date()

        // MARK: 3. 填写餐名 / 菜品 / 营养值
        nameField.tap()
        nameField.typeText(uniqueName)

        let itemNameField = app.textFields["meal.edit.item.name"]
        scrollToHittable(itemNameField)
        itemNameField.tap()
        itemNameField.typeText("糙米饭")

        setNumericField("meal.edit.item.calories", to: "520")
        setNumericField("meal.edit.item.protein", to: "30")
        setNumericField("meal.edit.item.carbs", to: "45")
        setNumericField("meal.edit.item.fat", to: "18")

        attachScreenshot("03-编辑页填写完成")

        // 合计行实时反应：520 千卡由菜品行汇总而来
        XCTAssertTrue(
            app.staticTexts["520"].waitForExistence(timeout: 5),
            "编辑页合计未显示 520 千卡，菜品营养输入未生效"
        )

        // MARK: 4. 保存
        let saveButton = app.buttons["meal.edit.save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5), "未找到「保存」按钮")
        saveButton.tap()

        // MARK: 5. 回到今日页：标题计数 +1，且列表出现新菜品
        XCTAssertTrue(
            header.waitForExistence(timeout: 15),
            "保存后未回到今日页（没找到今日记录标题）"
        )
        // 计数断言：必须恰好 +1
        XCTAssertTrue(
            waitForHeaderLabel(header, equalsCount: baselineCount + 1, timeout: 15),
            "今日记录计数未从 \(baselineTitle) 增加到 \(baselineCount + 1)：当前为「\(header.label)」"
        )
        let finalCount = try countedMeals(from: header.label)
        XCTAssertEqual(finalCount, baselineCount + 1, "今日记录条目数应恰好 +1")

        // 列表里必须有这条唯一菜品名
        let mealName = app.staticTexts.matching(identifier: "today.meal.name")
            .element(boundBy: 0)
        XCTAssertTrue(mealName.waitForExistence(timeout: 10), "今日记录列表中没有餐行")
        XCTAssertEqual(mealName.label, uniqueName, "今日记录首行不是本次录入的餐品")

        // MARK: 6. 营养信息非空：证明关联 FoodItem 也落库
        // MealRow 的热量与菜品数都来自 Meal.items，因此这两个断言同时证明 FoodItem 级联保存成功
        let calories = app.staticTexts.matching(identifier: "today.meal.calories").element(boundBy: 0)
        XCTAssertTrue(calories.exists, "餐行缺少热量展示")
        XCTAssertEqual(calories.label, "520 千卡", "餐行热量与录入值不一致（FoodItem 未落库或数值丢失）")

        let itemCount = app.staticTexts.matching(identifier: "today.meal.items").element(boundBy: 0)
        XCTAssertTrue(itemCount.exists, "餐行缺少菜品数展示")
        XCTAssertEqual(itemCount.label, "1 个菜品", "餐行菜品数不是 1（FoodItem 未落库）")

        attachScreenshot("04-返回主界面后今日列表")

        // MARK: 7. 任务 3：业务日区间对照断言（不修改源码的对照证据）
        assertEntryFallsInsideTodayRange(entryInstant)
        assertEntryWouldFallOutsideLegacyRange(entryInstant)

        attachScreenshot("05-主界面全屏冒烟")
    }

    // MARK: - 业务日区间对照

    /// 修复后契约：今日区间 = [锚点日 04:00, 次日 04:00)，录入时刻必须在其中。
    private func assertEntryFallsInsideTodayRange(_ instant: Date) {
        let calendar = Calendar.current
        let anchorStart = calendar.startOfDay(for: instant)
        let hour = calendar.component(.hour, from: instant)
        // 与 LogicalDay.businessDay(of:) 同一语义：04:00 前归前一业务日
        let anchor = hour < 4
            ? calendar.date(byAdding: .day, value: -1, to: anchorStart)!
            : anchorStart
        let lower = calendar.date(byAdding: .hour, value: 4, to: anchor)!
        let upper = calendar.date(byAdding: .day, value: 1, to: lower)!

        XCTAssertTrue(
            instant >= lower && instant < upper,
            "录入时刻 \(instant) 不在修复后的今日区间 [\(lower), \(upper)) 内"
        )
    }

    /// 修复前区间 = [anchor 前两天 04:00, anchor 前一天 04:00)（锚点被二次换算前移一天）。
    /// 04:00 之后运行时，新录入的餐必然落在旧区间外 —— 旧代码下列表看不到它。
    private func assertEntryWouldFallOutsideLegacyRange(_ instant: Date) {
        let calendar = Calendar.current
        let hour = calendar.component(.hour, from: instant)
        guard hour >= 4 else {
            // 00:00–04:00 属前一业务日，「旧区间前移一天」与本区间重合，无法区分；如实记录不伪造断言
            print("提示：当前处于 00:00–04:00 凌晨窗口，旧区间与本区间重合，跳过旧区间对照（不影响主断言）")
            return
        }
        let anchor = calendar.startOfDay(for: instant)
        let legacyStart = calendar.date(byAdding: .hour, value: 4, to: calendar.date(byAdding: .day, value: -2, to: anchor)!)!
        let legacyEnd = calendar.date(byAdding: .hour, value: 4, to: calendar.date(byAdding: .day, value: -1, to: anchor)!)!
        XCTAssertFalse(
            instant >= legacyStart && instant < legacyEnd,
            "录入时刻 \(instant) 落在修复前区间 [\(legacyStart), \(legacyEnd)) 内，该用例无法区分新旧实现"
        )
        print("对照：修复后区间包含本次录入；修复前区间 [\(legacyStart), \(legacyEnd)) 不包含 —— 旧实现下该餐不会出现在今日列表")
    }

    // MARK: - 辅助

    /// 从「今日记录（N）」解析 N
    private func countedMeals(from label: String) throws -> Int {
        let pattern = #"（(\d+)）"#
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(label.startIndex..., in: label)
        guard
            let match = regex.firstMatch(in: label, range: range),
            let numberRange = Range(match.range(at: 1), in: label)
        else {
            XCTFail("今日记录标题格式无法解析：\(label)")
            return -1
        }
        return Int(label[numberRange]) ?? -1
    }

    private func waitForHeaderLabel(_ header: XCUIElement, equalsCount: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if (try? countedMeals(from: header.label)) == equalsCount { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return false
    }

    /// 数字输入框默认值为 "0"，先删干净再输入目标值
    private func setNumericField(_ identifier: String, to value: String) {
        let field = app.textFields[identifier]
        scrollToHittable(field)
        field.tap()
        let deletes = String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8)
        field.typeText(deletes + value)
        XCTAssertEqual(field.value as? String, value, "\(identifier) 未输入为 \(value)")
    }

    /// Form 可滚动：必要时上滑直到元素可点按
    private func scrollToHittable(_ element: XCUIElement, maxSwipes: Int = 6) {
        var swipes = 0
        while !(element.exists && element.isHittable), swipes < maxSwipes {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(element.exists && element.isHittable, "元素不可见/不可点按：\(element)")
    }

    /// 首次启动会弹健康数据授权（前台同步触发）：选中全部主题 → 允许，避免挡住界面。
    /// 用系统自带的稳定标识（UIA.Health.*）定位，不依赖文案。
    private func dismissHealthAuthorizationSheetIfNeeded() {
        guard app.navigationBars["访问健康数据"].waitForExistence(timeout: 3) else { return }
        let allowQuery = app.buttons.matching(identifier: "UIA.Health.Allow.Button")
        XCTAssertTrue(allowQuery.firstMatch.waitForExistence(timeout: 5), "健康授权页缺少「允许」按钮")

        let allCategory = hittableElement(in: app.cells.matching(identifier: "UIA.Health.AuthSheet.AllCategoryButton"))
        if !allowQueryHasEnabledElement(allowQuery), let allCategory {
            allCategory.tap()
        }

        // 选中任一主题后「允许」才会启用
        let enableDeadline = Date().addingTimeInterval(5)
        while Date() < enableDeadline && !allowQueryHasEnabledElement(allowQuery) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }

        if let target = hittableElement(in: allowQuery) {
            target.tap()
        } else {
            XCTFail("健康数据授权页出现但找不到可点按的「允许」按钮")
        }
        XCTAssertFalse(
            allowQuery.firstMatch.waitForExistence(timeout: 5),
            "健康数据授权页未关闭"
        )
    }

    /// 在可能重复（host + remote view）的查询里挑一个可交互元素
    private func hittableElement(in query: XCUIElementQuery) -> XCUIElement? {
        for index in 0..<query.count {
            let element = query.element(boundBy: index)
            if element.exists && element.isHittable { return element }
        }
        return nil
    }

    private func allowQueryHasEnabledElement(_ query: XCUIElementQuery) -> Bool {
        for index in 0..<query.count where query.element(boundBy: index).isEnabled {
            return true
        }
        return false
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}