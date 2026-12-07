import XCTest
@testable import FoodJournal

/// B3 回归：跨日「保存并切换到新一天」只有保存成功才允许 `loadToday()`。
///
/// 旧实现 `saveJournal(); crossDayNotice = nil; loadToday()`：保存失败只设
/// `journalError`，随后 `loadToday()` 成功分支用库内旧文本覆盖 `journalText`
/// 并清空 `journalError`，造成草稿丢失 + 错误消失。
///
/// View 的 `@State` 无法直接单测，因此把状态迁移抽成 `JournalCrossDaySave.outcome`
/// （实际被按钮调用），在此验证「失败分支不允许重载」。
final class JournalCrossDaySaveTests: XCTestCase {

    /// 保存失败：草稿、已保存基线、跨日提示原样保留；错误非 nil；禁止重载
    func testSaveFailureKeepsDraftNoticeAndErrorAndBlocksReload() {
        let draft = "凌晨写了一半的草稿：今天跑了 10 公里"
        let lastSaved = "上一次已保存的旧文本"
        let notice = "已跨日，当前未保存的内容仍会保存到 12月6日"
        let error = "小记保存失败：The operation couldn’t be completed."

        let outcome = JournalCrossDaySave.outcome(
            journalText: draft,
            lastSavedText: lastSaved,
            journalError: error,
            crossDayNotice: notice,
            saveSucceeded: false
        )

        XCTAssertEqual(outcome.journalText, draft, "保存失败后草稿必须原样保留")
        XCTAssertEqual(outcome.lastSavedText, lastSaved, "保存失败不能把草稿误标为已保存")
        XCTAssertNotNil(outcome.journalError, "保存失败必须保留错误提示")
        XCTAssertEqual(outcome.journalError, error)
        XCTAssertEqual(outcome.crossDayNotice, notice, "保存失败不能清空跨日提示")
        XCTAssertFalse(outcome.reloadDay, "保存失败后禁止 loadToday：它会用旧文本覆盖草稿并清空错误")
    }

    /// 失败但错误文案缺失时，仍保证有错误提示（不静默）
    func testSaveFailureSynthesizesErrorWhenMissing() {
        let outcome = JournalCrossDaySave.outcome(
            journalText: "草稿",
            lastSavedText: "",
            journalError: nil,
            crossDayNotice: "已跨日",
            saveSucceeded: false
        )
        XCTAssertNotNil(outcome.journalError)
        XCTAssertFalse(outcome.reloadDay)
    }

    /// 保存成功：行为与旧实现成功路径一致——清提示、清错误、允许重载
    func testSaveSuccessClearsNoticeAndAllowsReload() {
        let draft = "今天状态不错"
        let outcome = JournalCrossDaySave.outcome(
            journalText: draft,
            lastSavedText: "旧文本",
            journalError: "上一次的错误",
            crossDayNotice: "已跨日",
            saveSucceeded: true
        )

        XCTAssertEqual(outcome.journalText, draft)
        XCTAssertEqual(outcome.lastSavedText, draft)
        XCTAssertNil(outcome.journalError)
        XCTAssertNil(outcome.crossDayNotice)
        XCTAssertTrue(outcome.reloadDay)
    }

    /// 回退即失败：若失败分支被改回「无条件切换」，reloadDay 会变 true，本断言失败
    func testFailurePathMustNeverReloadDay() {
        for notice in ["已跨日", nil] as [String?] {
            let outcome = JournalCrossDaySave.outcome(
                journalText: "草稿",
                lastSavedText: "旧文本",
                journalError: "小记保存失败",
                crossDayNotice: notice,
                saveSucceeded: false
            )
            XCTAssertFalse(outcome.reloadDay)
            XCTAssertEqual(outcome.journalText, "草稿")
            XCTAssertEqual(outcome.crossDayNotice, notice)
        }
    }
}