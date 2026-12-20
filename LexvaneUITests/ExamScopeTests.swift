import XCTest

final class ExamScopeTests: XCTestCase {
    @MainActor
    func testChoosingExamSenseAfterDismissingKeyboard() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["LEXVANE_QA_STUDY_ID"] = UUID().uuidString
        app.launch()
        app.tabBars.buttons["考試"].tap()
        app.buttons["新增考試"].tap()

        let name = app.textFields["考試名稱"]
        name.tap()
        name.typeText("Review")
        let input = app.textViews["英文單字或片語，每行一項"]
        input.tap()
        input.typeText("charge")
        app.buttons["收起鍵盤"].tap()

        let save = app.buttons["儲存"]
        XCTAssertFalse(save.isEnabled)
        app.buttons["變更 charge 的義項"].tap()
        let sense = app.buttons["charge · 動詞 · 充電"]
        XCTAssertTrue(sense.waitForExistence(timeout: 5))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertTrue(sense.isHittable)
        sense.tap()
        XCTAssertTrue(save.isEnabled)
    }
}
