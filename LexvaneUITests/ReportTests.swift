import XCTest

final class ReportTests: XCTestCase {
    @MainActor
    func testConfirmedReportsCloseAndKeepReceiptsInSettings() {
        let app = launch(status: 201)
        let search = app.searchFields["搜尋英文單字或詞形"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("borrow")
        app.staticTexts["borrow"].tap()
        app.buttons["回報詞條錯誤"].tap()
        let content = app.navigationBars["回報錯誤"]
        XCTAssertTrue(content.waitForExistence(timeout: 5))
        app.buttons["送出"].tap()
        XCTAssertTrue(content.waitForNonExistence(timeout: 5), "A confirmed content report should close its sheet.")
        XCTAssertTrue(app.buttons["英文發音"].exists)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.terminate()
        app.launch()
        openSettings(in: app)

        let bug = openBugReport(in: app)
        bug.tap()
        bug.typeText("The app stopped responding")
        app.buttons["送出"].tap()
        let form = app.navigationBars["回報問題"]
        XCTAssertTrue(form.waitForNonExistence(timeout: 5), "A confirmed app report should close its sheet.")
        XCTAssertTrue(app.navigationBars["設定"].exists)
        app.buttons["申請刪除回報"].tap()
        XCTAssertTrue(app.staticTexts["borrow"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["App 問題"].exists)
        XCTAssertEqual(app.buttons.matching(identifier: "複製回報編號").count, 2)
        XCTAssertFalse(app.staticTexts["The app stopped responding"].exists)

        app.navigationBars["申請刪除回報"].buttons.element(boundBy: 0).tap()
        app.buttons["清除本機資料"].tap()
        app.alerts.buttons["永久清除"].tap()
        app.alerts.buttons["好"].tap()
        app.buttons["申請刪除回報"].tap()
        XCTAssertTrue(app.navigationBars["申請刪除回報"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["複製回報編號"].exists)
    }

    @MainActor
    func testFailedReportKeepsDraftAndCanRetry() {
        let app = launch(status: 503)
        openSettings(in: app)
        let draft = openBugReport(in: app)
        draft.tap()
        draft.typeText("Please keep this draft")
        app.buttons["送出"].tap()

        XCTAssertTrue(app.staticTexts["無法確認收件，請稍後再試。"].waitForExistence(timeout: 5))
        XCTAssertEqual(draft.value as? String, "Please keep this draft")
        XCTAssertTrue(app.buttons["重新送出"].isEnabled)
        app.buttons["取消"].tap()
        app.buttons["申請刪除回報"].tap()
        XCTAssertTrue(app.navigationBars["申請刪除回報"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["複製回報編號"].exists)
    }

    @MainActor
    private func launch(status: Int) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["LEXVANE_QA_STUDY_ID"] = UUID().uuidString
        app.launchEnvironment["LEXVANE_QA_REPORT_STATUS"] = String(status)
        app.launch()
        return app
    }

    @MainActor
    private func openSettings(in app: XCUIApplication) {
        let settings = app.buttons["設定"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
    }

    @MainActor
    private func openBugReport(in app: XCUIApplication) -> XCUIElement {
        app.buttons["回報問題"].tap()
        let description = app.textFields["bug-report-description"]
        XCTAssertTrue(description.waitForExistence(timeout: 5))
        return description
    }
}
