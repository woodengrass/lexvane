import XCTest

final class ExamScopeTests: XCTestCase {
    @MainActor
    func testExamCanSaveDefaultAndToggleMoreSensesAfterDismissingKeyboard() {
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
        XCTAssertTrue(save.isEnabled)
        let defaultSense = app.buttons["charge · 動詞 · 收費；索價"]
        XCTAssertEqual(defaultSense.value as? String, "已選取")
        let sense = app.buttons["charge · 動詞 · 充電"]
        XCTAssertTrue(sense.waitForExistence(timeout: 5))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertTrue(sense.isHittable)
        sense.tap()
        XCTAssertEqual(sense.value as? String, "已選取")
        XCTAssertEqual(defaultSense.value as? String, "已選取")
        XCTAssertTrue(save.isEnabled)
    }
}
