import XCTest
@testable import Lexvane

final class ExamTests: XCTestCase {
    private let word = StudyWord(id: "ride", word: "take", aliases: ["took"], partOfSpeech: "v.",
                                 meaning: "搭乘", example: "", translation: "")
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func exam(_ items: [ExamItem], days: Int = 1) -> StudyExam {
        StudyExam(id: UUID(), name: "段考", deadline: date.addingTimeInterval(Double(days) * 86400),
                  timeZoneID: "Asia/Taipei", items: items)
    }

    func testSelectableExamDatesStartAtTomorrowInTheLocalTimeZone() throws {
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        // In Los Angeles the clocks spring forward on March 14, and in Tokyo
        // this same instant is already March 15.
        let now = try Date("2027-03-14T20:00:00Z", strategy: .iso8601)
        let firstInLosAngeles = try Date("2027-03-15T07:00:00Z", strategy: .iso8601)
        let firstInTokyo = try Date("2027-03-15T15:00:00Z", strategy: .iso8601)

        for (zone, first) in [(losAngeles, firstInLosAngeles), (tokyo, firstInTokyo)] {
            let selectable = StudyExam.selectableDates(at: now, timeZone: zone)
            XCTAssertFalse(selectable.contains(first.addingTimeInterval(-1)))
            XCTAssertFalse(selectable.contains(now))
            XCTAssertTrue(selectable.contains(first))
        }
    }

    func testExamDefaultsToFirstCoreSenseAndCollapsesAliases() {
        let other = StudyWord(id: "carry", word: "take", aliases: [], partOfSpeech: "v.",
                              meaning: "拿", example: "", translation: "")
        let scope = ExamScope(catalog: Catalog(words: [word, other], version: "test"))
        let items = scope.resolve(" TAKE \ntook\ncafé\nCafe\u{301}", selections: [:]).items
        XCTAssertEqual(items, [.init(term: "take", wordID: "ride"), .init(term: "café", wordID: nil)])
        XCTAssertEqual(scope.resolve("take\ntook", selections: ["take": ["ride"]]).items.compactMap(\.wordID), ["ride"])
        XCTAssertEqual(scope.resolve("take\ntook", selections: ["take": ["ride", "carry"]]).items.compactMap(\.wordID),
                       ["ride", "carry"])
        XCTAssertTrue(scope.resolve("take", selections: ["take": []]).items.isEmpty)
    }

    func testExamDistinguishesCaseForPastedAndPreviouslyUnlistedTerms() {
        let aid = StudyWord(id: "aid", word: "aid", aliases: ["aids"], partOfSpeech: "名詞",
                            meaning: "援助", example: "", translation: "")
        let aids = StudyWord(id: "aids", word: "AIDS", aliases: [], partOfSpeech: "名詞",
                             meaning: "愛滋病", example: "", translation: "")
        let catalog = Catalog(senses: [aid, aids].map { .init($0) }, version: "new",
                              preferredSenses: ["aids": aid.id])
        let scope = ExamScope(catalog: catalog)
        let selected = scope.resolve("AIDS\naids", selections: [:]).items
        XCTAssertEqual(selected.compactMap(\.wordID), [aids.id, aid.id])
        XCTAssertEqual(scope.removing("AIDS", from: "AIDS\naids", keeping: selected).text, "aids")

        var saved = exam([.init(term: "AIDS", wordID: nil), .init(term: "aids", wordID: aid.id)])
        saved.applyConnections(saved.connections(in: catalog))
        XCTAssertEqual(saved.items.map(\.wordID), [aids.id, aid.id])
    }

    func testReenteringAWithdrawnSenseReplacesItsExamRow() {
        let scope = ExamScope(catalog: Catalog(words: [word], version: "new"))
        let withdrawn = ExamItem(term: "take", wordID: "withdrawn")
        let other = ExamItem(term: "unknown", wordID: nil)
        let replacement = ExamItem(term: "take", wordID: "ride")
        let kept = [withdrawn, other]
        XCTAssertEqual(scope.resolve("", selections: [:], keeping: kept).items, kept)
        XCTAssertEqual(scope.resolve("TAKE", selections: [:], keeping: kept).items, [replacement, other])
        XCTAssertEqual(scope.resolve("took", selections: [:], keeping: kept).items, [replacement, other])
        let removed = scope.removing("take", from: "TAKE\ntake", keeping: kept)
        XCTAssertEqual(removed.kept, [other])
        XCTAssertEqual(removed.text, "")

        let stillUnlisted = ExamScope(catalog: Catalog(words: [], version: "new"))
        XCTAssertEqual(stillUnlisted.resolve("TAKE", selections: [:], keeping: kept).items, kept)
        let removedUnlisted = stillUnlisted.removing("take", from: "TAKE", keeping: kept)
        XCTAssertEqual(removedUnlisted.kept, [other])
        XCTAssertEqual(removedUnlisted.text, "")
    }

    func testPreviewUpgradeOnlyMergesMissingTermsWhenAddedAgain() {
        let old = ExamScope(catalog: Catalog(words: StudyWord.previewWords, version: "demo-2"))
        let kept = old.resolve("HABITATS\nabandon\nhabitat\nunknown", selections: [:]).items
        let scope = ExamScope(catalog: .preview)
        let habitat = ExamItem(term: "habitat", wordID: "demo-13")
        let expected = [habitat, ExamItem(term: "abandon", wordID: "demo-01"),
                        ExamItem(term: "unknown", wordID: nil)]
        XCTAssertEqual(scope.resolve("", selections: [:], keeping: kept).items, kept)
        XCTAssertEqual(scope.resolve("Habitat", selections: [:], keeping: kept).items, expected)
        XCTAssertEqual(scope.resolve("habitats", selections: [:], keeping: kept).items, expected)
    }

    func testSavedSenseDoesNotFillNewlyRecognizedAliasOnRename() {
        let scope = ExamScope(catalog: Catalog(words: [word], version: "new"))
        let kept = [ExamItem(term: "take", wordID: "ride"), ExamItem(term: "took", wordID: nil),
                    ExamItem(term: "unknown", wordID: nil)]
        XCTAssertEqual(scope.resolve("", selections: [:], keeping: kept).items, kept)
    }

    func testEditingSavedScopeKeepsExactSingleOrMultipleSenses() throws {
        let senses = Catalog.preview.search("charge")
        let first = try XCTUnwrap(senses.first)
        let later = try XCTUnwrap(senses.last)
        let scope = ExamScope(catalog: Catalog(senses: [.init(first), .init(later, isFoundational: false)], version: "test"))
        let savedLater = ExamItem(term: "CHARGE", wordID: later.id)
        let savedFirst = ExamItem(term: "charge", wordID: first.id)
        let unavailable = ExamItem(term: "missing", wordID: "withdrawn")
        let single = scope.resolve("", selections: [:], keeping: [savedLater, unavailable])
        XCTAssertEqual(single.items, [savedLater, unavailable])
        XCTAssertEqual(single.rows.first?.selected, [later.id])
        let multiple = scope.resolve("", selections: [:], keeping: [savedLater, unavailable, savedFirst])
        XCTAssertEqual(multiple.items, [savedLater, unavailable, savedFirst])
        XCTAssertEqual(multiple.rows.first?.selected, [first.id, later.id])
        let edited = scope.resolve("", selections: ["charge": [first.id]], keeping: multiple.items)
        XCTAssertEqual(edited.items, [unavailable, savedFirst])
    }

    func testAddingUniqueAliasLeavesAmbiguousHeadwordUnresolved() {
        let other = StudyWord(id: "carry", word: "take", aliases: [], partOfSpeech: "v.",
                              meaning: "拿", example: "", translation: "")
        let scope = ExamScope(catalog: Catalog(words: [word, other], version: "new"))
        let take = ExamItem(term: "take", wordID: nil)
        let unknown = ExamItem(term: "unknown", wordID: nil)
        let kept = [take, ExamItem(term: "took", wordID: nil), unknown]
        XCTAssertEqual(scope.resolve("took", selections: [:], keeping: kept).items,
                       [take, ExamItem(term: "take", wordID: "ride"), unknown])
    }

    func testEditedExamAndSharedEnrollmentSurviveDeadlineAndRemoval() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let catalog = Catalog(words: [word], version: "test")
        let session = try StudySession(catalog: catalog, url: url, now: { self.date })
        let a = exam([.init(term: word.word, wordID: word.id)])
        let b = exam(a.items, days: 2)
        try session.saveExam(a)
        try session.saveExam(b)
        XCTAssertEqual(session.enrolledWords, [word])
        let edited = StudyExam(id: a.id, name: a.name, deadline: b.deadline, timeZoneID: a.timeZoneID,
                               items: a.items + [.init(term: "unknown", wordID: nil)])
        try session.saveExam(edited)
        try session.removeExam(b.id)
        let restored = try StudySession(catalog: catalog, url: url, now: { b.deadline })
        XCTAssertEqual(restored.exams, [edited])
        XCTAssertEqual(restored.enrolledWords, [word])
        XCTAssertFalse(edited.isActive(at: b.deadline))
        try restored.removeExam(edited.id)
        try restored.prepareNext()
        XCTAssertTrue(restored.enrolledWords.isEmpty)
        XCTAssertNil(restored.current)
        XCTAssertTrue(try StudySession(catalog: catalog, url: url, now: { b.deadline }).enrolled.isEmpty)
    }

    func testRemovingSavedExamWordKeepsItsLearningHistory() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let catalog = Catalog(words: [word], version: "test")
        let session = try StudySession(catalog: catalog, url: url, now: { self.date })
        let studied = ExamItem(term: word.word, wordID: word.id)
        let remaining = ExamItem(term: "unknown", wordID: nil)
        let original = exam([studied, remaining])
        try session.saveExam(original)
        XCTAssertEqual(try completeNext(session).entry.id, word.id)
        let exposure = try XCTUnwrap(session.memory.status(word.id, direction: .englishToChinese, at: date).lastExposure)

        let scope = ExamScope(catalog: catalog)
        let items = scope.resolve("took", selections: ["take": [], "took": []], keeping: original.items).items
        try session.saveExam(StudyExam(id: original.id, name: original.name, deadline: original.deadline,
                                       timeZoneID: original.timeZoneID, items: items))

        XCTAssertEqual(session.memory.status(word.id, direction: .englishToChinese, at: date).lastExposure, exposure)
        let restored = try StudySession(catalog: catalog, url: url, now: { self.date })
        XCTAssertEqual(restored.exams.map(\.items), [[remaining]])
        XCTAssertTrue(restored.enrolledWords.isEmpty)
        XCTAssertEqual(restored.memory.status(word.id, direction: .englishToChinese, at: date).lastExposure, exposure)
        try restored.add([word])
        XCTAssertEqual(restored.enrolledWords, [word])
        XCTAssertEqual(restored.memory.status(word.id, direction: .englishToChinese, at: date).lastExposure, exposure)
    }

    func testDelayedFailureIsEvidenceButNotSuccessAndMissingStaysInDenominator() {
        let scope = exam([.init(term: word.word, wordID: word.id), .init(term: "unknown", wordID: nil)])
        var memory = MemoryModel()
        memory.expose(word.id, at: date)
        let later = date.addingTimeInterval(172800)
        memory.review(word.id, direction: .englishToChinese, correct: true, at: later, day: later, eligible: true)
        let first = scope.progress(memory: memory, at: later)
        XCTAssertEqual(first.total, 2)
        XCTAssertEqual(first.english.correct, 1)
        XCTAssertEqual(first.chinese.checked, 0)
        XCTAssertEqual(first.both, 0)
        let last = later.addingTimeInterval(172800)
        memory.review(word.id, direction: .chineseToEnglish, correct: false, at: last, day: last, eligible: true)
        let progress = scope.progress(memory: memory, at: last)
        XCTAssertEqual(progress.both, 1)
        XCTAssertEqual(progress.chinese.correct, 0)
        XCTAssertEqual(progress.atRisk.map(\.wordID), [word.id])
        XCTAssertEqual(progress.missing.map(\.term), ["unknown"])
    }

    func testAverageRecallIncludesUnstudiedWordsAsZeroAndExcludesUnlistedWords() throws {
        let scope = exam([
            .init(term: word.word, wordID: word.id),
            .init(term: "zebra", wordID: "zebra"),
            .init(term: "unknown", wordID: nil)
        ])
        var memory = MemoryModel()
        let afterReview = date.addingTimeInterval(86400)
        memory.review(word.id, direction: .englishToChinese, correct: true, at: date, day: date, eligible: true)
        let recall = try XCTUnwrap(memory.status(word.id, direction: .englishToChinese, at: afterReview).probability)
        XCTAssertGreaterThan(recall, 0)

        let progress = scope.progress(memory: memory, at: afterReview)
        XCTAssertEqual(try XCTUnwrap(progress.averageRecall), recall / 4, accuracy: 1e-12)
        XCTAssertEqual(exam([.init(term: "zebra", wordID: "zebra")])
            .progress(memory: memory, at: afterReview).averageRecall, 0)
        XCTAssertNil(exam([.init(term: "unknown", wordID: nil)])
            .progress(memory: memory, at: afterReview).averageRecall)
    }

    private func forecastSession(url: URL, now: @escaping () -> Date) throws -> StudySession {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return try StudySession(catalog: .preview, url: url, calendar: calendar, now: now)
    }

    func testForecastRefreshesWhenEnrollmentOrPlanningChanges() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let session = try forecastSession(url: url, now: { self.date })
        let word = session.catalog.words[0]
        try session.saveExam(exam([.init(term: word.word, wordID: word.id)]))
        try session.prepareToday()

        let before = ForecastKey(session: session)
        try session.add(Array(session.catalog.words.dropFirst()))
        let added = ForecastKey(session: session)
        XCTAssertNotEqual(added, before)

        try session.setTodayMinutes(2)
        let replanned = ForecastKey(session: session)
        XCTAssertNotEqual(replanned, added)

        try session.removeAdditions(session.catalog.words.dropFirst().map(\.id))
        XCTAssertNotEqual(ForecastKey(session: session), replanned)
    }

    private func completeNext(_ session: StudySession, familiar: Bool = true) throws -> Exercise {
        try session.prepareNext()
        try session.present(XCTUnwrap(session.current))
        let shown = try XCTUnwrap(session.presentation)
        try session.reveal(true, for: shown.id)
        if shown.exercise.mode == .card {
            try session.rate(familiar, for: shown.id)
        } else {
            try session.answer(shown.exercise.entry.id, for: shown.id)
            try session.next(shown.id)
        }
        return shown.exercise
    }

    func testSavedOneWordExamAdvancesWithCardsAndMatchesForecast() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var now = date
        let group = [0, 1, 2, 4].map { StudyWord.previewWords[$0] }
        let items = group.map { ExamItem(term: $0.word, wordID: $0.id) }
        let scope = exam([items[0]], days: 3)
        let study = try forecastSession(url: url, now: { now })
        try study.saveExam(scope)
        for peer in group.dropFirst() { try study.open(peer) }
        try study.setDailyMinutes(1)
        let reopened = try forecastSession(url: url, now: { now })
        XCTAssertEqual(reopened.exams, [scope])
        let forecast = try XCTUnwrap(ExamForecast(session: reopened, exam: scope).simulate().first)
        for _ in 0..<3 { XCTAssertEqual(try completeNext(reopened).mode, .card) }
        XCTAssertEqual(reopened.todayCompleted, 3)
        let actual = scope.progress(memory: reopened.memory, at: now)
        XCTAssertEqual(actual.reached, 1)
        XCTAssertEqual(forecast.progress.averageRecall, actual.averageRecall)
        XCTAssertEqual(forecast.progress.english.checked + forecast.progress.chinese.checked, 0)
        now.addTimeInterval(86400)
        let expanded = StudyExam(id: scope.id, name: scope.name, deadline: scope.deadline, timeZoneID: "UTC", items: items)
        try reopened.saveExam(expanded)
        let planner = reopened.practicePlanner(at: now)
        let q = planner.exercise(entry: group[0], catalog: reopened.catalog, step: 1, policy: reopened.policy,
                                 paused: [], memory: reopened.memory, at: now, diagnostic: false)
        XCTAssertEqual(q.mode, .card, "The other three words have only been looked up.")
    }

    func testExamAndPracticeMustHaveACommonDistractor() {
        let group = [0, 1, 2, 4].map { StudyWord.previewWords[$0] }
        let catalog = Catalog(words: group, version: "scope")
        let quiz = exam(group.prefix(3).map { ExamItem(term: $0.word, wordID: $0.id) })
        for direction in [Exercise.Direction.chineseToEnglish, .englishToChinese] {
            var memory = MemoryModel()
            for word in group[1...2] {
                memory.review(word.id, direction: direction, correct: false, at: date, day: date, eligible: false)
            }
            let candidates = Exercise.Candidates(catalog: catalog, enrolled: Set(group.map(\.id)),
                                                 exams: [quiz], memory: memory, at: date)
            func question() -> Exercise {
                Exercise.make(entry: group[0], words: group, step: 1, mode: .choice, direction: direction,
                              cache: catalog.optionCache, scope: candidates.snapshot(memory: memory, at: date))
            }
            XCTAssertEqual(question().mode, .card)
            memory.review(group[0].id, direction: direction, correct: true, at: date, day: date, eligible: false)
            XCTAssertEqual(question().mode, .choice)
        }
    }

    func testForecastCountsSpacedRetryAgainstTodaysNewWords() throws {
        let words = retryScope
        let scope = StudyExam(id: UUID(), name: "小考", deadline: date.addingTimeInterval(3600),
                              timeZoneID: "Asia/Taipei", items: words.map { ExamItem(term: $0.word, wordID: $0.id) })
        for familiar in [true, false] {
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let session = try forecastSession(url: url, now: { self.date })
            try session.saveExam(scope)
            try session.setTodayMinutes(2)
            let first = try completeNext(session, familiar: familiar)
            let forecast = try XCTUnwrap(ExamForecast(session: session, exam: scope).simulate().first)
            var shown = [first]
            while !session.todayFinished {
                shown.append(try completeNext(session))
            }
            XCTAssertEqual(shown.indices.filter { shown[$0].entry == first.entry }, familiar ? [0] : [0, 4])
            let actual = scope.progress(memory: session.memory, at: date)
            XCTAssertEqual(actual.reached, session.todayTarget - (familiar ? 0 : 1))
            XCTAssertEqual(forecast.progress.reached, actual.reached, "familiar: \(familiar)")
        }
    }

    func testForecastDoesNotGradeDeferredCardOnTheNextDay() throws {
        let word = StudyWord.previewWords[0]
        let scope = StudyExam(id: UUID(), name: "小考", deadline: date.addingTimeInterval(86415),
                              timeZoneID: "Asia/Taipei", items: [.init(term: word.word, wordID: word.id)])
        for familiar in [true, false] {
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            var now = date
            let session = try forecastSession(url: url, now: { now })
            try session.add([word])
            try session.record(.exposed([1, 2, 4].map { StudyWord.previewWords[$0].id }, now))
            session.memory.practice(StudyWord.previewWords[1].id, at: now)
            let first = try completeNext(session, familiar: familiar)
            now.addTimeInterval(86400)
            try session.prepareToday()
            let forecast = try XCTUnwrap(ExamForecast(session: session, exam: scope).simulate().first)
            let next = try completeNext(session)
            if familiar {
                XCTAssertEqual(next.mode, .choice)
            } else {
                XCTAssertEqual(next, first)
                XCTAssertEqual(session.memory.status(word.id, direction: first.direction, at: now).lastExposure, now)
            }
            let actual = scope.progress(memory: session.memory, at: now)
            let checked = actual.english.checked + actual.chinese.checked
            XCTAssertEqual(checked, familiar ? 1 : 0)
            XCTAssertEqual(forecast.progress.english.checked + forecast.progress.chinese.checked, checked,
                           "familiar: \(familiar)")
        }
    }

    func testEveryForecastCarriesAnUnfinishedRetryIntoTomorrow() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var now = date
        let session = try forecastSession(url: url, now: { now })
        let words = [0, 1, 2, 4].map { StudyWord.previewWords[$0] }
        let scope = StudyExam(id: UUID(), name: "小考", deadline: date.addingTimeInterval(86535),
                              timeZoneID: "Asia/Taipei", items: words.map { ExamItem(term: $0.word, wordID: $0.id) })
        try session.saveExam(scope)
        try session.setTodayMinutes(2)
        let card = try completeNext(session, familiar: false)
        XCTAssertEqual(session.queue.last, card.entry)
        for word in words where word != card.entry { session.memory.practice(word.id, at: now) }
        try session.startActivity()
        for _ in 0..<3 {
            try session.prepareNext()
            try session.present(XCTUnwrap(session.current))
            let shown = try XCTUnwrap(session.presentation)
            now.addTimeInterval(40)
            try session.reveal(true, for: shown.id)
            try session.answer(shown.exercise.entry.id, for: shown.id)
            try session.next(shown.id)
        }
        try session.stopActivity()
        XCTAssertTrue(session.todayFinished)
        XCTAssertTrue(session.isRetry)
        let scenarios = try ExamForecast(session: session, exam: scope).simulate()
        now.addTimeInterval(86400)
        XCTAssertEqual(try completeNext(session), card)
        let actual = scope.progress(memory: session.memory, at: now)
        for scenario in scenarios {
            XCTAssertEqual(scenario.progress.english.checked + scenario.progress.chinese.checked,
                           actual.english.checked + actual.chinese.checked, scenario.title)
        }
    }

    // Only the first six words have enough peers. Simulated mistakes
    // cannot reveal later, unvisited words outside the retry budget.
    private var retryScope: [StudyWord] {
        Array(StudyWord.previewWords.prefix(6)) + [7, 12, 13, 41, 42, 52, 53].map { Catalog.preview.words[$0] }
    }

    func testForecastKeepsRetryAndQuotaAcrossAnOpenChoiceAndItsFeedback() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var now = date
        let session = try forecastSession(url: url, now: { now })
        let items = retryScope.map { ExamItem(term: $0.word, wordID: $0.id) }
        let scope = StudyExam(id: UUID(), name: "小考", deadline: date.addingTimeInterval(3600),
                              timeZoneID: "Asia/Taipei", items: items)
        try session.saveExam(scope)
        try session.setTodayMinutes(2)
        _ = try completeNext(session, familiar: false)
        try session.startActivity()
        try session.prepareNext()
        try session.present(XCTUnwrap(session.current))
        let choice = try XCTUnwrap(session.presentation)
        now.addTimeInterval(try XCTUnwrap(choice.duration).seconds + 1)
        func reached() throws -> Int {
            try XCTUnwrap(ExamForecast(session: session, exam: scope).simulate().first).progress.reached
        }
        let open = try reached()
        try session.answer(choice.exercise.entry.id, for: choice.id)
        let submitted = try reached()
        try session.next(choice.id)
        let advanced = try reached()
        while !session.todayFinished { _ = try completeNext(session) }
        let actual = scope.progress(memory: session.memory, at: now).reached
        XCTAssertEqual(open, actual)
        XCTAssertEqual(submitted, actual)
        XCTAssertEqual(advanced, actual)
    }

    func testForecastAfterSavingExamMatchesSameDayReplanWithAndWithoutRetry() throws {
        let words = Catalog.preview.words
        let items = [2, 4, 6, 10, 11, 12].map { ExamItem(term: words[$0].word, wordID: words[$0].id) }
        let scope = StudyExam(id: UUID(), name: "小考", deadline: date.addingTimeInterval(90),
                              timeZoneID: "Asia/Taipei", items: items)
        for retry in [false, true] {
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let session = try forecastSession(url: url, now: { self.date })
            try session.add(Array(words.prefix(10)))
            try session.prepareNext()
            if retry {
                _ = try completeNext(session, familiar: false)
                try session.prepareNext()
                try session.present(XCTUnwrap(session.current))
            }
            try session.saveExam(scope)
            let original = session.queue
            let open = session.presentation?.id
            let before = try ExamForecast(session: session, exam: scope).simulate()
            XCTAssertEqual(session.queue, original)
            try session.prepareNext()
            XCTAssertEqual(session.presentation?.id, open)
            if retry { XCTAssertEqual(session.queue[4], original[0]) }
            let after = try ExamForecast(session: session, exam: scope).simulate()
            XCTAssertEqual(before.map(\.progress.reached), after.map(\.progress.reached), "retry: \(retry)")
            XCTAssertEqual(before.map(\.progress.unseen), after.map(\.progress.unseen), "retry: \(retry)")
        }
    }

    func testForecastIncludesUnrevealedExtraRetryBeforeNextDaysRegularChoices() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var now = date
        let session = try forecastSession(url: url, now: { now })
        let word = StudyWord.previewWords[0]
        let scope = StudyExam(id: UUID(), name: "小考", deadline: date.addingTimeInterval(86440),
                              timeZoneID: "Asia/Taipei", items: [.init(term: word.word, wordID: word.id)])
        try session.saveExam(scope)
        let first = try completeNext(session, familiar: false)
        try session.prepareNext(extraPractice: true)
        try session.present(word)
        let extra = try XCTUnwrap(session.presentation)
        XCTAssertEqual(extra.exercise, first)
        XCTAssertEqual(extra.extra, true)
        now.addTimeInterval(86400)
        func checked() throws -> [Int] {
            try ExamForecast(session: session, exam: scope).simulate().map {
                $0.progress.english.checked + $0.progress.chinese.checked
            }
        }
        let unopened = try checked()
        try session.prepareToday()
        try session.reveal(true, for: extra.id)
        let revealed = try checked()
        try session.rate(true, for: extra.id)
        XCTAssertEqual(session.todayCompleted, session.todayExtraCompleted)
        let completed = try checked()
        _ = try completeNext(session)
        let actual = scope.progress(memory: session.memory, at: now)
        XCTAssertEqual(actual.english.checked + actual.chinese.checked, 0)
        XCTAssertEqual(completed, [0, 0, 0])
        XCTAssertEqual(revealed, completed)
        XCTAssertEqual(unopened, completed)
    }

    func testForecastMeasuresDelayWhenTheQuestionAppears() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var now = date
        let words = StudyWord.previewWords
        let session = try StudySession(catalog: Catalog(words: words, version: "test"), url: url, now: { now })
        let scope = StudyExam(id: UUID(), name: "小考", deadline: date.addingTimeInterval(86460),
                              timeZoneID: "Asia/Taipei", items: [.init(term: words[0].word, wordID: words[0].id)])
        try session.add([words[0]])
        try session.record(.exposed([words[1].id, words[2].id, words[4].id], now))
        session.memory.practice(words[1].id, at: now)
        try session.prepareNext()
        try session.present(words[0])
        let card = try XCTUnwrap(session.presentation)
        try session.reveal(true, for: card.id)
        try session.rate(true, for: card.id)

        func checked() throws -> Int {
            let result = try XCTUnwrap(ExamForecast(session: session, exam: scope).simulate().first)
            return result.progress.english.checked + result.progress.chinese.checked
        }
        now = date.addingTimeInterval(86399)
        XCTAssertEqual(try checked(), 0)
        now = date.addingTimeInterval(86400)
        XCTAssertEqual(try checked(), 1)
    }

    func testForecastUsesTodayOverrideWithoutChangingItsEverydayPace() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let session = try forecastSession(url: url, now: { self.date })
        let scope = exam(session.catalog.words.map { ExamItem(term: $0.word, wordID: $0.id) }, days: 2)
        try session.saveExam(scope)
        try session.prepareToday()

        func estimate() throws -> (secondsPerDay: Double, recall: Double) {
            let result = try XCTUnwrap(ExamForecast(session: session, exam: scope).simulate(usualPaceOnly: true).first)
            return (result.seconds, try XCTUnwrap(result.progress.averageRecall))
        }

        let baseline = try estimate()
        XCTAssertEqual(baseline.secondsPerDay, 15 * 60)

        try session.setTodayMinutes(60)
        let todayOnly = try estimate()
        XCTAssertEqual(todayOnly.secondsPerDay, baseline.secondsPerDay)
        XCTAssertGreaterThan(todayOnly.recall, baseline.recall)

        try session.setDailyMinutes(60)
        let everyDay = try estimate()
        XCTAssertEqual(everyDay.secondsPerDay, 60 * 60)
        XCTAssertGreaterThan(everyDay.recall, todayOnly.recall)
    }

    func testOneMinuteForecastKeepsHalfAndQuarterMinuteLabelsDistinct() {
        let labels = [60.0, 30, 15, 0, 90].map { seconds in
            ExamForecast.Scenario(title: "小考", seconds: seconds, progress: ExamProgress(total: 1),
                                  truncated: false).dailyTime
        }
        XCTAssertEqual(labels, ["1 分鐘", "30 秒", "15 秒", "0 秒", "1 分鐘 30 秒"])
    }

    func testForecastUsesRemainingTimeAndNeverGradesCardOnlyCatalog() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let words = [word] + StudyWord.previewWords.prefix(2)
        let session = try StudySession(catalog: .init(words: words, version: "test"), url: url,
                                       calendar: calendar, now: { self.date })
        let scope = StudyExam(id: UUID(), name: "小考", deadline: date.addingTimeInterval(3600),
                              timeZoneID: "Asia/Taipei", items: words.map { ExamItem(term: $0.word, wordID: $0.id) }
                                  + [.init(term: "unknown", wordID: nil)])
        try session.saveExam(scope)
        try session.setTodayMinutes(1)
        let result = try ExamForecast(session: session, exam: scope).simulate()
        XCTAssertEqual(result.map(\.progress.total), [4, 4, 4])
        XCTAssertEqual(result.first?.progress.reached, 3)
        XCTAssertEqual(result.last?.progress.reached, 0)
        XCTAssertEqual(result.map(\.progress.both), [0, 0, 0])
        XCTAssertEqual(scope.progress(memory: session.memory, at: date).unseen.count, 3)
        let close = StudyExam(id: scope.id, name: scope.name, deadline: date.addingTimeInterval(1),
                              timeZoneID: scope.timeZoneID, items: scope.items)
        XCTAssertEqual(try ExamForecast(session: session, exam: close).simulate().first?.progress.unseen.count, 3)
    }
}
