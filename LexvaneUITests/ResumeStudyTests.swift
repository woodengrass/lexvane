import XCTest

final class ResumeStudyTests: XCTestCase {
    @MainActor
    func testWarmReturnCountsFromEachDepartureAndResumesAtTenMinutes() {
        continueAfterFailure = false
        let app = newStudy()
        // Launch, two 8-minute absences, 9:59 away, then exactly 10:00 away.
        launch(app, clock: [1000, 1010, 1490, 1500, 1980, 1990, 2589, 2599, 3199])
        enrollWord(in: app)

        for absence in ["first 8 minutes", "second 8 minutes", "9:59"] {
            leave(app)
            app.activate()
            XCTAssertTrue(app.buttons["開始"].waitForExistence(timeout: 5),
                          "Returning after \(absence) should keep the study home open.")
        }
        capture(app, "warm-9m59s")

        leave(app)
        app.activate()
        XCTAssertTrue(app.buttons["不熟"].waitForExistence(timeout: 5),
                      "At 10:00 the app should open the practice question.")
        capture(app, "warm-after")
    }

    @MainActor
    func testColdLaunchOpensPracticeFromDictionaryAndResumesFlippedCardFromExams() {
        continueAfterFailure = false
        let app = newStudy()
        launch(app, clock: [1000, 1010])
        enrollWord(in: app)
        app.tabBars.buttons["字典"].tap()
        XCTAssertTrue(dictionaryHome(in: app).waitForExistence(timeout: 5))

        leave(app)
        app.terminate()
        launch(app, clock: [1609, 1619])
        XCTAssertTrue(app.buttons["不熟"].waitForExistence(timeout: 5))
        let front = app.buttons["borrow"]
        XCTAssertTrue(front.exists)
        XCTAssertFalse(app.buttons["熟"].isEnabled)
        capture(app, "cold-practice-from-dictionary")
        front.tap()
        let answer = app.staticTexts["借入；借用"]
        XCTAssertTrue(answer.waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.tabBars.buttons["考試"].tap()
        XCTAssertTrue(app.buttons["新增考試"].waitForExistence(timeout: 5))

        leave(app)
        app.terminate()
        launch(app, clock: [2219])
        XCTAssertTrue(answer.waitForExistence(timeout: 5),
                      "A cold launch from exams should show the same flipped card.")
        XCTAssertTrue(app.buttons["熟"].isEnabled)
        capture(app, "cold-flipped-card-from-exams")
    }

    @MainActor
    func testColdReturnRestoresDictionaryEntry() {
        continueAfterFailure = false
        let app = newStudy()
        launch(app, clock: [1000, 1010])
        let search = dictionaryHome(in: app)
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("borrow")
        let result = app.staticTexts["borrow"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        result.tap()
        XCTAssertTrue(app.buttons["英文發音"].waitForExistence(timeout: 5))
        leave(app)
        app.terminate()
        launch(app, clock: [1030])
        XCTAssertTrue(app.buttons["英文發音"].waitForExistence(timeout: 5))
        capture(app, "cold-dictionary-entry")
    }

    @MainActor
    func testColdReturnPrioritizesPracticeOverAdditionHistory() {
        continueAfterFailure = false
        let app = newStudy()
        launch(app, clock: [1000, 1010])
        enrollWord(in: app)
        app.buttons["加入紀錄"].tap()
        let history = app.navigationBars["加入紀錄"]
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        leave(app)
        app.terminate()
        launch(app, clock: [1030])
        XCTAssertTrue(app.buttons["不熟"].waitForExistence(timeout: 5))
        XCTAssertFalse(history.exists)
        capture(app, "cold-practice-after-history")
    }

    @MainActor
    func testWarmAndColdReturnOpenDictionaryAtTenMinutesWhenNoStudyIsDue() {
        continueAfterFailure = false
        let app = newStudy()
        launch(app, clock: [1000, 1010, 1610, 1620])
        openStudyHome(in: app)
        XCTAssertTrue(app.images["還沒有學習單字"].waitForExistence(timeout: 5))
        leave(app)
        app.activate()
        XCTAssertTrue(dictionaryHome(in: app).waitForExistence(timeout: 5),
                      "A warm return at 10:00 with no study due should open the dictionary home.")
        capture(app, "warm-finished")

        openStudyHome(in: app)
        leave(app)
        app.terminate()
        launch(app, clock: [2220])
        XCTAssertTrue(dictionaryHome(in: app).waitForExistence(timeout: 5),
                      "A cold launch at 10:00 with no study due should open the dictionary home.")
        XCTAssertFalse(app.buttons["不熟"].exists)
    }

    @MainActor
    private func newStudy() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["LEXVANE_QA_STUDY_ID"] = UUID().uuidString
        return app
    }

    @MainActor
    private func launch(_ app: XCUIApplication, clock: [Int]) {
        app.launchEnvironment["LEXVANE_QA_CLOCK_TIMES"] = clock.map { String($0) }.joined(separator: ",")
        app.launch()
    }

    @MainActor
    private func leave(_ app: XCUIApplication) {
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
    }

    @MainActor
    private func openStudyHome(in app: XCUIApplication) {
        let study = app.tabBars.buttons["學習"]
        XCTAssertTrue(study.waitForExistence(timeout: 5))
        study.tap()
    }

    @MainActor
    private func enrollWord(in app: XCUIApplication) {
        openStudyHome(in: app)
        let batch = app.buttons["批次加入"]
        XCTAssertTrue(batch.waitForExistence(timeout: 5))
        batch.tap()
        let input = app.textViews.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("borrow")
        let add = app.buttons["加入 1 個"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        XCTAssertTrue(app.buttons["開始"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func dictionaryHome(in app: XCUIApplication) -> XCUIElement {
        app.searchFields["搜尋英文單字或詞形"]
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
