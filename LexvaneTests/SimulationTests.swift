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
        let pair = scenario.run(includeBasic: true)
        XCTAssertEqual(pair, scenario.run(includeBasic: true))
        XCTAssertEqual(pair.basic.days.map(\.seconds), pair.fixed.days.map(\.seconds))
        XCTAssertNotEqual(pair.basic.days.map(\.decisions), pair.fixed.days.map(\.decisions))
        XCTAssertEqual(pair.fixed.days.map(\.seconds), pair.personalized.days.map(\.seconds))
        for arm in [pair.basic, pair.fixed, pair.personalized] {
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

    func testValidatedFitChangesPracticeAtEqualActualTime() throws {
        let scenario = LearningSimulation(seed: 123, days: 1, count: 8, minutes: 2)
        let pair = scenario.run { memory, start in
            // Independent cohorts with poor next-day recall, including the validation period.
            for cohort in 0..<6 {
                for attempt in 0...1 {
                    let at = start.addingTimeInterval(Double(2 * cohort + attempt - 22) * 86400)
                    for item in 0..<16 {
                        memory.review("\(cohort):\(item)", direction: .englishToChinese,
                                      correct: attempt == 0, at: at, day: at, eligible: true)
                    }
                }
            }
            // At 7½ days the fitted model puts this direction below 80% recall.
            memory.practice("2", at: start.addingTimeInterval(-3600))
            memory.expose("1", at: start.addingTimeInterval(-9 * 86400))
            let forward = start.addingTimeInterval(-7.5 * 86400)
            let reverse = start.addingTimeInterval(-6.5 * 86400)
            memory.review("1", direction: .englishToChinese, correct: true, at: forward, day: forward, eligible: true)
            memory.review("1", direction: .chineseToEnglish, correct: true, at: reverse, day: reverse, eligible: true)
        }
        let fixed = try XCTUnwrap(pair.fixed.days.first)
        let fitted = try XCTUnwrap(pair.personalized.days.first)
        XCTAssertFalse(fixed.fit)
        XCTAssertTrue(fitted.fit)
        XCTAssertEqual(fitted.delayed, fixed.delayed + 1)
        XCTAssertNotEqual(fitted.naturalSeconds, fixed.naturalSeconds)
        XCTAssertEqual(fitted.seconds, fixed.seconds)
        XCTAssertEqual(fitted.seconds, min(fitted.naturalSeconds, fixed.naturalSeconds))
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
