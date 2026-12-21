import XCTest
@testable import Lexvane

final class InsightsTests: XCTestCase {
    private var calendar: DailyPlan {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return DailyPlan(calendar: calendar, dayStartHour: 0)
    }

    private func day(_ index: Int) -> Date {
        Date(timeIntervalSinceReferenceDate: Double(index) * 86_400)
    }

    func testPromptCountsDistinctStudyDaysWithinWindowAndHonorsDismissal() {
        var history = StudyInsights()
        for i in [0, 1, 13, 13] {
            history.open("issue", at: day(i), day: day(i))
        }
        XCTAssertTrue(history.shouldSuggest("issue", on: day(13)))
        XCTAssertFalse(history.shouldSuggest("issue", on: day(14)))
        history.apply(.dismissLookup("issue", day(13)))
        for i in 40...42 {
            history.open("issue", at: day(i), day: day(i))
            history.open("other", at: day(i), day: day(i))
        }
        XCTAssertTrue(history.shouldSuggest("other", on: day(42)))
        XCTAssertFalse(history.shouldSuggest("issue", on: day(42)))
        XCTAssertTrue(history.shouldSuggest("issue", on: day(43)))
        history.open("new", at: day(132), day: day(132))
        XCTAssertFalse(history.shouldSuggest("issue", on: day(43)))
    }

    func testOneDiagnosticWaitsForLatestExposureAndIndependentReviewResolvesIt() {
        var history = StudyInsights()
        history.open("later", at: day(0), day: day(0), enrolled: false)
        for i in [0, 2, 3] {
            history.open("issue", at: day(i), day: day(i))
        }
        func pending(at date: Date, reviewed: Date? = nil) -> Set<String> {
            history.diagnostics(enrolled: ["issue", "later"], at: date) { _ in
                (day(4), reviewed)
            }
        }
        XCTAssertEqual(pending(at: day(5).addingTimeInterval(-1)), [])
        XCTAssertEqual(pending(at: day(5), reviewed: day(2)), ["issue"])
        XCTAssertEqual(pending(at: day(6), reviewed: day(5)), [])
        XCTAssertEqual(pending(at: day(93)), [])
    }

    func testEntryFrequencyOnlyReinforcesRepeatedTargetSenses() {
        var history = StudyInsights()
        let senses = ["a", "b", "c"].map {
            DictionarySense(StudyWord(id: $0, word: "issue", aliases: [], partOfSpeech: "n",
                                      meaning: $0, example: "", translation: ""))
        }
        let entry = DictionaryEntry(id: "issue", senses: senses)
        for (i, id) in ["a", "b", "a"].enumerated() {
            history.open(id, at: day(i), day: day(i))
        }
        XCTAssertTrue(history.shouldSuggest("a", on: day(2), entry: entry))
        XCTAssertFalse(history.shouldSuggest("b", on: day(2), entry: entry))
        XCTAssertFalse(history.shouldSuggest("c", on: day(2), entry: entry))
        history.apply(.dismissLookup("a", day(2)))
        XCTAssertFalse(history.shouldSuggest("a", on: day(3), entry: entry))
    }

    func testAbsenceAndPartialDaysInformForecastWithoutPromptingTooSoon() {
        var history = StudyInsights()
        history.planned(on: day(0), minutes: 10, target: 30, available: true)
        let spent: [Date: Double] = [day(0): 300, day(6): 120]
        func reading(_ i: Int) -> StudyInsights.Usage {
            history.usage(on: day(i), minutes: 10, elapsed: spent, completed: [:], calendar: calendar)
        }
        XCTAssertFalse(reading(13).remind)
        XCTAssertEqual(reading(14).seconds, 30)
        XCTAssertTrue(reading(14).remind)
        history.apply(.reminded(day(14)))
        XCTAssertFalse(reading(15).remind)
        XCTAssertTrue(reading(28).remind)
        history.apply(.deferred(day(28)))
        XCTAssertFalse(reading(28).remind)
        XCTAssertFalse(reading(42).remind)
        XCTAssertTrue(reading(56).remind)
        history.changedBudget(on: day(56))
        XCTAssertFalse(reading(57).remind)
    }

    func testRecentPaceExcludesAbsencesBeforeNormalBudgetChange() {
        var history = StudyInsights()
        history.planned(on: day(0), minutes: 10, target: 30, available: true)
        history.changedBudget(on: day(14))
        var spent: [Date: Double] = [:]
        for i in 14..<21 {
            history.planned(on: day(i), minutes: 20, target: 60, available: true)
            spent[day(i)] = 1_200
        }
        func reading(_ i: Int) -> StudyInsights.Usage {
            history.usage(on: day(i), minutes: 20, elapsed: spent, completed: [:], calendar: calendar)
        }
        XCTAssertNil(reading(20).seconds)
        XCTAssertEqual(reading(21).seconds, 1_200)
        XCTAssertFalse(reading(21).remind)
        XCTAssertEqual(reading(22).seconds, 1_050)
    }

    func testTodayOverrideSkipsReminderWithoutResettingNormalObservation() {
        var history = StudyInsights()
        history.planned(on: day(0), minutes: 10, target: 30, available: true)
        history.planned(on: day(14), minutes: 20, target: 60, available: true)
        func reading(_ i: Int) -> StudyInsights.Usage {
            history.usage(on: day(i), minutes: 10, elapsed: [day(14): 1_200], completed: [:], calendar: calendar)
        }
        XCTAssertFalse(reading(14).remind)
        XCTAssertTrue(reading(15).remind)
        XCTAssertEqual(reading(15).seconds, 0)
    }

    func testNormalBudgetChangeStartsNewPeriodEvenWithSameDayOverride() {
        var history = StudyInsights()
        history.planned(on: day(0), minutes: 20, target: 60, available: true)
        history.changedBudget(on: day(12))
        history.planned(on: day(12), minutes: 10, target: 30, available: true)
        history.changedBudget(on: day(14))
        history.planned(on: day(14), minutes: 20, target: 60, available: true)
        history.planned(on: day(14), minutes: 5, target: 15, available: true)
        var spent: [Date: Double] = [day(14): 300]
        for i in 15...21 {
            history.planned(on: day(i), minutes: 20, target: 60, available: true)
            spent[day(i)] = 480
        }
        func reading(_ i: Int) -> StudyInsights.Usage {
            history.usage(on: day(i), minutes: 20, elapsed: spent, completed: [:], calendar: calendar)
        }
        XCTAssertNil(reading(21).seconds)
        XCTAssertEqual(reading(22).seconds, 480)
        XCTAssertFalse(reading(22).remind)
    }

    func testNoInferenceFromMissingContentOrCompletedShortPlans() {
        var history = StudyInsights()
        history.planned(on: day(0), minutes: 15, target: 0, available: false)
        history.planned(on: day(7), minutes: 15, target: 1, available: true)
        var completed: [Date: Int] = [:]
        var elapsed: [Date: Double] = [:]
        for i in 7..<14 {
            history.planned(on: day(i), minutes: 15, target: 1, available: true)
            completed[day(i)] = 1
            elapsed[day(i)] = 10
        }
        let usage = history.usage(on: day(14), minutes: 15, elapsed: elapsed, completed: completed, calendar: calendar)
        XCTAssertNil(usage.seconds)
        XCTAssertFalse(usage.remind)
        history.planned(on: day(14), minutes: 15, target: 30, available: true)
        for i in 14..<27 { elapsed[day(i)] = 800 }
        let regular = history.usage(on: day(28), minutes: 15, elapsed: elapsed, completed: completed, calendar: calendar)
        XCTAssertFalse(regular.remind)
        XCTAssertEqual(regular.seconds, 10_400.0 / 14)
    }
}
