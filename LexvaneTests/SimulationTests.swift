import XCTest
@testable import Lexvane

final class SimulationTests: XCTestCase {
    func testDelayedScoreKeepsMissingAndUnansweredItemsOutOfConditionalAccuracyOnly() {
        var score = LearningSimulation.Score()
        score.record(english: true, chinese: nil)
        score.record(english: false, chinese: true)
        score.record(english: nil, chinese: nil)
        score.record(english: nil, chinese: nil)
        XCTAssertEqual(score.english.retained, 0.25)
        XCTAssertEqual(score.chinese.retained, 0.25)
        XCTAssertEqual(score.english.accuracy, 0.5)
        XCTAssertEqual(score.chinese.accuracy, 1)
        XCTAssertEqual(score.english.checked, 2)
        XCTAssertEqual(score.chinese.checked, 1)
        XCTAssertEqual(score.both, 1)
    }

    func testSeedReplaysDecisionsAndResultsAtEqualActualTime() throws {
        let scenario = LearningSimulation(seed: 123, days: 14, count: 48, minutes: 2, interrupted: true)
        let pair = scenario.run()
        XCTAssertEqual(pair, scenario.run())
        XCTAssertEqual(pair.fixed.days.map(\.seconds), pair.personalized.days.map(\.seconds))
        for arm in [pair.fixed, pair.personalized] {
            let missed = arm.days.filter { $0.seconds == 0 }
            XCTAssertEqual(missed.count, 4)
            XCTAssertTrue(missed.allSatisfy { $0.graded == 0 && $0.completed == 0 })
            XCTAssertTrue(arm.days.contains { $0.seconds == 30 && $0.completed > 0 })
            XCTAssertTrue(arm.days.allSatisfy { $0.completed <= $0.planned })
            XCTAssertEqual(arm.days.filter { $0.budget == 60 }.count, 2)
            let near = try XCTUnwrap(arm.checks.first)
            XCTAssertEqual(near.score.english.total, 37) // 36 known + one missing
            XCTAssertEqual(near.missing, 1)
            XCTAssertEqual(near.score.english.checked + near.score.chinese.checked, 0,
                           "The first evening's choices are too recent for a midnight exam")
            XCTAssertNil(near.score.english.accuracy)
            XCTAssertEqual(arm.checks.map(\.day), [1, 14, 14])
            XCTAssertEqual(arm.checks.last?.score.english.total, 49)
        }
    }

    func testMixedPracticeProducesFreshEvidenceForHardWordsAndBothDirections() throws {
        let pair = LearningSimulation(seed: 734, days: 21, count: 64, minutes: 3).run()
        for arm in [pair.fixed, pair.personalized] {
            let final = try XCTUnwrap(arm.checks.last)
            XCTAssertEqual(final.score.english.total, 64)
            XCTAssertGreaterThan(final.score.english.correct, 0)
            XCTAssertGreaterThan(final.score.chinese.correct, 0)
            XCTAssertGreaterThan(final.score.both, 0)
            XCTAssertGreaterThan(final.hard.both, 0)
            XCTAssertLessThan(final.score.both, 64, "A card-only item cannot supply recognition evidence")
            XCTAssertGreaterThan(arm.days.reduce(0) { $0 + $1.graded }, final.score.english.total)
            XCTAssertGreaterThan(final.predictions, 0)
            XCTAssertTrue((0...1).contains(try XCTUnwrap(final.brier)))
            XCTAssertGreaterThan(final.durationMAE, 0)
            XCTAssertGreaterThan(final.fixedMAE, 0)
        }
        if ProcessInfo.processInfo.environment["LEXVANE_LONG_SIMULATION"] == "1" {
            try LearningSimulation.runLong()
        }
    }
}
