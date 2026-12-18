import XCTest
@testable import Lexvane

final class DailyPlanTests: XCTestCase {
    private let plan = DailyPlan(calendar: Calendar(identifier: .gregorian))
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func answer(_ id: String, daysAgo: Int, correct: Bool = true,
                        reverse: Bool = false) -> DailyPlan.Attempt {
        .init(wordID: id, date: now.addingTimeInterval(-86_400 * Double(daysAgo)),
              correct: correct, direction: reverse ? "chineseToEnglish" : "englishToChinese")
    }

    func testLocalBoundaryAcrossSpringClockChange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let local = DailyPlan(calendar: calendar)
        let yesterday = try Date("2026-03-07T04:00:00-05:00", strategy: .iso8601)
        let today = try Date("2026-03-08T04:00:00-04:00", strategy: .iso8601)
        XCTAssertEqual(local.day(containing: today.addingTimeInterval(-1)), yesterday)
        XCTAssertEqual(local.day(containing: today), today)
    }

    func testBudgetMustCoverWholeQuestion() {
        XCTAssertFalse(plan.canBegin(remainingSeconds: 7.99, estimatedSeconds: 8))
        XCTAssertTrue(plan.canBegin(remainingSeconds: 8, estimatedSeconds: 8))
        XCTAssertFalse(plan.canBegin(remainingSeconds: 0, estimatedSeconds: 0))
    }

    func testPriorityThenAlternatingReviewsAndNewWordsPreservesInputTies() {
        let attempts = [answer("due", daysAgo: 2), answer("miss", daysAgo: 0, correct: false),
                        answer("easy", daysAgo: 0), answer("flag", daysAgo: 0)]
        XCTAssertEqual(plan.order(wordIDs: ["easy", "z", "due", "a", "z", "miss", "flag", "flag"],
                                  attempts: attempts, priority: ["flag", "outside"], now: now),
                       ["flag", "miss", "z", "due", "a", "easy"])
    }

    func testLatestValidAnswerOnlyClearsItsOwnDirection() {
        let attempts = [answer("fixed", daysAgo: 0), answer("fixed", daysAgo: 2, correct: false),
                        answer("fixed", daysAgo: -1, correct: false),
                        answer("weak", daysAgo: 1, correct: false, reverse: true),
                        answer("weak", daysAgo: 0)]
        XCTAssertEqual(plan.order(wordIDs: ["fixed", "new", "weak"], attempts: attempts,
                                  priority: [], now: now), ["weak", "new", "fixed"])
    }

    func testSpacedSuccessDelaysReviewOnlyWhenBothDirectionsAreStrong() {
        let attempts = [answer("strong", daysAgo: 4), answer("strong", daysAgo: 2),
                        answer("strong", daysAgo: 4, reverse: true), answer("strong", daysAgo: 2, reverse: true),
                        answer("oneWay", daysAgo: 4), answer("oneWay", daysAgo: 2),
                        answer("late", daysAgo: 5)]
        XCTAssertEqual(plan.order(wordIDs: ["strong", "oneWay", "late", "new", "next", "last"], attempts: attempts,
                                  priority: [], now: now), ["late", "new", "oneWay", "next", "last", "strong"])
    }
}
