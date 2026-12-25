import XCTest
@testable import Lexvane

final class DailyPlanTests: XCTestCase {
    func testLiveSessionUsesTheNewLocalFourAMAfterTravel() throws {
        let originalZone = NSTimeZone.default
        defer { NSTimeZone.default = originalZone }
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var clock = try Date("2026-12-18T12:00:00+08:00", strategy: .iso8601)
        let catalog = Catalog(words: StudyWord.previewWords, version: "test")
        let study = try StudySession(catalog: catalog, url: url, now: { clock })
        try study.add(catalog.words)
        try study.setTodayMinutes(1)
        try study.startActivity()
        clock.addTimeInterval(60)
        try study.stopActivity()
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        try study.prepareToday()
        XCTAssertEqual(study.dailyMinutes, 1)
        XCTAssertEqual(study.spentSeconds, 60)
        clock = try Date("2026-12-19T04:01:00+09:00", strategy: .iso8601)
        try study.prepareToday()
        XCTAssertEqual(study.dailyMinutes, 15)
        XCTAssertEqual(study.spentSeconds, 0)
        XCTAssertFalse(study.todayFinished)
    }

    private let plan = DailyPlan(calendar: Calendar(identifier: .gregorian))
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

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

    func testDailyTargetStaysFixedDuringPracticeAndReflectsPersonalPaceAfterReopening() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let catalog = Catalog(words: StudyWord.previewWords, version: "demo-2")

        func practice(seconds: TimeInterval) throws -> (initial: Int, nextDay: Int) {
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            var clock = now
            func open() throws -> StudySession {
                try StudySession(catalog: catalog, url: url, calendar: calendar, now: { clock })
            }

            let initial: Int
            do {
                let session = try open()
                try session.add(catalog.words)
                try session.setDailyMinutes(5)
                try session.startActivity()
                initial = session.todayTarget
                for day in 1...4 {
                    let target = session.todayTarget
                    for _ in 0..<9 {
                        try session.prepareNext()
                        let word = try XCTUnwrap(session.current)
                        try session.present(word)
                        let shown = try XCTUnwrap(session.presentation)
                        if shown.exercise.mode == .card {
                            clock.addTimeInterval(seconds / 2)
                            try session.reveal(true, for: shown.id)
                            clock.addTimeInterval(seconds / 2)
                            try session.rate(true, for: shown.id)
                        } else {
                            if shown.exercise.mode == .delayed {
                                clock.addTimeInterval(Double(shown.delaySeconds))
                                try session.reveal(false, for: shown.id)
                            }
                            clock.addTimeInterval(seconds)
                            try session.answer(word.id, for: shown.id)
                            clock.addTimeInterval(Double(session.correctFeedbackMilliseconds) / 1000)
                            try session.next(shown.id)
                        }
                        XCTAssertEqual(session.todayTarget, target)
                    }
                    XCTAssertEqual(session.todayCompleted, 9)
                    try session.stopActivity()
                    clock = now.addingTimeInterval(Double(day) * 86_400)
                    if day < 4 { try session.startActivity() }
                }
                XCTAssertFalse(session.answers.isEmpty)
                XCTAssertTrue(session.answers.allSatisfy(\.correct))
            }

            let resumed = try open()
            try resumed.prepareNext()
            XCTAssertEqual(resumed.dailyMinutes, 5)
            XCTAssertEqual(resumed.todayCompleted, 0)
            XCTAssertNotNil(resumed.current)
            return (initial, resumed.todayTarget)
        }

        let fast = try practice(seconds: 3)
        let slow = try practice(seconds: 18)
        print("Next-day targets (5 minutes): fast=\(fast.nextDay), slow=\(slow.nextDay)")
        XCTAssertEqual(fast.initial, slow.initial)
        XCTAssertGreaterThan(fast.nextDay, slow.nextDay)
    }

    private func spend(_ session: StudySession, advance: (TimeInterval) -> Void, seconds: TimeInterval) throws {
        var remaining = seconds
        while remaining > 0 {
            let step = min(remaining, 60)
            try session.startActivity()
            advance(step)
            try session.stopActivity()
            remaining -= step
        }
    }

    private func makeSession(_ url: URL, _ clock: @escaping () -> Date) throws -> StudySession {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let catalog = Catalog(words: StudyWord.previewWords, version: "time-left")
        let session = try StudySession(catalog: catalog, url: url, calendar: calendar, now: clock)
        try session.add(catalog.words)
        return session
    }

    func testTodayMinutesLeftRoundsUpClampsAtZeroAndNeverRisesAsTimeIsSpent() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var clock = try Date("2026-12-18T12:00:00Z", strategy: .iso8601)
        let session = try makeSession(url) { clock }
        try session.setDailyMinutes(15)
        // (seconds spent in total, minutes left): rounded up, so 1s spent still
        // shows the full 15 and 61s remaining shows 2; clamped at zero.
        let checkpoints: [(spent: TimeInterval, left: Int)] = [
            (0, 15), (1, 15), (60, 14), (61, 14), (839, 2), (840, 1), (899, 1), (900, 0), (960, 0),
        ]
        var previous: Int?
        var alreadySpent: TimeInterval = 0
        for checkpoint in checkpoints {
            try spend(session, advance: { clock.addTimeInterval($0) }, seconds: checkpoint.spent - alreadySpent)
            alreadySpent = checkpoint.spent
            XCTAssertEqual(session.spentSeconds, checkpoint.spent, accuracy: 0.001)
            XCTAssertEqual(session.todayMinutesLeft, checkpoint.left, "spent \(checkpoint.spent)s")
            if let previous { XCTAssertLessThanOrEqual(session.todayMinutesLeft, previous) }
            previous = session.todayMinutesLeft
            if checkpoint.left == 2 {
                XCTAssertEqual(session.todayTimeLeftText, "剩 2 分鐘")
                XCTAssertEqual(session.todayTimeLeftSpokenText, "剩下約 2 分鐘")
            }
            if checkpoint.left == 1 {
                XCTAssertEqual(session.todayTimeLeftText, "剩 1 分鐘")
                XCTAssertEqual(session.todayTimeLeftSpokenText, "剩下約 1 分鐘")
            }
            if checkpoint.left == 0 {
                // The underlying count clamps at zero, but the displayed
                // text floors at one minute while work is unfinished.
                XCTAssertEqual(session.todayTimeLeftText, "剩 1 分鐘")
                XCTAssertEqual(session.todayTimeLeftSpokenText, "剩下約 1 分鐘")
                XCTAssertTrue(session.todayFinished)
            }
        }
        XCTAssertEqual(session.todayMinutesLeft, 0)
    }

    func testTodayTimeLeftTextFloorsAtOneMinuteWhileUnfinished() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var clock = try Date("2026-12-18T12:00:00Z", strategy: .iso8601)
        let session = try makeSession(url) { clock }
        // A one-minute budget reads 剩 1 分鐘 from the start.
        try session.setDailyMinutes(1)
        XCTAssertEqual(session.todayMinutesLeft, 1)
        XCTAssertEqual(session.todayTimeLeftText, "剩 1 分鐘")
        XCTAssertEqual(session.todayTimeLeftSpokenText, "剩下約 1 分鐘")
        // The last seconds still read 剩 1 分鐘.
        try spend(session, advance: { clock.addTimeInterval($0) }, seconds: 59)
        XCTAssertEqual(session.todayMinutesLeft, 1)
        XCTAssertEqual(session.todayTimeLeftText, "剩 1 分鐘")
        // Time spent past the budget with no questions answered yet still
        // floors at one minute in words; it never reads 0 分鐘.
        try spend(session, advance: { clock.addTimeInterval($0) }, seconds: 61)
        XCTAssertEqual(session.todayCompleted, 0)
        XCTAssertLessThan(session.todayCompleted, session.todayTarget)
        XCTAssertEqual(session.todayMinutesLeft, 0)
        XCTAssertEqual(session.todayTimeLeftText, "剩 1 分鐘")
        XCTAssertEqual(session.todayTimeLeftSpokenText, "剩下約 1 分鐘")
    }

    func testTodayMinutesLeftReflectsBudgetChangedDuringTheDay() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var clock = try Date("2026-12-18T12:00:00Z", strategy: .iso8601)
        let session = try makeSession(url) { clock }
        try spend(session, advance: { clock.addTimeInterval($0) }, seconds: 180)
        XCTAssertEqual(session.todayMinutesLeft, 12)
        try session.setTodayMinutes(10)
        XCTAssertEqual(session.todayMinutesLeft, 7)
        // Rising is allowed only because the budget itself grew.
        try session.setTodayMinutes(20)
        XCTAssertEqual(session.todayMinutesLeft, 17)
        // A budget already spent past clamps at zero, never negative.
        try session.setTodayMinutes(2)
        XCTAssertEqual(session.todayMinutesLeft, 0)
        try session.setTodayMinutes(nil)
        XCTAssertEqual(session.todayMinutesLeft, 12)
    }

    func testTodayMinutesLeftSurvivesMidnightAndResetsAtTheFourAMStudyDay() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var clock = try Date("2026-12-18T23:30:00Z", strategy: .iso8601)
        let session = try makeSession(url) { clock }
        try spend(session, advance: { clock.addTimeInterval($0) }, seconds: 120)
        XCTAssertEqual(session.todayMinutesLeft, 13)
        // The study day runs to 4 a.m., so crossing calendar midnight changes nothing.
        clock = try Date("2026-12-19T00:30:00Z", strategy: .iso8601)
        try session.prepareToday()
        XCTAssertEqual(session.todayMinutesLeft, 13)
        clock = try Date("2026-12-19T04:00:00Z", strategy: .iso8601)
        try session.prepareToday()
        XCTAssertEqual(session.spentSeconds, 0)
        XCTAssertEqual(session.todayMinutesLeft, 15)
        XCTAssertEqual(session.todayMinutesLeft, session.dailyMinutes)
    }

    func testExtraPracticeTimeDoesNotEatTodayMinutesLeft() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var clock = try Date("2026-12-18T12:00:00Z", strategy: .iso8601)
        let session = try makeSession(url) { clock }
        try spend(session, advance: { clock.addTimeInterval($0) }, seconds: 60)
        XCTAssertEqual(session.todayMinutesLeft, 14)
        try session.prepareNext(extraPractice: true)
        try session.present(XCTUnwrap(session.current))
        let shown = try XCTUnwrap(session.presentation)
        XCTAssertEqual(shown.extra, true)
        try session.startActivity()
        clock.addTimeInterval(60)
        XCTAssertEqual(session.spentSeconds, 60)
        XCTAssertEqual(session.todayMinutesLeft, 14)
        try session.reveal(true, for: shown.id)
        clock.addTimeInterval(60)
        if shown.exercise.mode == .card {
            try session.rate(true, for: shown.id, extraPractice: true)
        } else {
            try session.answer(shown.exercise.entry.id, for: shown.id)
            try session.next(shown.id)
        }
        XCTAssertEqual(session.spentSeconds, 60)
        XCTAssertEqual(session.todayMinutesLeft, 14)
        XCTAssertEqual(session.extraElapsed.values.reduce(0, +), 120, accuracy: 0.001)
    }

    func testTodayProgressFractionIsTheLargerOfQuestionAndTimeShares() throws {
        // Time share alone: no questions answered, half the budget spent.
        let timeURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: timeURL) }
        var clock = try Date("2026-12-18T12:00:00Z", strategy: .iso8601)
        let timed = try makeSession(timeURL) { clock }
        XCTAssertEqual(timed.todayProgressFraction, 0, accuracy: 1e-9)
        try spend(timed, advance: { clock.addTimeInterval($0) }, seconds: 450)
        XCTAssertEqual(timed.todayProgressFraction, 0.5, accuracy: 1e-9)
        try spend(timed, advance: { clock.addTimeInterval($0) }, seconds: 510)
        XCTAssertEqual(timed.todayProgressFraction, 1, accuracy: 1e-9)

        // Question share alone: no time spent, three questions answered.
        let questionURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: questionURL) }
        let fixedClock = try Date("2026-12-18T12:00:00Z", strategy: .iso8601)
        let questioned = try makeSession(questionURL) { fixedClock }
        let target = questioned.todayTarget
        XCTAssertGreaterThan(target, 3)
        for _ in 0..<3 {
            try questioned.prepareNext()
            try questioned.present(XCTUnwrap(questioned.current))
            let shown = try XCTUnwrap(questioned.presentation)
            try questioned.reveal(true, for: shown.id)
            if shown.exercise.mode == .card {
                try questioned.rate(true, for: shown.id)
            } else {
                try questioned.answer(shown.exercise.entry.id, for: shown.id)
                try questioned.next(shown.id)
            }
        }
        XCTAssertEqual(questioned.todayTarget, target)
        XCTAssertEqual(questioned.todayCompleted, 3)
        XCTAssertEqual(questioned.spentSeconds, 0, accuracy: 0.001)
        XCTAssertEqual(questioned.todayProgressFraction, 3.0 / Double(target), accuracy: 1e-9)
    }

    func testExtraProgressFractionUsesRoundTimeAndRemainingWords() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var clock = try Date("2026-12-18T12:00:00Z", strategy: .iso8601)
        let session = try makeSession(url) { clock }
        try session.setDailyMinutes(1)
        // Finish the regular target without spending clock time.
        var steps = 0
        while steps < 500 {
            try session.prepareNext()
            guard let word = session.current else { break }
            try session.present(word)
            let shown = try XCTUnwrap(session.presentation)
            try session.reveal(true, for: shown.id)
            if shown.exercise.mode == .card {
                try session.rate(true, for: shown.id)
            } else {
                try session.answer(shown.exercise.entry.id, for: shown.id)
                try session.next(shown.id)
            }
            steps += 1
            if session.presentation == nil && session.todayFinished { break }
        }
        XCTAssertTrue(session.todayFinished)
        XCTAssertEqual(session.todayMinutesLeft, 1)
        XCTAssertTrue(try session.startExtraPractice())
        try session.prepareNext(extraPractice: true)
        try session.present(XCTUnwrap(session.current))
        let first = try XCTUnwrap(session.presentation)
        XCTAssertEqual(first.extra, true)
        // The word on screen is not done yet and no round time is spent.
        XCTAssertEqual(session.extraProgressFraction, 0, accuracy: 1e-9)
        try session.startActivity()
        clock.addTimeInterval(50)
        try session.reveal(true, for: first.id)
        clock.addTimeInterval(50)
        if first.exercise.mode == .card {
            try session.cardPhase(.reading, for: first.id)
            clock.addTimeInterval(50)
            try session.cardPhase(.example, for: first.id)
        } else {
            try session.answer(first.exercise.entry.id, for: first.id)
            clock.addTimeInterval(50)
            try session.next(first.id)
        }
        // Half of the five-minute round is spent, ahead of the words share.
        XCTAssertEqual(session.extraProgressFraction, 0.5, accuracy: 1e-9)
        XCTAssertEqual(session.todayMinutesLeft, 1)
    }
}
