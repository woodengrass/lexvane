import XCTest
@testable import Lexvane

final class MemoryTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let forward = Exercise.Direction.englishToChinese
    private let reverse = Exercise.Direction.chineseToEnglish

    func testCorrectChoiceDiscountDependsOnGuessProbability() throws {
        func due(_ count: Int, correct: Bool = true) throws -> Date {
            var memory = MemoryModel()
            memory.review("x", direction: forward, correct: correct, at: start, day: start,
                          eligible: true, choices: count)
            return try XCTUnwrap(memory.status("x", direction: forward, at: start).due)
        }
        XCTAssertLessThan(try due(2), try due(4))
        XCTAssertLessThan(try due(4), try due(0))
        XCTAssertEqual(try due(4, correct: false), try due(0, correct: false))
    }

    func testReviewGainUsesTimeSinceOppositeDirectionExposure() {
        var memory = MemoryModel()
        let now = start.addingTimeInterval(30 * 86400)
        for (id, day) in [("early", 1), ("recent", 29)] {
            memory.review(id, direction: forward, correct: true, at: start, day: start, eligible: true)
            let at = start.addingTimeInterval(Double(day * 86400))
            memory.review(id, direction: reverse, correct: true, at: at, day: at, eligible: true)
        }
        XCTAssertLessThan(memory.reviewGain("recent", direction: forward, at: now, horizon: 7),
                          memory.reviewGain("early", direction: forward, at: now, horizon: 7))
    }

    // fsrs-rs v6.6.2, 6088949b99d44f46f5328fd7289d209b9a842b68
    // src/inference.rs: next_states, test_memory_state; src/model.rs: step.
    func testFSRSReferenceStates() throws {
        let model = FSRS6.baseline
        let first: [(FSRS6.Grade, Double, Double)] = [
            (.again, 0.212, 6.4133), (.hard, 1.2931, 5.1121707),
            (.good, 2.3065, 2.118104), (.easy, 8.2956, 1)
        ]
        for (grade, s, d) in first {
            let state = try XCTUnwrap(model.step(nil, grade: grade, days: 0))
            XCTAssertEqual(state.stability, s, accuracy: 0.0001)
            XCTAssertEqual(state.difficulty, d, accuracy: 0.0001)
        }
        let previous = FSRS6.State(stability: 5, difficulty: 6)
        let reviews: [(FSRS6.Grade, Double, Double, Double)] = [
            (.again, 0, 1.596818, 8.670456), (.good, 0, 5, 5.989228),
            (.again, 5, 0.942888, 8.670456), (.good, 5, 15.301261, 5.989228)
        ]
        for (grade, days, s, d) in reviews {
            let state = try XCTUnwrap(model.step(previous, grade: grade, days: days))
            XCTAssertEqual(state.stability, s, accuracy: 0.0001)
            XCTAssertEqual(state.difficulty, d, accuracy: 0.0001)
        }
        var state: FSRS6.State?
        for (i, days) in [0.0, 0, 1, 3, 8, 21].enumerated() {
            state = try XCTUnwrap(model.step(state, grade: i == 0 ? .again : .good, days: days))
        }
        XCTAssertEqual(try XCTUnwrap(state).stability, 53.62691, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(state).difficulty, 6.3574867, accuracy: 0.0001)
    }

    func testForgettingAndRetentionIntervalsRejectInvalidInput() throws {
        let model = FSRS6.baseline
        XCTAssertEqual(try XCTUnwrap(model.probability(stability: 2, days: 5)), 0.8261359, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(model.interval(stability: 1, target: 0.7)).rounded(), 9)
        let days = try XCTUnwrap(model.interval(stability: 20, target: 0.8))
        XCTAssertEqual(try XCTUnwrap(model.probability(stability: 20, days: days)), 0.8, accuracy: 1e-8)
        XCTAssertNil(model.step(nil, grade: .again, days: -1))
        XCTAssertNil(model.step(.init(stability: .nan, difficulty: 5), grade: .good, days: 1))
        XCTAssertNil(model.probability(stability: 1, days: .infinity))
        XCTAssertNil(model.interval(stability: -1, target: 0.9))
        XCTAssertNil(model.interval(stability: 2, target: 1.1))
    }

    func testGradeOnlyUpdatesTestedSenseAndDirectionWhileExposureIsShared() throws {
        var memory = MemoryModel()
        memory.review("issue-periodical", direction: forward, correct: true, at: start, day: start, eligible: true)
        let graded = memory.status("issue-periodical", direction: forward, at: start)
        XCTAssertEqual(try XCTUnwrap(graded.due).timeIntervalSince(start) / 86400, 2.3065, accuracy: 0.0001)
        XCTAssertEqual(graded.delayedSuccesses, 0)
        XCTAssertNil(graded.lastDelayedCorrect)
        XCTAssertNil(memory.status("issue-topic", direction: forward, at: start).lastExposure)
        let now = start.addingTimeInterval(4)
        memory.review("issue-periodical", direction: reverse, correct: false, at: now, day: start, eligible: true)
        let other = memory.status("issue-periodical", direction: reverse, at: now)
        XCTAssertNil(other.probability)
        XCTAssertEqual(other.lastExposure, now)
        let later = start.addingTimeInterval(86400)
        memory.review("issue-periodical", direction: forward, correct: false, at: later, day: later, eligible: false)
        let ungraded = memory.status("issue-periodical", direction: forward, at: later)
        XCTAssertEqual(ungraded.lastExposure, later)
        XCTAssertEqual(ungraded.lastReview, start)
        XCTAssertEqual(ungraded.due, graded.due)
        XCTAssertNil(ungraded.lastDelayedCorrect)
    }

    func testSpacedSameDayRemediationCanRecoverOnceWithoutDelayedCredit() throws {
        var memory = MemoryModel()
        memory.review("x", direction: forward, correct: false, at: start, day: start, eligible: true)
        let due = try XCTUnwrap(memory.status("x", direction: forward, at: start).due)
        XCTAssertEqual(due.timeIntervalSince(start) / 86400, 0.212, accuracy: 0.0001)
        for (i, others) in [["a", "b", "b"], ["a", "b", "c"], ["c", "b", "a"]].enumerated() {
            let now = start.addingTimeInterval(1800 * Double(i + 1))
            for id in others { memory.expose(id, at: now.addingTimeInterval(-60)) }
            memory.review("x", direction: forward, correct: true, at: now, day: start, eligible: true)
            let result = memory.status("x", direction: forward, at: now)
            XCTAssertEqual(result.lastReview, i == 0 ? start : start.addingTimeInterval(3600))
            XCTAssertEqual(result.delayedSuccesses, 0)
            XCTAssertNil(result.lastDelayedCorrect)
        }
    }

    func testPresentationSpacingSurvivesExpiredLookupsWithoutBypassingThePause() throws {
        let shown = start.addingTimeInterval(600)
        var original = MemoryModel()
        original.expose("borrow", at: start)
        var replay = original
        for id in ["a", "b", "b"] { original.expose(id, at: start.addingTimeInterval(1)) }
        let tooFew = original.hasSpacing("borrow")
        XCTAssertFalse(tooFew)
        original.expose("c", at: start.addingTimeInterval(2))
        let spaced = original.hasSpacing("borrow")
        XCTAssertTrue(spaced)
        var changed = original
        changed.review("borrow", direction: forward, correct: true, at: shown, day: start,
                       eligible: true, spacedAtPresentation: tooFew)
        XCTAssertNil(changed.status("borrow", direction: forward, at: shown).due)

        var early = replay
        early.review("borrow", direction: forward, correct: true, at: shown, day: start, eligible: true,
                     presentedAt: shown.addingTimeInterval(-1), spacedAtPresentation: spaced)
        XCTAssertNil(early.status("borrow", direction: forward, at: shown).due)
        original.review("borrow", direction: forward, correct: true, at: shown, day: start, eligible: true)
        let due = try XCTUnwrap(original.status("borrow", direction: forward, at: shown).due)
        XCTAssertFalse(replay.hasSpacing("borrow"))
        replay.review("borrow", direction: forward, correct: true, at: shown, day: start, eligible: true,
                      spacedAtPresentation: spaced)
        XCTAssertEqual(replay.status("borrow", direction: forward, at: shown).due, due)
    }

    func testDayBoundaryDoesNotWashAwayExposureOrInflateNextInterval() throws {
        var memory = MemoryModel()
        let boundary = try Date("2026-03-08T04:00:00-04:00", strategy: .iso8601)
        let yesterday = try Date("2026-03-07T04:00:00-05:00", strategy: .iso8601)
        let ancient = yesterday.addingTimeInterval(-60 * 86400)
        memory.review("x", direction: forward, correct: true, at: ancient, day: ancient, eligible: true)
        memory.expose("x", at: yesterday)
        memory.review("x", direction: forward, correct: true, at: boundary, day: boundary, eligible: true)
        XCTAssertNil(memory.status("x", direction: forward, at: boundary).lastDelayedCorrect)
        let tomorrow = boundary.addingTimeInterval(86400)
        memory.review("x", direction: forward, correct: true, at: tomorrow, day: tomorrow, eligible: true)
        let status = memory.status("x", direction: forward, at: tomorrow)
        XCTAssertEqual(status.delayedSuccesses, 1)
        XCTAssertLessThan(try XCTUnwrap(status.due).timeIntervalSince(tomorrow), 12 * 86400)
    }

    func testSecondGoodReviewUsesWholeElapsedDays() throws {
        // FSRS-6 Good → Good, at 90% retention. Before 24h there is no independent review.
        let cases: [(TimeInterval, Double)] = [
            (86399, 2.3065), (86400, 7.3153), (86401, 7.3153), (42 * 3600, 7.3153),
            (172799, 7.3153), (172800, 10.9643), (172801, 10.9643)
        ]
        for (seconds, interval) in cases {
            var memory = MemoryModel()
            memory.review("x", direction: forward, correct: true, at: start, day: start, eligible: true)
            let now = start.addingTimeInterval(seconds)
            memory.review("x", direction: forward, correct: true, at: now, day: now, eligible: true)
            let due = try XCTUnwrap(memory.status("x", direction: forward, at: now).due)
            XCTAssertEqual(due.timeIntervalSince(seconds < 86400 ? start : now) / 86400,
                           interval, accuracy: 0.0001, "gap \(seconds)s")
        }
    }

    func testWaitingForOptionsCannotCreateADelayedProbe() {
        var memory = MemoryModel()
        memory.expose("x", at: start)
        let shown = start.addingTimeInterval(86399)
        let answer = shown.addingTimeInterval(4)
        memory.review("x", direction: forward, correct: true, at: answer, day: shown,
                      eligible: true, presentedAt: shown)
        let result = memory.status("x", direction: forward, at: answer)
        XCTAssertNil(result.lastDelayedCorrect)
        XCTAssertNil(result.lastReview)
        XCTAssertEqual(result.lastExposure, answer)
    }

    func testStabilityRequiresMultipleDelayedSuccessesAndALongLagAndIsLostOnFailure() {
        var memory = MemoryModel()
        for day in [0, 7, 8, 9] {
            let now = start.addingTimeInterval(Double(day) * 86400)
            memory.review("early", direction: forward, correct: true, at: now, day: now, eligible: true)
            if day > 0 {
                XCTAssertEqual(memory.status("early", direction: forward, at: now).label,
                               day == 9 ? "目前穩定" : "基礎已驗證", "day \(day)")
            }
        }
        for (days, label) in [(0, "學習中（未驗證）"), (1, "基礎已驗證"), (2, "基礎已驗證"),
                              (3, "基礎已驗證"), (10, "目前穩定"), (11, "需要加強")] {
            let now = start.addingTimeInterval(Double(days) * 86400)
            memory.review("x", direction: forward, correct: days < 11, at: now, day: now, eligible: true)
            let result = memory.status("x", direction: forward, at: now)
            XCTAssertEqual(result.label, label)
            if days == 11 {
                XCTAssertEqual(result.lastDelayedCorrect, false)
                XCTAssertEqual(result.delayedSuccesses, 0)
            }
        }
    }
}
