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
}
