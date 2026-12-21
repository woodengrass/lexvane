import XCTest
@testable import Lexvane

final class PersonalizationTests: XCTestCase {
    func testWholeOrderCannotLoseAtHalfTimeAndWinFromLocalSwaps() throws {
        let ids = (0..<64).map { "item\($0)" }
        let candidate = (0..<16).reversed().flatMap { group in
            [1, 0, 2, 3].map { ids[group * 4 + $0] }
        }
        func evaluate(reverse: Bool) throws -> DynamicRetention.Comparison {
            var retention = DynamicRetention()
            for day in [0, 2] {
                let start = date(day)
                let encoded = try JSONEncoder().encode(RetentionPlan.make(words: [], memory: MemoryModel(), exams: [],
                    diagnostics: [], seen: [:], at: start, budget: 640, costs: [:]))
                var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
                json["fixed"] = ids
                json["candidate"] = candidate
                json["scopeCount"] = ids.count
                json["calibrated"] = true
                json["ratios"] = Dictionary(uniqueKeysWithValues: ids.map { ($0, ["forward": 1, "reverse": 1]) })
                json["change"] = ["count": 64, "total": 0, "maximum": 0]
                let plan = try JSONDecoder().decode(RetentionPlan.self, from: JSONSerialization.data(withJSONObject: json))
                retention.begin(plan, day: start)
                for id in ids {
                    retention.complete(MemoryKey(id: id, direction: direction), at: start, day: start, seconds: 10, stability: 1)
                }
                for i in reverse ? Array(ids.indices.reversed()) : Array(ids.indices) {
                    retention.observe(MemoryKey(id: ids[i], direction: direction), day: date(day + 1),
                                      correct: i < 32 ? i % 4 == 1 || i % 4 == 2 : i % 4 == 0)
                }
            }
            return retention.summary
        }
        let result = try evaluate(reverse: false)
        XCTAssertEqual(result, try evaluate(reverse: true))
        XCTAssertEqual(result.fixed.correct, 32)
        XCTAssertEqual(result.dynamic.correct, 16)
        XCTAssertEqual(result.reason, .noGain)
    }

    func testChoiceCalibrationRequiresFutureEvidenceAndExpires() {
        var memory = MemoryModel()
        func cohort(_ index: Int, correct: Bool) {
            for n in 0..<16 {
                let id = "\(index)-\(n)"
                let first = date(2 * index), second = date(2 * index + 1)
                memory.review(id, direction: direction, correct: true, at: first, day: first, eligible: true, choices: 4)
                memory.review(id, direction: direction, correct: correct, at: second, day: second, eligible: true, choices: 4)
            }
        }
        func offset(_ day: Int) -> Double { memory.calibrationOffset(at: date(day)) }
        for index in 0..<4 { cohort(index, correct: false) }
        XCTAssertEqual(offset(7), 0)
        let frozen = memory
        for index in 4..<8 { cohort(index, correct: false) }
        XCTAssertGreaterThan(offset(15), 0)
        XCTAssertEqual(memory.target("0-0", direction: direction, at: date(15), daysLeft: nil, load: 1), 0.9)
        XCTAssertEqual(offset(110), 0)
        memory = frozen
        for index in 4..<8 { cohort(index, correct: true) }
        XCTAssertEqual(offset(15), 0)
    }

    private let direction = Exercise.Direction.englishToChinese

    private func date(_ day: Int) -> Date {
        Date(timeIntervalSince1970: 1_800_000_000 + Double(day) * 86400)
    }

    // Fresh senses each time: predictions for the second review only depend on
    // the initial stability, so switching the future labels reverses the gain.
    private func batch(_ memory: inout MemoryModel, _ index: Int, correct: Bool) {
        for day in [2 * index, 2 * index + 1] {
            for i in 0..<16 {
                memory.review("\(index):\(i)", direction: direction, correct: day == 2 * index || correct,
                              at: date(day), day: date(day), eligible: true)
            }
        }
    }

    func testFitFreezesBeforeFutureValidationAndFallsBackWhenItStopsWinning() throws {
        var memory = MemoryModel()
        for index in 0..<4 { batch(&memory, index, correct: false) }
        let frozen = memory.snapshot
        XCTAssertEqual(frozen.fit.reason, .awaitingValidation)
        XCTAssertEqual(frozen.fit.frozenAt, date(7))
        XCTAssertEqual(frozen.fit.validationCount, 0)
        XCTAssertEqual(frozen.parameters, FSRS6.baseline.weights)
        var opposite = memory
        var forecast = memory
        forecast.simulation = true
        let oldDue = memory.status("0:0", direction: direction, at: date(7)).due
        for index in 4..<6 {
            batch(&memory, index, correct: false)
            batch(&opposite, index, correct: true)
            batch(&forecast, index, correct: false)
        }
        XCTAssertEqual(forecast.snapshot, frozen)
        XCTAssertEqual(memory.snapshot.fit.candidate, frozen.fit.candidate)
        XCTAssertEqual(opposite.snapshot.fit.candidate, frozen.fit.candidate)
        XCTAssertEqual(opposite.snapshot.fit.reason, .noGain)
        XCTAssertEqual(opposite.snapshot.parameters, frozen.parameters)
        let adopted = memory.snapshot
        XCTAssertEqual(adopted.fit.reason, .adopted)
        XCTAssertEqual(adopted.fit.validationCount, 32)
        XCTAssertLessThan(adopted.fit.candidateError, adopted.fit.baselineError)
        XCTAssertLessThan(adopted.parameters[2], frozen.parameters[2])
        XCTAssertEqual(oldDue, memory.status("0:0", direction: direction, at: date(11)).due)
        XCTAssertEqual(adopted.retention.reason, .insufficientData)
        XCTAssertEqual(memory.target("0:0", direction: direction, at: date(11), daysLeft: 1, load: 2), 0.9)
        let data = try JSONEncoder().encode(adopted)
        XCTAssertEqual(try JSONDecoder().decode(MemorySnapshot.self, from: data), adopted)
        let expiry = try XCTUnwrap(adopted.fit.validUntil)
        XCTAssertEqual(memory.snapshot(at: expiry), adopted)
        let expired = memory.snapshot(at: expiry.addingTimeInterval(1))
        XCTAssertEqual(expired.fit.reason, .insufficientData)
        XCTAssertEqual(expired.parameters, frozen.parameters)
        XCTAssertEqual(memory.snapshot, adopted)
        var stale = memory
        stale.review("new", direction: direction, correct: true, at: date(120), day: date(120), eligible: true)
        XCTAssertEqual(stale.snapshot.fit.reason, .insufficientData)
        XCTAssertEqual(stale.snapshot.parameters, frozen.parameters)
        for index in 6..<12 { batch(&memory, index, correct: index >= 10) }
        XCTAssertEqual(memory.snapshot.fit.reason, .noGain)
        XCTAssertEqual(memory.snapshot.parameters, frozen.parameters)
        XCTAssertEqual(memory.status("11:0", direction: direction, at: date(24)).lastReview, date(23))
    }

    func testScheduleChangesCheckMeanAndOutliersSeparately() {
        var changes = ScheduleChange()
        for _ in 0..<5 { changes.add(old: 10, proposed: 10.5) }
        XCTAssertTrue(changes.stable)
        changes.add(old: 10, proposed: 7.9)
        XCTAssertFalse(changes.stable)
        var broad = ScheduleChange()
        broad.add(old: 10, proposed: 11.1)
        XCTAssertFalse(broad.stable)
    }

    func testFitRejectsAPredictiveGainThatWouldMoveExistingIntervalsTooFar() {
        var memory = MemoryModel()
        for index in [0, 1, 4, 10, 24, 44, 80] {
            for i in 0..<16 {
                memory.review(String(i), direction: direction, correct: true,
                              at: date(index), day: date(index), eligible: true)
            }
        }
        let result = memory.snapshot
        XCTAssertLessThan(result.fit.candidateError, result.fit.baselineError)
        XCTAssertFalse(result.fit.change.stable)
        XCTAssertEqual(result.fit.reason, .unstable)
        XCTAssertEqual(result.parameters, FSRS6.baseline.weights)
    }

    private func entries(_ start: Int) -> [StudyWord] {
        (0..<32).map { i in
            StudyWord(id: "w\(start):\(i)", word: "w\(i)", aliases: [], partOfSpeech: "n.",
                      meaning: "\(i)", example: "", translation: "")
        }
    }

    func testExtremeLoadCannotAbruptlyThinMaintenance() {
        var memory = MemoryModel()
        for day in 0..<10 {
            let words = entries(day / 5)
            if day % 5 == 3 {
                let costs = Dictionary(uniqueKeysWithValues: words.map { ($0.id, 10.0) })
                let plan = RetentionPlan.make(words: words, memory: memory, exams: [], diagnostics: [],
                                              seen: [:], at: date(day), budget: 32, costs: costs)
                memory.beginComparison(plan, day: date(day))
            }
            for word in words {
                memory.review(word.id, direction: direction, correct: true,
                              at: date(day), day: date(day), eligible: true)
                if day % 5 == 3 {
                    memory.finishActivity(word.id, direction: direction, at: date(day), day: date(day), seconds: 10)
                }
            }
        }
        let result = memory.snapshot.retention
        XCTAssertGreaterThan(result.change.maximum, 0.2)
        XCTAssertEqual(result.reason, .unstable)
        XCTAssertEqual(memory.target("w1:0", direction: direction, at: date(10), daysLeft: nil, load: 10), 0.9)
    }

    func testAWinningPrefixCannotBeAdoptedWhenItsIntervalChangeWouldBeRejectedAtUse() throws {
        var memory = MemoryModel()
        for start in [0, 30] {
            let words = entries(start)
            let expensive = entries(start + 1)[0]
            // Equal S/D, but only the first half has two delayed successes in
            // both directions. A high load would defer just that half.
            for word in words.prefix(16) { memory.expose(word.id, at: date(start)) }
            for day in 1...4 {
                let at = date(start + day)
                for word in words + [expensive] where day <= 2 || word.id != expensive.id {
                    memory.review(word.id, direction: day.isMultiple(of: 2) ? .chineseToEnglish : direction,
                                  correct: true, at: at, day: at, eligible: true)
                }
            }
            let first = memory.status(words[0].id, direction: direction, at: date(start + 4))
            let at = try XCTUnwrap(first.due).addingTimeInterval(3600)
            var costs = Dictionary(uniqueKeysWithValues: words.map { ($0.id, 10.0) })
            costs[expensive.id] = 480
            let seen = Dictionary(uniqueKeysWithValues: words.prefix(16).map { ($0.id, 1) })
            let plan = RetentionPlan.make(words: words + [expensive], memory: memory, exams: [], diagnostics: [],
                                          seen: seen, at: at, budget: 320, costs: costs)
            XCTAssertEqual(plan.load, 4)
            memory.beginComparison(plan, day: at)
            for word in words {
                memory.review(word.id, direction: direction, correct: true, at: at, day: at,
                              eligible: true, load: plan.load)
                memory.finishActivity(word.id, direction: direction, at: at, day: at, seconds: 10)
            }
            let next = at.addingTimeInterval(86400)
            for (i, word) in words.enumerated() {
                memory.review(word.id, direction: direction, correct: i >= 16, at: next, day: next, eligible: true)
            }
        }
        let result = memory.snapshot.retention
        XCTAssertEqual(result.fixed.correct, 0)
        XCTAssertEqual(result.dynamic.correct, 32)
        XCTAssertGreaterThan(result.change.maximum, 0.1)
        XCTAssertLessThan(result.change.maximum, 0.2)
        XCTAssertLessThan(result.change.mean, 0.1)
        XCTAssertEqual(result.reason, .unstable, "\(result)")
    }

    func testBudgetChangeCancelsCurrentCollectionButKeepsEarlierFollowUp() {
        let words = Array(entries(0).prefix(2))
        var memory = MemoryModel()
        for word in words {
            memory.review(word.id, direction: direction, correct: true, at: date(0), day: date(0), eligible: true)
        }
        let costs = Dictionary(uniqueKeysWithValues: words.map { ($0.id, 10.0) })
        let plan = RetentionPlan.make(words: words, memory: memory, exams: [], diagnostics: [],
                                      seen: [:], at: date(1), budget: 20, costs: costs)
        memory.beginComparison(plan, day: date(1))
        for word in words {
            memory.review(word.id, direction: direction, correct: true, at: date(1), day: date(1), eligible: true)
            memory.finishActivity(word.id, direction: direction, at: date(1), day: date(1), seconds: 10)
        }
        var cancelled = memory
        cancelled.cancelComparison(on: date(1))
        let next = RetentionPlan.make(words: words, memory: memory, exams: [], diagnostics: [],
                                      seen: [:], at: date(2), budget: 10, costs: costs)
        memory.beginComparison(next, day: date(2))
        memory.cancelComparison(on: date(2))
        for word in words {
            memory.review(word.id, direction: direction, correct: true, at: date(2), day: date(2), eligible: true)
            cancelled.review(word.id, direction: direction, correct: true, at: date(2), day: date(2), eligible: true)
        }
        XCTAssertEqual(cancelled.snapshot.retention.days, 0)
        XCTAssertEqual(memory.snapshot.retention.days, 1)
        XCTAssertEqual(memory.snapshot.retention.fixed.seconds, 10)
    }

    // The older group is just above the planner's 80% failure threshold.
    // With both directions tested, the candidate raises that threshold enough
    // to outrank the first group's two extra intervening steps.
    private func comparison(_ memory: inout MemoryModel, start: Int, win: Bool, identical: Bool = false,
                            oneSided: Bool = false, allCorrect: Bool = false, missingCost: Bool = false) {
        let words = entries(start)
        let day = date(start + 29)
        let later = date(start + 30)
        var seen: [String: Int] = [:]
        var items = (0..<8).map { ExamItem(term: "missing\($0)", wordID: nil) }
        let scale = memory.snapshot(at: day).parameters[2] / FSRS6.baseline.weights[2]
        if identical {
            items += words.suffix(16).map { ExamItem(term: $0.word, wordID: $0.id) }
            for (i, word) in words.enumerated() {
                let first = date(start + i / 16)
                memory.review(word.id, direction: direction, correct: true, at: first, day: first, eligible: true)
            }
        } else {
            for i in words.indices.reversed() {
                let first = day.addingTimeInterval(-(i >= 16 ? 7.6 : 5) * scale * 86400)
                memory.review(words[i].id, direction: direction, correct: true, at: first, day: first, eligible: true)
                seen[words[i].id] = i >= 16 ? 0 : 2
            }
            for word in words {
                memory.review(word.id, direction: .chineseToEnglish, correct: true,
                              at: date(start + 27), day: date(start + 27), eligible: true)
            }
        }
        let exam = StudyExam(id: UUID(), name: "quiz", deadline: date(start + 31), timeZoneID: "UTC", items: items)
        let costs = Dictionary(uniqueKeysWithValues: words.map { ($0.id, 9.0) })
        func order(_ fixed: Bool) -> [String] {
            var planner = LearningPlanner()
            planner.fixedTarget = fixed
            planner.candidateTarget = !fixed
            return planner.decisions(words: words, memory: memory, exams: [exam], diagnostics: [],
                                     seen: seen, at: day, budget: 320, costs: costs).map(\.id)
        }
        let fixed = order(true), candidate = order(false)
        if identical {
            XCTAssertEqual(fixed.prefix(16), candidate.prefix(16))
        } else {
            XCTAssertEqual(Set(fixed.prefix(16)), Set(words.prefix(16).map(\.id)))
            XCTAssertEqual(Set(candidate.prefix(16)), Set(words.suffix(16).map(\.id)))
        }
        let plan = RetentionPlan.make(words: words, memory: memory, exams: [exam], diagnostics: [],
                                      seen: seen, at: day, budget: 320, costs: costs)
        memory.beginComparison(plan, day: day)
        for (i, word) in words.enumerated() {
            memory.review(word.id, direction: direction, correct: true, at: day, day: day, eligible: true,
                          seconds: 6, budget: 320, load: plan.load)
            if !missingCost || i != 0 {
                memory.finishActivity(word.id, direction: direction, at: day, day: day, seconds: 10)
            }
        }
        for (i, word) in words.enumerated() where !oneSided || i >= 16 {
            memory.review(word.id, direction: direction, correct: allCorrect || (i >= 16) == win,
                          at: later, day: later, eligible: true)
        }
    }

    func testIdenticalPlannerPrefixesCannotWinFromDifferentShadowScoring() {
        var memory = MemoryModel()
        comparison(&memory, start: 0, win: true, identical: true)
        comparison(&memory, start: 31, win: true, identical: true)
        XCTAssertEqual(memory.snapshot.retention.reason, .noGain)
        XCTAssertEqual(memory.snapshot.retention.fixed.correct, memory.snapshot.retention.dynamic.correct)
    }

    func testOneSidedFollowUpCannotWinWhenEveryObservedAnswerIsCorrect() {
        var memory = MemoryModel()
        for batch in 0..<4 {
            comparison(&memory, start: batch * 31, win: true, oneSided: batch < 2, allCorrect: true)
        }
        let summary = memory.snapshot.retention
        XCTAssertEqual(summary.days, 2)
        XCTAssertEqual(summary.fixed.covered, summary.dynamic.covered)
        XCTAssertEqual(summary.reason, .noGain)
    }

    func testMissingCompletionCostInvalidatesThePair() {
        var memory = MemoryModel()
        comparison(&memory, start: 0, win: true, missingCost: true)
        comparison(&memory, start: 31, win: true, missingCost: true)
        XCTAssertEqual(memory.snapshot.retention.reason, .insufficientData)
        XCTAssertEqual(memory.snapshot.retention.days, 0)
    }

    func testBoundedTargetsRequireTimedGainsAndReturnToBaselineOnReversal() throws {
        var memory = MemoryModel()
        for i in 0..<128 {
            let id = "history-\(i)"
            memory.review(id, direction: direction, correct: true, at: date(-2), day: date(-2), eligible: true, choices: 4)
            memory.review(id, direction: direction, correct: i % 4 != 0, at: date(-1), day: date(-1), eligible: true, choices: 4)
        }
        comparison(&memory, start: 0, win: true)
        XCTAssertFalse(memory.useBoundedTargets(at: date(30)))
        comparison(&memory, start: 31, win: true)
        let result = memory.snapshot.retention
        XCTAssertTrue(memory.useBoundedTargets(at: date(61)))
        XCTAssertEqual(result.fixed.seconds, result.dynamic.seconds)
        XCTAssertEqual(result.fixed.covered, result.dynamic.covered)
        XCTAssertGreaterThan(result.dynamic.correct, result.fixed.correct)
        func interval(_ load: Double) throws -> TimeInterval {
            var copy = memory
            copy.review("w31:20", direction: direction, correct: true, at: date(62), day: date(62),
                        eligible: true, load: load, choices: 4)
            return try XCTUnwrap(copy.status("w31:20", direction: direction, at: date(62)).due).timeIntervalSince(date(62))
        }
        let ordinary = try interval(1), crowded = try interval(10)
        XCTAssertGreaterThan(crowded, ordinary)
        XCTAssertLessThanOrEqual(crowded, ordinary * 1.1)
        comparison(&memory, start: 62, win: false)
        comparison(&memory, start: 93, win: false)
        XCTAssertFalse(memory.useBoundedTargets(at: date(123)))
        XCTAssertEqual(memory.target("w93:20", direction: direction, at: date(123), daysLeft: 1, load: 1), 0.9)
    }

    func testDynamicRetentionComparesSameTimedScopeAndLaterProbesIndependentlyOfFit() {
        var memory = MemoryModel()
        comparison(&memory, start: 0, win: true)
        XCTAssertEqual(memory.target("w0:20", direction: direction, at: date(30), daysLeft: 1, load: 1), 0.9)
        comparison(&memory, start: 31, win: true)
        let comparisonResult = memory.snapshot.retention
        XCTAssertEqual(comparisonResult.reason, .adopted)
        XCTAssertEqual(comparisonResult.scope, 80)
        XCTAssertEqual(comparisonResult.fixed.seconds, 320)
        XCTAssertEqual(comparisonResult.dynamic.seconds, comparisonResult.fixed.seconds)
        XCTAssertEqual(comparisonResult.dynamic.covered, 32)
        XCTAssertEqual(comparisonResult.fixed.covered, 32)
        XCTAssertEqual(comparisonResult.fixed.correct, 0)
        XCTAssertEqual(comparisonResult.dynamic.correct, 32)
        XCTAssertGreaterThan(comparisonResult.fixed.dailyLoad, 0)
        XCTAssertLessThanOrEqual(comparisonResult.dynamic.dailyLoad, comparisonResult.fixed.dailyLoad * 1.1)
        XCTAssertLessThanOrEqual(comparisonResult.change.mean, 0.1)
        XCTAssertLessThanOrEqual(comparisonResult.change.maximum, 0.2)
        XCTAssertGreaterThan(memory.target("w31:20", direction: direction, at: date(61), daysLeft: 1, load: 1), 0.9)
        XCTAssertLessThan(memory.target("w31:20", direction: direction, at: date(61), daysLeft: nil, load: 2), 0.9)
        XCTAssertGreaterThanOrEqual(memory.target("w31:20", direction: .chineseToEnglish, at: date(61),
                                                  daysLeft: nil, load: 2), 0.9)
        XCTAssertEqual(memory.target("w31:20", direction: direction, at: date(160), daysLeft: 1, load: 1), 0.9)
        XCTAssertEqual(memory.snapshot(at: date(160)).retention.reason, .insufficientData)
        XCTAssertEqual(memory.snapshot(at: date(61)).retention, comparisonResult)
        func due(load: Double) -> Date? {
            var copy = memory
            copy.review("w31:20", direction: direction, correct: true, at: date(62), day: date(62),
                        eligible: true, load: load)
            return copy.status("w31:20", direction: direction, at: date(62)).due
        }
        XCTAssertLessThan(due(load: 1) ?? .distantFuture, due(load: 2) ?? .distantPast)
        comparison(&memory, start: 62, win: false)
        comparison(&memory, start: 93, win: false)
        XCTAssertEqual(memory.snapshot.retention.reason, .noGain)
        XCTAssertEqual(memory.target("w93:20", direction: direction, at: date(123), daysLeft: 1, load: 1), 0.9)
    }
}

final class ChoiceDelayExperimentTests: XCTestCase {
    private typealias Trial = (id: String, delay: Int, block: Int)
    private let direction = Exercise.Direction.englishToChinese

    private func day(_ n: Int) -> Date {
        Date(timeIntervalSince1970: 1_800_000_000 + Double(n) * 86400)
    }

    private func presentation(_ i: Int) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, UInt8(i >> 8), UInt8(truncatingIfNeeded: i)))
    }

    private func draws(_ experiment: ChoiceDelayExperiment, at date: Date) -> [Int] {
        (0..<10).map { experiment.assigned(at: date, id: presentation($0)) }
    }

    private func warmUp(_ count: Int = 20) -> ChoiceDelayExperiment {
        var experiment = ChoiceDelayExperiment()
        for i in 0..<count {
            experiment.observe(id: "warm\(i)", direction: direction, at: day(-1), assigned: 3,
                               correct: true, choices: 4, seconds: 7, early: false, eligible: true)
        }
        return experiment
    }

    func testOnlyDelayedAnswersAdvanceWarmUpAndPresentationDrawsSurviveRestore() throws {
        var experiment = warmUp(19)
        experiment.observe(id: "ordinary", direction: direction, at: day(0), assigned: nil,
                           correct: true, choices: 4, seconds: 5, early: false, eligible: true)
        XCTAssertEqual(draws(experiment, at: day(0)), Array(repeating: 3, count: 10))
        experiment.observe(id: "last", direction: direction, at: day(0), assigned: 3,
                           correct: true, choices: 4, seconds: 2, early: true, eligible: true)
        let sample = draws(experiment, at: day(0))
        XCTAssertEqual(sample.sorted(), [2, 3, 3, 3, 3, 3, 3, 3, 3, 4])
        let restored = try JSONDecoder().decode(ChoiceDelayExperiment.self, from: JSONEncoder().encode(experiment))
        XCTAssertEqual(draws(restored, at: day(0)), sample)
    }

    private func enroll(_ experiment: inout ChoiceDelayExperiment, on n: Int,
                        seconds: (Int) -> Double? = { $0 == 2 ? 5 : 7 }) -> [Trial] {
        (0..<480).map { i in
            let id = "\(n):\(i)"
            let delay = experiment.assigned(at: day(n), id: presentation(i))
            experiment.observe(id: id, direction: direction, at: day(n), assigned: delay,
                               correct: false, choices: 4, seconds: seconds(delay), early: delay == 2, eligible: false)
            return (id, delay, i / 10)
        }
    }

    private func probe(_ experiment: inout ChoiceDelayExperiment, _ trials: [Trial], at date: Date,
                       reverse: Bool = false, eligible: Bool = true, choices: (Int) -> Int = { _ in 4 },
                       correct: (Trial) -> Bool = { _ in true }) {
        for trial in trials {
            experiment.observe(id: trial.id, direction: reverse ? .chineseToEnglish : direction,
                               at: date, assigned: nil, correct: correct(trial), choices: choices(trial.delay),
                               seconds: nil, early: false, eligible: eligible)
        }
    }

    func testEarlyRevealsCanWinOnActualCostOnlyAfterReplicationAndLoseOnRecallOrExpiry() throws {
        var experiment = warmUp()
        let first = enroll(&experiment, on: 0)
        probe(&experiment, first, at: day(1))
        XCTAssertEqual(experiment.preferred(at: day(1)), 3)
        let second = enroll(&experiment, on: 2)
        experiment = try JSONDecoder().decode(ChoiceDelayExperiment.self, from: JSONEncoder().encode(experiment))
        probe(&experiment, second, at: day(16))
        XCTAssertEqual(experiment.preferred(at: day(16)), 2)
        XCTAssertEqual(draws(experiment, at: day(16)).sorted(), [2, 2, 2, 2, 2, 2, 2, 2, 3, 4])
        XCTAssertEqual(experiment.preferred(at: day(107)), 3)

        let reversal = enroll(&experiment, on: 17)
        probe(&experiment, reversal, at: day(18), correct: { $0.delay != 2 || !$0.block.isMultiple(of: 12) })
        XCTAssertEqual(experiment.preferred(at: day(18)), 3)
    }

    func testLongerCanWinAfterCorrectingForDifferentGuessRatesAtEqualRawAccuracy() {
        var experiment = warmUp()
        for n in [0, 2] {
            let trials = enroll(&experiment, on: n) { $0 == 4 ? 8 : 7 }
            probe(&experiment, trials, at: day(n + 1), choices: { $0 == 4 ? 4 : 2 },
                  correct: { $0.block.isMultiple(of: 2) })
        }
        XCTAssertEqual(experiment.preferred(at: day(3)), 4)
        XCTAssertEqual(draws(experiment, at: day(3)).sorted(), [2, 3, 4, 4, 4, 4, 4, 4, 4, 4])
    }

    func testInterveningExposureConsumesTheOnlyChanceToMeasureEachSense() {
        var experiment = warmUp()
        let first = enroll(&experiment, on: 0)
        probe(&experiment, first, at: day(1))
        let second = enroll(&experiment, on: 2)
        let fast = second.filter { $0.delay == 2 }
        func result(_ interrupt: (inout ChoiceDelayExperiment) -> Void) -> Int {
            var copy = experiment
            interrupt(&copy)
            probe(&copy, second, at: day(4))
            return copy.preferred(at: day(4))
        }
        XCTAssertEqual(result { _ in }, 2)
        XCTAssertEqual(result { copy in
            for item in fast { copy.expose(item.id) }
        }, 3)
        XCTAssertEqual(result { probe(&$0, fast, at: day(3).addingTimeInterval(-1)) }, 3)
        XCTAssertEqual(result { probe(&$0, fast, at: day(3), reverse: true) }, 3)
        XCTAssertEqual(result { probe(&$0, fast, at: day(3), eligible: false) }, 3)
        XCTAssertEqual(result { probe(&$0, fast, at: day(3), choices: { _ in 1 }) }, 3)
        probe(&experiment, second, at: day(16).addingTimeInterval(1))
        XCTAssertEqual(experiment.preferred(at: day(17)), 3)
    }

    func testShorteningRequiresReliableTimeSavingsAndBalancedFollowUp() {
        func result(seconds: (Int) -> Double?, keep: (Trial) -> Bool = { _ in true }) -> Int {
            var experiment = warmUp()
            for n in [0, 16] {
                let trials = enroll(&experiment, on: n, seconds: seconds)
                probe(&experiment, trials.filter(keep), at: day(n + 1))
                probe(&experiment, trials.filter { !keep($0) }, at: day(n + 15))
            }
            return experiment.preferred(at: day(31))
        }
        let faster: (Int) -> Double? = { $0 == 2 ? 5 : 7 }
        XCTAssertEqual(result(seconds: faster), 2)
        XCTAssertEqual(result(seconds: { _ in 7 }), 3)
        XCTAssertEqual(result(seconds: { $0 == 2 ? nil : 7 }), 3)
        var slow = false
        XCTAssertEqual(result(seconds: { delay in
            guard delay == 2 else { return 7 }
            slow.toggle()
            return slow ? 11 : 1
        }), 3)
        XCTAssertEqual(result(seconds: faster) { $0.delay != 2 || $0.block < 24 }, 3)
        XCTAssertEqual(result(seconds: faster) { $0.block < 8 }, 3)
    }

    func testEqualFollowUpRatesCannotRuleOutOppositeOutcomesAmongMissingProbes() {
        var experiment = warmUp()
        for n in [0, 16] {
            let trials = enroll(&experiment, on: n) { Double($0 + 3) }
            // Per batch: 32/32 out of 48 vs 216/256 out of 384. If all missing
            // short probes fail and all missing controls pass, the lead reverses.
            probe(&experiment, trials.filter { $0.block < 32 }, at: day(n + 1), correct: {
                $0.delay == 2 || ($0.delay == 3 && $0.block < 27)
            })
            probe(&experiment, trials.filter { $0.block >= 32 }, at: day(n + 15))
        }
        XCTAssertEqual(experiment.preferred(at: day(31)), 3)
    }

    func testStrongEvidenceSurvivesOneMissingProbePer480AtBothStudyVolumes() {
        for (daily, winner) in [(12, 2), (80, 2), (12, 4), (80, 4)] {
            var experiment = warmUp()
            var yesterday: [Trial] = []
            for n in 0..<100 {
                probe(&experiment, yesterday, at: day(n), correct: {
                    $0.delay == winner || ($0.delay == 3 && !$0.block.isMultiple(of: 3))
                })
                yesterday.removeAll()
                for i in (daily * n)..<(daily * (n + 1)) {
                    let delay = experiment.assigned(at: day(n), id: presentation(i))
                    experiment.observe(id: String(i), direction: direction, at: day(n), assigned: delay,
                                       correct: true, choices: 4, seconds: Double(delay + 3), early: false, eligible: true)
                    if !(i + 1).isMultiple(of: 480) { yesterday.append((String(i), delay, i / 10)) }
                }
            }
            XCTAssertEqual(experiment.preferred(at: day(100)), winner, "\(daily) delayed choices per day")
        }
    }
}
