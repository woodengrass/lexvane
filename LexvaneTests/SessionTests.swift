import XCTest
import SQLite3
@testable import Lexvane

final class SessionTests: XCTestCase {
    private let words = StudyWord.previewWords
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func session(delay: Int = 4, url: URL? = nil, catalog: Catalog? = nil) throws -> StudySession {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return try StudySession(catalog: catalog ?? Catalog(words: words, version: "test"), url: url ?? self.url,
                                policy: PracticePolicy(choiceCount: 4, choiceDelaySeconds: delay),
                                calendar: calendar, now: { self.now })
    }

    private func show(_ session: StudySession, extra: Bool = false) throws -> Presentation {
        try session.prepareNext(extraPractice: extra)
        try session.present(XCTUnwrap(session.current))
        return try XCTUnwrap(session.presentation)
    }

    func testLookupsCannotSupplyTheOnlyPracticedAnswerAfterReplay() throws {
        let study = try session()
        for i in [1, 2, 4] { try study.open(words[i]) }
        try study.add([words[0]])
        let first = try show(study)
        try study.reveal(true, for: first.id)
        try study.rate(true, for: first.id)
        now.addTimeInterval(2 * 86400)
        let reopened = try session()
        let next = try show(reopened)
        XCTAssertEqual(next.exercise.mode, .card)
        XCTAssertTrue(next.choiceUnavailable)
        XCTAssertEqual(reopened.recent.count, 3)
    }

    func testNewWordGetsScoredInBothDirectionsWithWellPracticedPeers() throws {
        let pool = ["bird", "deer", "fox", "goat", "hare", "lion", "mole", "wolf"].enumerated().map { i, spelling in
            StudyWord(id: spelling, word: spelling, aliases: [], partOfSpeech: "名詞", meaning: "釋義\(i)",
                      example: "", translation: "")
        }
        let target = pool[0]
        let study = try session(catalog: Catalog(words: pool, version: "first reviews"))
        // The learner has moved on from these words, but recently practiced words
        // are still eligible as distractors from the previous learning list.
        for peer in pool.dropFirst() {
            for daysAgo in [7, 5, 3, 1] {
                let date = now.addingTimeInterval(-Double(daysAgo) * 86400)
                study.memory.review(peer.id, direction: .englishToChinese, correct: true, at: date, day: date,
                                    eligible: true, choices: 4)
            }
        }
        try study.add([target])

        var scored = Set<Exercise.Direction>()
        for _ in 0..<4 {
            let question = try show(study)
            XCTAssertEqual(question.exercise.entry, target)
            now.addTimeInterval(Double(question.delaySeconds) + 4)
            try study.reveal(question.exercise.mode != .delayed, for: question.id)
            if question.exercise.mode == .card {
                try study.rate(true, for: question.id)
            } else {
                try study.answer(target.id, for: question.id)
                let direction = question.exercise.direction
                if study.memory.status(target.id, direction: direction, at: now).lastReview != nil {
                    scored.insert(direction)
                }
                try study.next(question.id)
            }
            now.addTimeInterval(86400)
        }
        XCTAssertEqual(scored, [.englishToChinese, .chineseToEnglish])
    }

    func testNextSpacedReviewChecksTheDirectionWithNoScore() throws {
        let pool = Array(words.prefix(6))
        let target = pool[0]
        let study = try session(catalog: Catalog(words: pool, version: "first reverse review"))
        for word in pool {
            let reviewed = now.addingTimeInterval(-28 * 86400)
            study.memory.review(word.id, direction: .englishToChinese, correct: true, at: reviewed, day: reviewed,
                                eligible: true, choices: 4)
            study.memory.practice(word.id, at: now.addingTimeInterval(-2 * 86400))
        }
        try study.add([target])
        let oldScore = try XCTUnwrap(study.memory.status(target.id, direction: .englishToChinese, at: now).probability)
        XCTAssertLessThan(oldScore, 0.8)
        let question = try show(study)
        XCTAssertEqual(question.exercise.direction, .chineseToEnglish)
        XCTAssertNotEqual(question.exercise.mode, .card)
        now.addTimeInterval(5)
        try study.reveal(true, for: question.id)
        try study.answer(target.id, for: question.id)
        XCTAssertNotNil(study.memory.status(target.id, direction: .chineseToEnglish, at: now).lastReview)
    }

    func testLookedUpSenseDoesNotReplacePracticedSenseWithTheSameSpelling() {
        let practiced = words[1]
        let lookup = StudyWord(id: "other", word: practiced.word, aliases: [], partOfSpeech: practiced.partOfSpeech,
                               meaning: "借用（概念）", example: "", translation: "")
        let group = [words[0], practiced, words[2], words[4]]
        let catalog = Catalog(words: [lookup] + group, version: "multiple")
        var memory = MemoryModel()
        memory.expose(lookup.id, at: now)
        for word in group.prefix(2) {
            memory.review(word.id, direction: .englishToChinese, correct: true, at: now, day: now, eligible: false)
        }
        let candidates = Exercise.Candidates(catalog: catalog, enrolled: Set(group.map(\.id)), exams: [],
                                             memory: memory, at: now)
        let q = Exercise.make(entry: group[0], words: catalog.words, step: 1, mode: .choice, direction: .chineseToEnglish,
                              cache: catalog.optionCache, scope: candidates.snapshot(memory: memory, at: now))
        XCTAssertTrue(q.options.contains(practiced))
    }

    func testWrongSelectionRevealsJustTheTwoMeaningsAndDefersTheNextWord() throws {
        let study = try session()
        let group = [0, 1, 2, 4].map { words[$0] }
        try study.add(group)
        func present(_ word: StudyWord, in session: StudySession) throws -> UUID {
            let q = Exercise(entry: word, mode: .choice, direction: .englishToChinese, options: group)
            let p = Presentation(id: UUID(), exercise: q, version: session.catalog.version, date: now,
                                 delaySeconds: 0, day: session.plan.savedDay(containing: now))
            try session.record(.shown(p))
            return p.id
        }
        let id = try present(group[0], in: study)
        try study.answer(group[1].id, for: id)
        XCTAssertEqual(study.memory.lastExposure(group[1].id), now)
        XCTAssertNil(study.memory.lastExposure(group[2].id))
        XCTAssertNil(study.memory.lastExposure(group[3].id))
        now.addTimeInterval(86400)
        let resumed = try session()
        try resumed.record(.resumedAnswer(id, now))
        XCTAssertEqual(resumed.memory.lastExposure(group[1].id), now)
        try resumed.next(id)
        XCTAssertNotEqual(resumed.current, group[1])
        now.addTimeInterval(3)
        // A saved question or a short queue can still present the correction immediately.
        let soon = try present(group[1], in: resumed)
        try resumed.answer(group[1].id, for: soon)
        for state in [resumed, try session()] {
            XCTAssertEqual(state.feedback?.evidence.reviewGap, .tooSoon)
            XCTAssertNil(state.memory.status(group[1].id, direction: .englishToChinese, at: now).lastReview)
        }
    }

    func testFamiliarChoicesFollowExposuresWithoutReplacingTheOpenQuestion() throws {
        let study = try session(catalog: .preview)
        let scope = [words[0], words[1], words[2], words[4]]
        try study.add(scope)
        let card = try show(study)
        try study.reveal(true, for: card.id)
        try study.rate(true, for: card.id)
        let choice = try show(study)
        XCTAssertEqual(Set(choice.exercise.options), Set(scope))
        try study.open(words[5])
        try study.open(words[6])
        try study.open(words[8])
        try study.open(scope[2])
        let resumed = try session(catalog: .preview)
        XCTAssertEqual(resumed.presentation?.exercise, choice.exercise)
        for w in [scope[2], words[5], words[6], words[8]] { resumed.memory.practice(w.id, at: now) }
        try resumed.answer(choice.exercise.entry.id, for: choice.id)
        try resumed.next(choice.id)
        let next = try show(resumed)
        XCTAssertEqual(next.exercise.options.count, 4)
        XCTAssertTrue(next.exercise.options.allSatisfy { resumed.memory.lastExposure($0.id) != nil })
        XCTAssertFalse(next.exercise.options.contains(scope[3]))
    }

    func testOnlyExposedOrOnlyFreshAnswerBecomesACardUntilPeersAreExposed() throws {
        let study = try session()
        let group = [words[0], words[1], words[2], words[4]]
        try study.add(group)
        let planner = study.practicePlanner(at: now)
        func check(_ word: StudyWord, expected: Exercise.Mode) {
            for direction in [Exercise.Direction.chineseToEnglish, .englishToChinese] {
                let scope = planner.candidates?.snapshot(memory: study.memory, at: now)
                let q = Exercise.make(entry: word, words: study.catalog.words, step: 1, mode: .choice,
                                      direction: direction, cache: study.catalog.optionCache, scope: scope)
                XCTAssertEqual(q.mode, expected)
                let length = Exercise.choiceLength(entry: word, words: study.catalog.words, step: 1, choiceCount: 4,
                                                   direction: direction, cache: study.catalog.optionCache, scope: scope)
                XCTAssertEqual(length, expected == .card ? nil : q.options.map(q.label(for:)).joined().count)
            }
        }
        let card = try show(study)
        try study.reveal(true, for: card.id)
        XCTAssertEqual(study.presentation?.choiceUnavailable, card.choiceUnavailable)
        try study.rate(true, for: card.id)
        check(group[0], expected: .card)
        study.memory.practice(group[1].id, at: now)
        check(group[0], expected: .choice)
        study.memory.practice(group[2].id, at: now)
        check(group[3], expected: .card)
        study.memory.practice(group[3].id, at: now)
        check(group[3], expected: .choice)
    }

    func testOneExposedPeerOutranksMatchingInitialsAndFreshAnswersGetFreshPeers() throws {
        let study = try session(catalog: .preview)
        let target = words[9]
        let group = [words[0], target, words[1], words[2], words[4], words[5], words[10], words[11]]
        try study.add(group)
        let card = try show(study)
        study.memory.practice(target.id, at: now)
        try study.reveal(true, for: card.id)
        try study.rate(true, for: card.id)
        let choice = try show(study)
        XCTAssertEqual(choice.exercise.entry, target)
        XCTAssertEqual(choice.exercise.options.count, 4)
        XCTAssertTrue(choice.exercise.options.contains(group[0]))
        try study.answer(target.id, for: choice.id)
        try study.next(choice.id)
        for w in group.dropFirst(4) { study.memory.practice(w.id, at: now) }
        let fresh = try show(study)
        XCTAssertEqual(fresh.exercise.entry, words[1])
        XCTAssertEqual(fresh.exercise.options.count, 4)
        XCTAssertTrue(fresh.exercise.options.contains(words[2]))
    }

    func testExamChoicesUseAtMostOneOtherFamiliarWordAndRespectExpiry() throws {
        let study = try session(catalog: .preview)
        try study.add(words)
        let card = try show(study)
        try study.reveal(true, for: card.id)
        try study.rate(true, for: card.id)
        let exam = StudyExam(id: UUID(), name: "段考", deadline: now.addingTimeInterval(3600), timeZoneID: "UTC",
                             items: [1, 4, 5].map { ExamItem(term: words[$0].word, wordID: words[$0].id) })
        try study.saveExam(exam)
        let question = try show(study)
        let ids = Set(exam.items.compactMap(\.wordID))
        XCTAssertTrue(ids.contains(question.exercise.entry.id))
        XCTAssertEqual(question.exercise.options.count, 4)
        XCTAssertEqual(ids.intersection(question.exercise.options.map(\.id)), ids)
        XCTAssertTrue(question.exercise.options.allSatisfy { study.enrolled.contains($0.id) })
        try study.answer(question.exercise.entry.id, for: question.id)
        try study.next(question.id)
        var reduced = exam.items.filter { $0.wordID != question.exercise.entry.id }
        try study.saveExam(StudyExam(id: exam.id, name: exam.name, deadline: exam.deadline,
                                    timeZoneID: "UTC", items: reduced))
        let fallback = try show(study)
        XCTAssertEqual(fallback.exercise.mode, .card)
        XCTAssertTrue(reduced.contains { $0.wordID == fallback.exercise.entry.id })
        try study.reveal(true, for: fallback.id)
        try study.rate(true, for: fallback.id)
        reduced.removeAll { $0.wordID == fallback.exercise.entry.id }
        now.addTimeInterval(3601)
        let remaining = try XCTUnwrap(words.first { $0.id == reduced.first?.wordID })
        let after = study.practicePlanner(at: now).exercise(entry: remaining, catalog: study.catalog,
            step: study.step, policy: study.policy, paused: [], memory: study.memory, at: now, diagnostic: false)
        XCTAssertEqual(after.options.count, 4)
    }

    func testAdditionHistoryUsesCalendarDatesAcrossStudyDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let iso = ISO8601DateFormatter()
        now = try XCTUnwrap(iso.date(from: "2026-12-21T01:59:00+08:00"))
        let dec21 = try XCTUnwrap(iso.date(from: "2026-12-21T00:00:00Z"))
        let allWords = words + StudyWord.additionalPreviewWords
        let catalog = Catalog(words: allWords, version: "test")
        let study = try StudySession(catalog: catalog, url: url, calendar: calendar, now: { self.now })
        let studyDay = study.plan.savedDay(containing: now)
        XCTAssertEqual(calendar.component(.day, from: studyDay.start), 20)
        let submission = Array(allWords[20...21])
        try study.add(submission)
        try study.addFromDictionary(allWords[22])
        now = try XCTUnwrap(iso.date(from: "2026-12-21T04:01:00+08:00"))
        try study.addFromDictionary(allWords[23])

        let replay = try StudySession(catalog: catalog, url: url, calendar: calendar, now: { self.now })
        let batches = replay.additionBatches
        XCTAssertEqual(batches.map(\.words), [Array(allWords[22...23]), submission])
        XCTAssertEqual(batches.map(\.id.day), [dec21, dec21])
    }

    func testRemovedCompletedChoicePreservesAnswerAndExamGapWithFreshPlan() throws {
        let study = try session()
        let exam = StudyExam(id: UUID(), name: "考試", deadline: now.addingTimeInterval(86400),
                             timeZoneID: "UTC", items: words.map { ExamItem(term: $0.word, wordID: $0.id) })
        try study.saveExam(exam)
        let card = try show(study)
        try study.reveal(true, for: card.id)
        try study.rate(true, for: card.id)
        let choice = try show(study)
        let old = choice.exercise.entry
        try study.answer(old.id, for: choice.id)
        try study.next(choice.id)
        let replacement = StudyWord(id: "new", word: old.word, aliases: [], partOfSpeech: old.partOfSpeech,
                                    meaning: old.meaning, example: old.example, translation: old.translation)
        let catalog = Catalog(words: words.filter { $0 != old } + [replacement], version: "updated")
        let replay = try session(catalog: catalog)
        XCTAssertEqual(replay.answers.map(\.exercise), [choice.exercise])
        XCTAssertEqual(replay.answers.map(\.version), ["test"])
        XCTAssertEqual(replay.answers.map(\.correct), [true])
        XCTAssertNil(replay.memory.status(replacement.id, direction: choice.exercise.direction, at: now).lastExposure)
        XCTAssertEqual(replay.exams, [exam])
        let progress = try XCTUnwrap(replay.exams.first).progress(memory: replay.memory, at: now, availableIDs: replay.enrolled)
        XCTAssertEqual(progress.total, words.count)
        XCTAssertEqual(progress.missing, [ExamItem(term: old.word, wordID: old.id)])
        XCTAssertEqual(replay.todayCompleted, 2)
        XCTAssertEqual(replay.index, 0)
        let next = try show(replay)
        XCTAssertEqual(replay.queue.first, next.exercise.entry)
        XCTAssertEqual(try session(catalog: catalog).presentation?.id, next.id)
    }

    func testRemovedUnfamiliarCardCannotReturnAsRetry() throws {
        let study = try session()
        try study.add(words)
        let card = try show(study)
        try study.reveal(true, for: card.id)
        try study.rate(false, for: card.id)
        let catalog = Catalog(words: words.filter { $0 != card.exercise.entry }, version: "updated")
        let replay = try session(catalog: catalog)
        XCTAssertEqual(replay.queue.map(\.id), study.queue.filter { $0 != card.exercise.entry }.map(\.id))
        XCTAssertEqual(replay.current?.id, study.current?.id)
    }

    private func removeInterveningWords(count: Int) throws -> StudySession {
        let study = try session()
        let order = Array(words.prefix(count))
        try study.add(Array(order.prefix(2) + order.dropFirst(4)))
        try study.add(Array(order[2...3]))
        try study.record(.planned(day: study.plan.savedDay(containing: now), order: order.map(\.id)))
        let card = try show(study)
        try study.reveal(true, for: card.id)
        try study.rate(false, for: card.id)
        let choice = try show(study)
        try study.removeAdditions(order[2...3].map(\.id))
        XCTAssertEqual(study.presentation?.id, choice.id)
        return study
    }

    func testRemovalRestoresThreeDistinctWordsBeforeRetry() throws {
        let study = try removeInterveningWords(count: 7)
        for run in [study, try session()] {
            XCTAssertEqual(run.queue.map(\.word), ["abandon", "borrow", "donate", "expand", "abandon", "hesitate"])
            XCTAssertEqual(run.presentation?.id, study.presentation?.id)
        }
    }

    func testRemovalDefersRetryWhenThreeWordsNoLongerFit() throws {
        let study = try removeInterveningWords(count: 5)
        for run in [study, try session()] {
            XCTAssertEqual(run.queue.map(\.word), ["abandon", "borrow", "donate"])
            XCTAssertEqual(run.forecastQueue(at: now).nextPriority[words[0].id], .englishToChinese)
        }
    }

    func testUpdateKeepsAdjustedBudgetAndDiscardsRetry() throws {
        let study = try session()
        try study.add(Array(words.prefix(4)))
        let card = try show(study)
        try study.reveal(true, for: card.id)
        try study.rate(false, for: card.id)
        try study.setTodayMinutes(10)
        let catalog = Catalog(words: words.filter { $0 != words[1] }, version: "updated")
        let replay = try session(catalog: catalog)
        XCTAssertEqual(replay.queue.map(\.word), ["abandon", "clarify", "compare"])
        XCTAssertEqual(replay.todayMinutes, 10)
        XCTAssertTrue(replay.forecastQueue(at: now).nextPriority.isEmpty)
    }

    func testWithdrawnInterveningWordDropsOpenRetryAndKeepsAnswers() throws {
        let study = try session()
        try study.add(Array(words.prefix(6)))
        let card = try show(study)
        try study.reveal(true, for: card.id)
        try study.rate(false, for: card.id)
        for _ in 0..<3 {
            let choice = try show(study)
            try study.reveal(true, for: choice.id)
            try study.answer(choice.exercise.entry.id, for: choice.id)
            try study.next(choice.id)
        }
        let retry = try show(study)
        XCTAssertEqual(retry.exercise, card.exercise)
        try study.reveal(true, for: retry.id)
        let catalog = Catalog(words: words.filter { $0 != words[1] }, version: "updated")
        let replay = try session(catalog: catalog)
        XCTAssertNil(replay.presentation)
        try replay.prepareNext()
        try replay.rate(true, for: retry.id)
        for run in [replay, try session(catalog: catalog)] {
            XCTAssertEqual(run.answers.map(\.exercise), study.answers.map(\.exercise))
            XCTAssertEqual(run.todayCompleted, 4)
            XCTAssertEqual(run.index, 0)
            XCTAssertEqual(Set(run.queue), Set(words.prefix(6)).subtracting([words[1]]))
        }
    }

    func testExamReplacementKeepsRecentUsageAndFinalRemovalClearsItAcrossUpdates() throws {
        var study = try session()
        var exam = StudyExam(id: UUID(), name: "Quiz", deadline: .distantFuture, timeZoneID: "UTC",
                             items: [.init(term: words[0].word, wordID: words[0].id)])
        try study.saveExam(exam)
        for _ in 0..<14 {
            try study.startActivity()
            now.addTimeInterval(60)
            try study.stopActivity()
            now.addTimeInterval(86400 - 60)
        }
        XCTAssertEqual(study.recentUsage.seconds, 60)
        XCTAssertTrue(study.recentUsage.remind)
        exam.items = [.init(term: words[1].word, wordID: words[1].id)]
        try study.saveExam(exam)
        XCTAssertEqual(study.recentUsage.seconds, 60)
        XCTAssertTrue(study.recentUsage.remind)
        let revised = updatedCatalog()
        study = try session(catalog: revised)
        XCTAssertEqual(study.recentUsage.seconds, 60)
        XCTAssertTrue(study.recentUsage.remind)
        try study.add(words)
        try study.removeExam(exam.id)
        try study.removeAdditions(words.map(\.id))
        try study.add(words)
        for run in [study, try session(catalog: revised), try session()] {
            XCTAssertNil(run.recentUsage.seconds)
            XCTAssertFalse(run.recentUsage.remind)
        }
    }

    private func openChoice() throws -> (StudySession, Presentation) {
        let study = try session()
        try study.add(words)
        let card = try show(study)
        try study.reveal(true, for: card.id)
        try study.rate(true, for: card.id)
        return (study, try show(study))
    }

    private func updatedCatalog(withdrawn: Set<Exercise.QuestionID> = [], affected: Set<String> = []) -> Catalog {
        Catalog(words: words, version: "v2", corrections: [
            CatalogCorrection(fromVersion: "test", withdrawnQuestions: withdrawn,
                              affectedSenseIDs: affected, explanation: "舊版釋義有誤，請依新版釋義練習。")
        ])
    }

    func testCatalogWithdrawalDropsOpenChoiceAndBlocksRegeneration() throws {
        let (_, choice) = try openChoice()
        let question = choice.exercise.questionID
        let catalog = updatedCatalog(withdrawn: [question])
        let replay = try session(catalog: catalog)
        XCTAssertNil(replay.presentation?.id)
        XCTAssertTrue(replay.correctionNotices.isEmpty)
        XCTAssertTrue(replay.enrolled.contains(choice.exercise.entry.id))
        try replay.answer(question.entryID, for: choice.id)
        XCTAssertTrue(replay.answers.isEmpty)
        XCTAssertTrue(replay.paused.contains(question))
        XCTAssertEqual(try show(replay).version, "v2")
    }

    func testCatalogWithdrawalPreservesAnswerSnapshotExposureAndUnrelatedEvidence() throws {
        let (study, choice) = try openChoice()
        let word = choice.exercise.entry
        try study.answer(word.id, for: choice.id)
        try study.next(choice.id)
        let other = try show(study)
        try study.reveal(true, for: other.id)
        try study.answer(other.exercise.entry.id, for: other.id)
        let catalog = updatedCatalog(withdrawn: [choice.exercise.questionID])
        let replay = try session(catalog: catalog)
        XCTAssertEqual(replay.excludedAnswers, [choice.id])
        XCTAssertEqual(replay.correctionNotices, catalog.corrections.map(\.explanation))
        XCTAssertEqual(replay.answers.map(\.exercise), [choice.exercise, other.exercise])
        XCTAssertNil(replay.feedback)
        XCTAssertEqual(replay.todayCompleted, 3)
        let status = replay.memory.status(word.id, direction: choice.exercise.direction, at: now)
        XCTAssertNil(status.lastReview)
        XCTAssertEqual(status.lastExposure, now)
        XCTAssertEqual(replay.memory.status(other.exercise.entry.id, direction: other.exercise.direction, at: now).lastReview, now)
    }

    func testUnrevealedCorrectedCardExpiresWithoutTeachingOrNotice() throws {
        let study = try session()
        try study.add([words[0]])
        let card = try show(study)
        let replay = try session(catalog: updatedCatalog(affected: [card.exercise.entry.id]))
        XCTAssertNil(replay.presentation?.id)
        XCTAssertTrue(replay.correctionNotices.isEmpty)
        XCTAssertTrue(replay.diagnosticIDs.isEmpty)
    }

    func testCorrectionOnlyAfterCardBackAndHiddenDuringNewPrompt() throws {
        let study = try session()
        let word = words[0]
        try study.add([word])
        try study.record(.exposed([words[1].id, words[2].id, words[4].id], now))
        let card = try show(study)
        let catalog = updatedCatalog(affected: [word.id])
        let unrelated = updatedCatalog(affected: [words[1].id])
        try study.reveal(true, for: card.id)
        XCTAssertTrue(try session(catalog: unrelated).correctionNotices.isEmpty)
        let replay = try session(catalog: catalog)
        XCTAssertNil(replay.presentation?.id)
        XCTAssertEqual(replay.correctionNotices, catalog.corrections.map(\.explanation))
        XCTAssertEqual(replay.memory.status(word.id, direction: card.exercise.direction, at: now).lastExposure, now)
        XCTAssertTrue(replay.answers.isEmpty)
        now.addTimeInterval(2 * 86400)
        replay.memory.practice(words[1].id, at: now)
        let fresh = try show(replay)
        XCTAssertTrue(replay.correctionNotices.isEmpty)
        try replay.answer(word.id, for: fresh.id)
        XCTAssertEqual(replay.correctionNotices, catalog.corrections.map(\.explanation))
    }

    func testCorrectedSenseRequiresFreshDelayedEvidenceAndKeepsItAcrossReplay() throws {
        let study = try session()
        let word = words[0]
        try study.add([word])
        try study.record(.exposed([words[1].id, words[2].id, words[4].id], now))
        let card = try show(study)
        try study.reveal(true, for: card.id)
        try study.rate(true, for: card.id)
        now.addTimeInterval(2 * 86400)
        study.memory.practice(words[1].id, at: now)
        let old = try show(study)
        try study.answer(word.id, for: old.id)
        XCTAssertEqual(study.memory.status(word.id, direction: old.exercise.direction, at: now).lastDelayedCorrect, true)
        let catalog = updatedCatalog(affected: [word.id])
        let replay = try session(catalog: catalog)
        XCTAssertNil(replay.feedback)
        XCTAssertNil(replay.memory.status(word.id, direction: old.exercise.direction, at: now).lastDelayedCorrect)
        XCTAssertEqual(replay.diagnosticIDs, [word.id])
        now.addTimeInterval(2 * 86400)
        replay.memory.practice(words[1].id, at: now)
        let fresh = try show(replay)
        try replay.answer(word.id, for: fresh.id)
        let reopened = try session(catalog: catalog)
        XCTAssertEqual(reopened.excludedAnswers, [old.id])
        XCTAssertEqual(reopened.answers.map(\.version), ["test", "v2"])
        XCTAssertEqual(reopened.memory.status(word.id, direction: fresh.exercise.direction, at: now).lastDelayedCorrect, true)
        XCTAssertFalse(reopened.diagnosticIDs.contains(word.id))
        try reopened.pause(fresh.id)
        XCTAssertTrue(reopened.diagnosticIDs.contains(word.id))
    }

    func testWithdrawnPromptRetiresOpenChoiceWithoutGrading() throws {
        let (study, choice) = try openChoice()
        let prompt = choice.exercise.entry
        let catalog = Catalog(words: words.filter { $0 != prompt }, version: "updated")
        let replay = try session(catalog: catalog)
        XCTAssertNil(replay.presentation?.id)
        XCTAssertFalse(replay.enrolled.contains(prompt.id))
        try replay.answer(prompt.id, for: choice.id)
        XCTAssertTrue(replay.answers.isEmpty)
        XCTAssertEqual(replay.todayCompleted, 1)
    }

    func testWithdrawnOptionIsAbsentFromNewQuestions() throws {
        let (_, choice) = try openChoice()
        let prompt = choice.exercise.entry
        let distractor = try XCTUnwrap(choice.exercise.options.first { $0 != prompt })
        let catalog = Catalog(words: words.filter { $0 != distractor }, version: "updated")
        let replay = try session(catalog: catalog)
        let fresh = try show(replay)
        XCTAssertTrue(replay.enrolled.contains(prompt.id))
        XCTAssertFalse(fresh.exercise.options.contains(distractor))
        XCTAssertEqual(try session(catalog: catalog).presentation?.id, fresh.id)
        try replay.answer(distractor.id, for: choice.id)
        XCTAssertTrue(replay.answers.isEmpty)
    }

    func testWithdrawnAnsweredPromptClosesFeedbackOnce() throws {
        let (study, choice) = try openChoice()
        let prompt = choice.exercise.entry
        try study.answer(prompt.id, for: choice.id)
        let catalog = Catalog(words: words.filter { $0 != prompt }, version: "updated")
        let replay = try session(catalog: catalog)
        XCTAssertNil(replay.feedback)
        XCTAssertFalse(replay.enrolled.contains(prompt.id))
        let reopened = try session(catalog: catalog)
        XCTAssertEqual(reopened.todayCompleted, 2)
        XCTAssertEqual(reopened.answers.map(\.correct), [true])
    }

    func testWithdrawnOpenCardExpiresWithoutScoringOrSkippingTheNextWord() throws {
        let original = try session()
        try original.add(words)
        let withdrawn = try show(original)
        now.addTimeInterval(86400)
        let catalog = Catalog(words: Array(words.dropFirst()), version: "updated")
        func reopen() throws -> StudySession {
            try StudySession(catalog: catalog, url: url, calendar: original.plan.calendar,
                             history: .recent, now: { self.now })
        }
        let updated = try reopen()
        try updated.prepareNext()
        XCTAssertNil(updated.presentation)
        XCTAssertEqual(updated.current, words[1])
        let resumed = try reopen()
        try resumed.prepareNext()
        XCTAssertEqual(resumed.step, 1)
        XCTAssertEqual(resumed.todayCompleted, 0)
        XCTAssertEqual(resumed.queue, catalog.words)
        XCTAssertFalse(resumed.enrolled.contains(withdrawn.exercise.entry.id))
    }

    func testRejectingCheckpointWritesStillAllowsPracticeAndDurableAnswers() throws {
        let original = try session()
        try original.add(words)
        let card = try show(original)
        try SQLiteFile(fileURL: url, schema: "").withDatabase { db in
            try check(sqlite3_exec(db, """
                CREATE TRIGGER reject_cache BEFORE INSERT ON study_checkpoint
                BEGIN SELECT RAISE(ABORT, 'checkpoint unavailable'); END;
                """, nil, nil, nil), expected: SQLITE_OK, database: db)
        }
        let resumed = try StudySession(catalog: original.catalog, url: url, calendar: original.plan.calendar,
                                       history: .recent, now: { self.now })
        XCTAssertEqual(resumed.presentation?.id, card.id)
        try resumed.reveal(true, for: card.id)
        try resumed.rate(true, for: card.id)
        XCTAssertEqual(try session().todayCompleted, 1)
    }

    func testChangingAnAlreadyPlannedBudgetUsesTheNewLoadForUnstartedReviews() throws {
        let other = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: other) }
        let revised = try session()
        let direct = try session(url: other)
        let exam = StudyExam(id: UUID(), name: "考試", deadline: now.addingTimeInterval(3 * 86400),
                             timeZoneID: "UTC", items: words.map { ExamItem(term: $0.word, wordID: $0.id) })
        for study in [revised, direct] {
            for word in words.prefix(9) { try study.open(word) }
            try study.add(words)
            try study.saveExam(exam)
        }
        try revised.setDailyMinutes(1)
        now.addTimeInterval(2 * 86400)
        try revised.prepareToday()
        try direct.prepareToday()
        XCTAssertNotEqual(revised.queue, direct.queue)
        try revised.setDailyMinutes(15)
        let replay = try session()
        let adjusted = try show(replay)
        let expected = try show(direct)
        XCTAssertEqual(replay.queue, direct.queue)
        XCTAssertEqual(replay.todayTarget, direct.todayTarget)
        XCTAssertGreaterThan(try XCTUnwrap(expected.load), 0)
        XCTAssertEqual(adjusted.load, expected.load)
        XCTAssertEqual(adjusted.reason, expected.reason)
        try replay.answer(adjusted.exercise.entry.id, for: adjusted.id)
        XCTAssertEqual(try session().feedback?.evidence.load, expected.load)
    }

    func testTodayBudgetReordersOnlyPendingWordsKeepingChoiceAndRetryGap() throws {
        let study = try session()
        try study.add(words)
        let card = try show(study)
        try study.reveal(true, for: card.id)
        try study.rate(false, for: card.id)
        let choice = try show(study)
        try study.setTodayMinutes(4)
        try study.setDailyMinutes(20)
        let resumed = try session()
        XCTAssertEqual(resumed.dailyMinutes, 4)
        XCTAssertEqual(resumed.todayCompleted, 1)
        XCTAssertEqual(resumed.presentation?.id, choice.id)
        XCTAssertEqual(resumed.presentation?.exercise, choice.exercise)
        XCTAssertEqual(resumed.presentation?.load, choice.load)
        XCTAssertEqual(resumed.queue.count, words.count + 1)
        XCTAssertEqual(Set(resumed.queue), Set(words))
        try resumed.answer(choice.exercise.entry.id, for: choice.id)
        try resumed.next(choice.id)
        var intervening = Set([choice.exercise.entry])
        for _ in 0..<2 {
            let shown = try show(resumed)
            XCTAssertGreaterThan(try XCTUnwrap(shown.load), 0)
            intervening.insert(shown.exercise.entry)
            try resumed.reveal(true, for: shown.id)
            try resumed.answer(shown.exercise.entry.id, for: shown.id)
            try resumed.next(shown.id)
        }
        XCTAssertEqual(intervening.count, 3)
        XCTAssertFalse(intervening.contains(card.exercise.entry))
        XCTAssertTrue(resumed.isRetry)
        XCTAssertEqual(try show(resumed).exercise, card.exercise)
    }

    func testResumingVisibleAnswersStartsANewExposureWithoutAwardingDelayedSuccess() throws {
        let word = words[0]
        for resumeCorrection in [false, true] {
            let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let original = try session(url: file)
            try original.add([word])
            try original.record(.exposed([words[1].id, words[2].id, words[4].id], now))
            try original.startActivity()
            let card = try show(original)
            try original.reveal(true, for: card.id)
            if resumeCorrection {
                try original.rate(true, for: card.id)
                original.memory.practice(words[1].id, at: now)
                let choice = try show(original)
                let wrong = try XCTUnwrap(choice.exercise.options.first { $0.id != word.id })
                try original.answer(wrong.id, for: choice.id)
            }
            try original.stopActivity()
            now.addTimeInterval(2 * 86400)
            let resumed = try session(url: file)
            let id = try XCTUnwrap(resumed.presentation).id
            try resumed.startActivity()
            XCTAssertEqual(resumed.memory.status(word.id, direction: .englishToChinese, at: now).lastExposure, now)
            now.addTimeInterval(3)
            if resumeCorrection { try resumed.next(id) } else { try resumed.rate(true, for: id) }
            resumed.memory.practice(words[1].id, at: now)
            let next = try show(resumed)
            try resumed.reveal(true, for: next.id)
            try resumed.answer(word.id, for: next.id)
            XCTAssertEqual(resumed.feedback?.correct, true)
            let replay = try session(url: file)
            let status = replay.memory.status(word.id, direction: next.exercise.direction, at: now)
            XCTAssertEqual(status.delayedSuccesses, 0)
        }
    }

    func testFeedbackReadTomorrowKeepsCompletionOnSubmissionDay() throws {
        let original = try session()
        try original.add(words)
        let card = try show(original)
        try original.reveal(true, for: card.id)
        try original.rate(true, for: card.id)
        let question = try show(original)
        try original.answer(question.exercise.entry.id, for: question.id)
        let submitted = original.plan.day(containing: now)
        now.addTimeInterval(86400)
        let resumed = try session()
        try resumed.startActivity()
        now.addTimeInterval(8)
        try resumed.next(question.id)
        let replay = try session()
        XCTAssertEqual(replay.todayCompleted, 0)
        XCTAssertEqual(replay.completed[submitted], 2)
        XCTAssertEqual(replay.spentSeconds, 8)
    }

    func testOptionalRoundReviewsPractisedWordsWithoutSpendingRegularQuota() throws {
        let study = try session()
        try study.add(words)
        try study.setDailyMinutes(1)
        try study.startActivity()
        let card = try show(study)
        now.addTimeInterval(60)
        try study.reveal(true, for: card.id)
        try study.rate(true, for: card.id)
        XCTAssertTrue(study.todayFinished)
        let target = study.todayTarget
        let queue = study.queue
        let index = study.index

        XCTAssertTrue(try study.startExtraPractice())
        let extra = try show(study, extra: true)
        XCTAssertEqual(extra.exercise.entry, card.exercise.entry)
        XCTAssertEqual(extra.extra, true)
        try study.reveal(true, for: extra.id)
        if extra.exercise.mode == .card {
            try study.rate(true, for: extra.id)
        } else {
            try study.answer(extra.exercise.entry.id, for: extra.id)
            XCTAssertEqual(study.feedback?.correct, true)
            try study.next(extra.id)
        }
        try study.prepareNext(extraPractice: true)
        XCTAssertNil(study.current)
        XCTAssertEqual(study.queue, queue)
        XCTAssertEqual(study.index, index)
        XCTAssertEqual(study.todayTarget, target)
        XCTAssertEqual(study.todayExtraCompleted, 1)
        XCTAssertEqual(study.completed[study.plan.day(containing: now)], 1)
        XCTAssertEqual(study.spentSeconds, 60)
        let replay = try session()
        XCTAssertEqual(replay.queue, queue)
        XCTAssertEqual(replay.index, index)
        XCTAssertEqual(replay.todayExtraCompleted, 1)
        XCTAssertTrue(try replay.startExtraPractice())
    }

    func testYesterdayExtraActivityCannotSpendTodaysRegularMinute() throws {
        let original = try session()
        try original.add(words)
        try original.setDailyMinutes(1)
        try original.startActivity()
        let card = try show(original)
        now.addTimeInterval(60)
        try original.reveal(true, for: card.id)
        try original.rate(true, for: card.id)
        let extra = try show(original, extra: true)
        try original.stopActivity()
        now.addTimeInterval(86400)
        let resumed = try session()
        try resumed.startActivity()
        now.addTimeInterval(60)
        XCTAssertEqual(resumed.spentSeconds, 0)
        try resumed.answer(extra.exercise.entry.id, for: extra.id)
        try resumed.next(extra.id)
        let replay = try session()
        XCTAssertEqual(replay.spentSeconds, 0)
        XCTAssertEqual(replay.todayExtraCompleted, 1)
        XCTAssertEqual(replay.extraElapsed[replay.plan.day(containing: now)], 60)
        XCTAssertEqual(replay.completed[replay.plan.day(containing: now), default: 0], 0)
        try replay.prepareNext()
        XCTAssertNotNil(replay.current)
    }

    private func lookupBeforeChoice() throws -> StudySession {
        let study = try session()
        try study.add(Array(words.prefix(2)))
        let card = try show(study)
        try study.reveal(true, for: card.id)
        try study.rate(true, for: card.id)
        for word in words[1...4] {
            try study.open(word)
            now.addTimeInterval(1)
        }
        return study
    }

    func testExpiredInterveningLookupsPreserveIndependentAnswerAndDueDate() throws {
        let study = try lookupBeforeChoice()
        now.addTimeInterval(605)
        let question = try show(study)
        let word = words[1]
        XCTAssertEqual(question.exercise.entry, word)
        try study.answer(word.id, for: question.id)
        let direction = question.exercise.direction
        let before = study.memory.status(word.id, direction: direction, at: now)
        XCTAssertEqual(before.lastReview, now)
        XCTAssertNotNil(before.due)
        try expireLookups()
        let replay = try session()
        XCTAssertTrue(replay.recent.isEmpty)
        let after = replay.memory.status(word.id, direction: direction, at: now)
        XCTAssertEqual(after.lastReview, before.lastReview)
        XCTAssertEqual(after.due, before.due)
    }

    func testRepeatLookupInsidePromptWindowStillRestartsTheExposureClock() throws {
        let study = try lookupBeforeChoice()
        let word = words[1]
        now.addTimeInterval(41)
        try study.open(word)
        XCTAssertEqual(study.memory.status(word.id, direction: .chineseToEnglish, at: now).lastExposure, now)
        let resumed = try session()
        XCTAssertEqual(resumed.memory.status(word.id, direction: .chineseToEnglish, at: now).lastExposure, now)
        now.addTimeInterval(564)
        let question = try show(resumed)
        XCTAssertEqual(question.exercise.entry, word)
        try resumed.answer(word.id, for: question.id)
        let replay = try session()
        XCTAssertEqual(replay.feedback?.correct, true)
        XCTAssertNil(replay.memory.status(word.id, direction: question.exercise.direction, at: now).lastReview)
    }

    func testOpeningADictionaryEntryExposesEverySenseButCountsOnlyTheSelectedLookup() throws {
        let noun = StudyWord(id: "saw-noun", word: "saw", aliases: [], partOfSpeech: "名詞",
                             meaning: "鋸子", example: "", translation: "")
        let verb = StudyWord(id: "saw-verb", word: "saw", aliases: [], partOfSpeech: "動詞",
                             meaning: "鋸開", example: "", translation: "")
        let catalog = Catalog(words: [noun, verb] + words, version: "saw")
        let study = try session(catalog: catalog)
        try study.add([verb])
        try study.record(.exposed(words.prefix(3).map(\.id), now))
        study.memory.practice(words[0].id, at: now)
        let card = try show(study)
        try study.reveal(true, for: card.id)
        try study.rate(true, for: card.id)
        now.addTimeInterval(601)
        let choice = try show(study)
        XCTAssertEqual(choice.exercise.entry, verb)
        XCTAssertNotEqual(choice.exercise.mode, .card)

        let landing = try XCTUnwrap(catalog.dictionaryMatches(catalog.search("saw")).first)
        XCTAssertEqual(landing, noun)
        try study.open(landing)
        now.addTimeInterval(20)
        try study.open(landing)

        let resumed = try session(catalog: catalog)
        XCTAssertEqual(resumed.memory.status(verb.id, direction: choice.exercise.direction, at: now).lastExposure, now)
        try resumed.answer(verb.id, for: choice.id)
        XCTAssertEqual(resumed.feedback?.correct, true)
        XCTAssertEqual(resumed.feedback?.evidence.eligible, false)
        XCTAssertNil(resumed.memory.status(verb.id, direction: choice.exercise.direction, at: now).lastReview)

        for _ in 0..<2 {
            now.addTimeInterval(86_400)
            XCTAssertFalse(resumed.diagnosticIDs.contains(verb.id))
            try resumed.open(landing)
        }
        let day = resumed.plan.day(containing: now)
        XCTAssertEqual(resumed.recent, [noun])
        XCTAssertTrue(resumed.insights.shouldSuggest(noun.id, on: day))
        XCTAssertFalse(resumed.insights.shouldSuggest(verb.id, on: day))
        XCTAssertFalse(resumed.diagnosticIDs.contains(verb.id))
    }

    func testComparisonUsesFinishedCorrectionTimeWithTheSamePreAnswerPace() throws {
        func comparison(correction: Double) throws -> Double {
            let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let study = try session(url: file)
            try study.add(Array(words.prefix(6)))
            for _ in 0..<7 {
                try practiceForComparison(study, correction: correction)
                now.addTimeInterval(86400)
            }
            let comparison = study.memory.snapshot.retention
            XCTAssertEqual(comparison, try session(url: file).memory.snapshot.retention)
            XCTAssertEqual(comparison.fixed.seconds, comparison.dynamic.seconds)
            return comparison.fixed.seconds
        }
        let slow = try comparison(correction: 14)
        let fast = try comparison(correction: 2)
        XCTAssertGreaterThan(slow, fast)
    }

    private func practiceForComparison(_ study: StudySession, correction: Double) throws {
        try study.startActivity()
        for _ in study.enrolledWords {
            let shown = try show(study)
            now.addTimeInterval(3)
            try study.reveal(true, for: shown.id)
            if shown.exercise.mode == .card {
                now.addTimeInterval(correction)
                try study.rate(true, for: shown.id)
            } else {
                // Probe later reviews independently: only reveal a correction for a word already done today.
                let completed = study.queue.prefix(study.index)
                let distractors = shown.exercise.options.filter { $0.id != shown.exercise.entry.id }
                let wrong = try XCTUnwrap(distractors.first(where: completed.contains) ?? distractors.first)
                try study.answer(completed.contains(wrong) ? wrong.id : shown.exercise.entry.id, for: shown.id)
                now.addTimeInterval(correction)
                try study.next(shown.id)
            }
        }
        try study.stopActivity()
    }

    func testChangedBudgetOrScopeCancelsOnlyTodaysComparisonOnReplay() throws {
        func days(after change: (StudySession) throws -> Void) throws -> Int {
            let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let study = try session(url: file)
            try study.add(Array(words.prefix(6)))
            for day in 0..<4 {
                try practiceForComparison(study, correction: 2)
                if day == 1 { try change(study) }
                now.addTimeInterval(86400)
            }
            let days = study.memory.snapshot.retention.days
            XCTAssertEqual(try session(url: file).memory.snapshot.retention.days, days)
            return days
        }
        XCTAssertEqual(try days { _ in }, 1)
        XCTAssertEqual(try days { study in
            try study.setTodayMinutes(15)
            try study.setDailyMinutes(10)
        }, 1)
        XCTAssertEqual(try days { try $0.setTodayMinutes(5) }, 0)
        XCTAssertEqual(try days { try $0.add([words[6]]) }, 0)
        XCTAssertEqual(try days { study in
            try study.saveExam(StudyExam(id: UUID(), name: "考試", deadline: now.addingTimeInterval(7 * 86400),
                                         timeZoneID: "UTC", items: [ExamItem(term: "unlisted", wordID: nil)]))
        }, 0)
    }

    func testLongerDelayedChoicesReduceTheDailyPlanBeforePractice() throws {
        let otherURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: otherURL) }
        let short = try session(delay: 1)
        let long = try session(delay: 30, url: otherURL)
        for session in [short, long] {
            try session.add(words)
            try session.setDailyMinutes(2)
            try session.prepareToday()
        }
        XCTAssertLessThan(long.todayTarget, short.todayTarget)
        XCTAssertEqual(try session(delay: 1, url: otherURL).todayTarget, long.todayTarget)
    }

    func testOptionSelectionIgnoresFirst100Milliseconds() throws {
        func check(_ shown: Presentation, in study: StudySession, revealedAt: Date) throws {
            let completed = study.answerCount
            let option = shown.exercise.entry.id
            try study.selectOption(option, for: shown.id, visibleFor: .milliseconds(99))
            XCTAssertEqual(study.answerCount, completed)
            XCTAssertNil(study.feedback)
            XCTAssertEqual(study.presentation?.id, shown.id)
            XCTAssertEqual(study.phase, .choosing)

            now.addTimeInterval(0.001)
            try study.selectOption(option, for: shown.id, visibleFor: .milliseconds(100))
            XCTAssertEqual(study.answerCount, completed + 1)
            XCTAssertEqual(study.feedback?.option.id, option)
            XCTAssertEqual(study.feedback?.date, now)
            XCTAssertEqual(study.feedback?.reveal.date, revealedAt)
        }

        let (original, ordinary) = try openChoice()
        XCTAssertEqual(ordinary.exercise.mode, .choice)
        now.addTimeInterval(0.099)
        try check(ordinary, in: original, revealedAt: ordinary.date)
        try original.next(ordinary.id)

        let delayed = try show(original)
        XCTAssertEqual(delayed.exercise.mode, .delayed)
        now.addTimeInterval(Double(delayed.delaySeconds))
        try original.reveal(false, for: delayed.id)
        let revealedAt = now
        now.addTimeInterval(90)
        let restored = try session()
        XCTAssertTrue(restored.revealed)
        try check(delayed, in: restored, revealedAt: revealedAt)
    }

    func testDelayUpgradeKeepsOpenQuestionAndRestoresEarlyRevealThroughRelaunch() throws {
        let (original, choice) = try openChoice()
        try original.answer(choice.exercise.entry.id, for: choice.id)
        try original.next(choice.id)
        try original.startActivity()
        let old = try show(original)
        XCTAssertEqual(old.exercise.mode, .delayed)
        now.addTimeInterval(1)
        try original.stopActivity()

        let upgraded = try session(delay: 3)
        XCTAssertEqual(upgraded.presentation?.id, old.id)
        XCTAssertEqual(upgraded.presentation?.delaySeconds, 4)
        XCTAssertEqual(upgraded.presentation?.duration, old.duration)
        XCTAssertEqual(upgraded.waitedSeconds, 1)
        XCTAssertNil(upgraded.presentation?.delayExperimentVersion)
        try upgraded.startActivity()
        now.addTimeInterval(3)
        try upgraded.reveal(false, for: old.id)
        now.addTimeInterval(2)
        try upgraded.answer(old.exercise.entry.id, for: old.id)
        try upgraded.next(old.id)
        let ordinary = try show(upgraded)
        XCTAssertNil(ordinary.delayExperimentVersion)
        now.addTimeInterval(2)
        try upgraded.answer(ordinary.exercise.entry.id, for: ordinary.id)
        try upgraded.next(ordinary.id)
        let fresh = try show(upgraded)
        XCTAssertEqual(fresh.exercise.mode, .delayed)
        XCTAssertEqual(fresh.delayExperimentVersion, ChoiceDelayExperiment.version)
        XCTAssertEqual(fresh.delaySeconds, 3)
        XCTAssertEqual(fresh.duration?.delay, fresh.delaySeconds)
        now.addTimeInterval(1)
        try upgraded.reveal(true, for: fresh.id)
        try upgraded.stopActivity()

        now.addTimeInterval(90)
        let resumed = try session(delay: 3)
        XCTAssertEqual(resumed.presentation?.id, fresh.id)
        XCTAssertEqual(resumed.presentation?.duration, fresh.duration)
        XCTAssertEqual(resumed.presentation?.delaySeconds, fresh.delaySeconds)
        XCTAssertTrue(resumed.revealed)
        try resumed.startActivity()
        now.addTimeInterval(2)
        let wrong = try XCTUnwrap(fresh.exercise.options.first { $0 != fresh.exercise.entry })
        try resumed.answer(wrong.id, for: fresh.id)
        XCTAssertEqual(try delayResults(resumed).warmUpRemaining, 20)
        now.addTimeInterval(5)
        try resumed.next(fresh.id)
        try resumed.stopActivity()

        func cached() throws -> StudySession {
            try StudySession(catalog: resumed.catalog, url: url, policy: resumed.policy,
                             calendar: resumed.plan.calendar, history: .recent, now: { self.now })
        }
        _ = try cached()
        let restored = try cached()
        for study in [resumed, restored, try session(delay: 3)] {
            XCTAssertEqual(try delayResults(study).warmUpRemaining, 19)
            XCTAssertEqual(study.memory.status(fresh.exercise.entry.id, direction: fresh.exercise.direction,
                                               at: now).lastReview, now.addingTimeInterval(-5))
        }
        try restored.pause(fresh.id)
        for study in [restored, try session(delay: 3)] {
            XCTAssertEqual(try delayResults(study).warmUpRemaining, 20)
            XCTAssertEqual(study.excludedAnswers, [fresh.id])
        }
    }

    // Read only the checkpoint statistics needed to distinguish a missing probe from a failed one.
    private struct DelayResults: Decodable {
        struct Sample: Decodable { let count: Int; let mean: Double }
        struct Group: Decodable { let assigned: Int; let seconds, recall: Sample }
        struct Batch: Decodable { let groups: [Int: Group] }
        let warmUpRemaining: Int
        let batches: [Batch]
    }

    private func delayResults(_ study: StudySession) throws -> DelayResults {
        try JSONDecoder().decode(DelayResults.self, from: JSONEncoder().encode(study.delayExperiment))
    }

    private func presentDelayQuestion(_ study: StudySession, _ word: StudyWord, mode: Exercise.Mode = .delayed,
                                      reverse: Bool = false, extra: Bool = false) throws -> UUID {
        let options = mode == .card ? [] : [word] + Array(words.filter { $0 != word }.prefix(3))
        let exercise = Exercise(entry: word, mode: mode, direction: reverse ? .chineseToEnglish : .englishToChinese,
                                options: options)
        let shown = Presentation(id: UUID(), exercise: exercise, version: study.catalog.version, date: now,
                                 delaySeconds: 3, delayExperimentVersion: mode == .delayed ? ChoiceDelayExperiment.version : nil,
                                 day: study.plan.savedDay(containing: now), duration: study.estimate(exercise, first: true), extra: extra)
        try study.record(.shown(shown))
        return shown.id
    }

    private func warmedUpDelaySession() throws -> StudySession {
        let study = try session(delay: 3, catalog: .preview)
        try study.add(study.catalog.words)
        try study.startActivity()
        for word in study.catalog.words.suffix(20) {
            let id = try presentDelayQuestion(study, word)
            now.addTimeInterval(3)
            try study.reveal(false, for: id)
            now.addTimeInterval(2)
            try study.answer(word.id, for: id)
            try study.next(id)
        }
        return study
    }

    func testResumingCorrectionPreservesTheSubmittedDelayProbeAndRestartsExposure() throws {
        let study = try warmedUpDelaySession()
        for word in words.prefix(2) {
            let id = try presentDelayQuestion(study, word)
            now.addTimeInterval(3)
            try study.reveal(false, for: id)
            now.addTimeInterval(2)
            try study.answer(word.id, for: id)
            try study.next(id)
        }
        try study.stopActivity()
        now.addTimeInterval(2 * 86400)
        try study.startActivity()
        for (index, word) in words.prefix(2).enumerated() {
            let id = try presentDelayQuestion(study, word, mode: .choice)
            now.addTimeInterval(2)
            try study.answer(words[2].id, for: id)
            XCTAssertEqual(study.feedback?.evidence.independentDelayProbe, true)
            if index == 1 {
                try study.stopActivity()
                now.addTimeInterval(30)
                try study.startActivity()
                XCTAssertEqual(study.memory.lastExposure(word.id), now)
            }
            now.addTimeInterval(5)
            try study.next(id)
            XCTAssertEqual(try delayResults(study).batches.first?.groups[3]?.recall.count, index + 1)
        }
        try study.stopActivity()
        let replay = try session(delay: 3, catalog: .preview)
        XCTAssertEqual(try delayResults(replay).batches.first?.groups[3]?.recall.count, 2)
        XCTAssertEqual(replay.memory.lastExposure(words[1].id), now.addingTimeInterval(-5))
    }

    func testDelayCostsIncludeEarlyWaitAndCorrectionAndOnlyIndependentProbesSurviveReplay() throws {
        var study = try warmedUpDelaySession()
        let catalog = study.catalog
        for word in words.prefix(5) {
            if word == words[3] {
                // Step 23 is delayed. This UUID draws the shorter arm after warm-up.
                let id = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000000"))
                try study.present(XCTUnwrap(study.current), id: id)
                let assigned = try XCTUnwrap(study.presentation)
                XCTAssertEqual(assigned.id, id)
                XCTAssertEqual(assigned.delaySeconds, 2)
                XCTAssertEqual(assigned.duration?.delay, 2)
                let restored = try session(delay: 3, catalog: catalog)
                XCTAssertEqual(restored.presentation?.id, id)
                XCTAssertEqual(restored.presentation?.duration, assigned.duration)
                XCTAssertEqual(restored.presentation?.delaySeconds, 2)
                try study.record(.expired(id, now))
            }
            let id = try presentDelayQuestion(study, word)
            now.addTimeInterval(1)
            try study.reveal(true, for: id)
            try study.stopActivity()
            now.addTimeInterval(100)
            try study.startActivity()
            now.addTimeInterval(word == words[4] ? 61 : 2)
            try study.answer(word == words[1] ? words[2].id : words[1].id, for: id)
            now.addTimeInterval(5)
            try study.next(id)
        }
        try study.stopActivity()
        try study.open(words[1])
        study = try study.clearingLookupHistory()
        XCTAssertTrue(study.recent.isEmpty)
        now.addTimeInterval(2 * 86400)
        try study.startActivity()
        let card = try presentDelayQuestion(study, words[2], mode: .card)
        try study.reveal(true, for: card)
        try study.rate(true, for: card)
        for word in words.prefix(5) {
            let id = try presentDelayQuestion(study, word, mode: .choice, reverse: word == words[3], extra: word == words[4])
            now.addTimeInterval(2)
            try study.answer(word.id, for: id)
            try study.next(id)
        }
        try study.stopActivity()
        for state in [study, try session(delay: 3, catalog: catalog)] {
            let group = try XCTUnwrap(delayResults(state).batches.first?.groups[3])
            XCTAssertEqual(group.assigned, 5)
            XCTAssertEqual(group.seconds.count, 4)
            XCTAssertEqual(group.seconds.mean, 8)
            XCTAssertEqual(group.recall.count, 1)
            XCTAssertEqual(group.recall.mean, 1)
        }
    }

    func testAnIndividualsRecordedPaceChangesTomorrowsTargetOnly() throws {
        let otherURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: otherURL) }
        let fast = try session()
        let slow = try session(url: otherURL)
        let cardOnly = try XCTUnwrap(words.first { $0.word == "look after" })
        for (student, seconds) in [(fast, 1.0), (slow, 15.0)] {
            try student.add([cardOnly])
            try student.startActivity()
            let target = student.todayTarget
            for _ in 0..<20 {
                let card = try show(student)
                now.addTimeInterval(seconds)
                try student.reveal(true, for: card.id)
                now.addTimeInterval(seconds)
                try student.rate(true, for: card.id)
            }
            try student.stopActivity()
            XCTAssertEqual(student.todayTarget, target)
        }
        XCTAssertEqual(fast.todayTarget, slow.todayTarget)
        now.addTimeInterval(86400)
        let a = try session()
        let b = try session(url: otherURL)
        try a.prepareToday()
        try b.prepareToday()
        XCTAssertGreaterThan(a.todayTarget, b.todayTarget)
    }

    func testDelayedChoiceMustFitRemainingBudgetEvenWhenCountIsBelowTarget() throws {
        let session = try session(delay: 30)
        try session.add(words)
        try session.setDailyMinutes(2)
        try session.startActivity()
        let card = try show(session)
        now.addTimeInterval(30)
        try session.reveal(true, for: card.id)
        now.addTimeInterval(20)
        try session.rate(true, for: card.id)
        let choice = try show(session)
        now.addTimeInterval(50)
        try session.answer(choice.exercise.entry.id, for: choice.id)
        try session.next(choice.id)
        XCTAssertEqual(session.spentSeconds, 100)
        XCTAssertLessThan(session.todayCompleted, session.todayTarget)
        try session.prepareNext()
        XCTAssertNil(session.current)
        let extra = try show(session, extra: true)
        XCTAssertEqual(extra.exercise.mode, .delayed)
        XCTAssertEqual(extra.delaySeconds, 30)
        XCTAssertEqual(extra.extra, true)
        try session.reveal(true, for: extra.id)
        try session.answer(extra.exercise.entry.id, for: extra.id)
        try session.next(extra.id)
        XCTAssertEqual(session.todayCompleted, 3)
        XCTAssertEqual(session.todayExtraCompleted, 1)
        XCTAssertEqual(try self.session().todayExtraCompleted, 1)
    }

    func testLongerDelayDrawCannotStartOverBudgetOrRedrawOnRepeatedPreparation() throws {
        let study = try session(delay: 3)
        try study.add(Array(words.prefix(2)))
        try study.record(.exposed([words[0].id, words[1].id, words[2].id, words[4].id], now))
        try study.startActivity()
        for step in 0..<65 {
            try study.prepareNext()
            let id = try XCTUnwrap(UUID(uuidString: String(format: "%08X-0000-4000-8000-000000000002", step)))
            try study.present(XCTUnwrap(study.current), id: id)
            let shown = try XCTUnwrap(study.presentation)
            if shown.exercise.mode == .card {
                now.addTimeInterval(8)
                try study.reveal(true, for: id)
                now.addTimeInterval(8.77)
                try study.rate(true, for: id)
            } else {
                if shown.exercise.mode == .delayed {
                    now.addTimeInterval(Double(shown.delaySeconds))
                    try study.reveal(false, for: id)
                }
                now.addTimeInterval(10)
                try study.answer(shown.exercise.entry.id, for: id)
                now.addTimeInterval(0.55)
                try study.next(id)
            }
        }
        let id = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        let entry = try XCTUnwrap(study.current)
        let question = Exercise.make(entry: entry, words: study.catalog.words, step: study.step)
        let remaining = Double(study.dailyMinutes * 60) - study.spentSeconds
        let preferred = study.estimate(question, first: false).seconds
        let longer = study.estimate(question, first: false, delay: 4).seconds
        XCTAssertEqual(study.delayExperiment.assigned(at: now, id: id), 4)
        XCTAssertLessThan(preferred, remaining)
        XCTAssertGreaterThan(longer, remaining)
        try study.present(entry, id: id)
        XCTAssertNil(study.presentation?.id)
        XCTAssertTrue(study.todayFinished)
        try study.prepareNext()
        XCTAssertNil(study.current)
        XCTAssertEqual(study.step, 65)
        try study.setTodayMinutes(16)
        let resumed = try show(study)
        XCTAssertEqual(resumed.id, id)
        XCTAssertEqual(resumed.delaySeconds, 4)
        XCTAssertEqual(resumed.duration?.delay, 4)
    }

    func testFinishedMinuteSurvivesTravelUntilFourInTheNewTimeZone() throws {
        now = try Date("2026-12-18T12:00:00+08:00", strategy: .iso8601)
        func open(_ zone: String) throws -> StudySession {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            return try StudySession(catalog: Catalog(words: words, version: "test"), url: url,
                                    calendar: calendar, now: { self.now })
        }
        let taipei = try open("Asia/Taipei")
        try taipei.add(words)
        try taipei.setTodayMinutes(1)
        try taipei.startActivity()
        let card = try show(taipei)
        now.addTimeInterval(60)
        try taipei.reveal(true, for: card.id)
        try taipei.rate(true, for: card.id)
        try taipei.stopActivity()
        XCTAssertTrue(taipei.todayFinished)

        let tokyo = try open("Asia/Tokyo")
        try tokyo.prepareNext()
        XCTAssertEqual(tokyo.todayMinutes, 1)
        XCTAssertEqual(tokyo.todayTarget, taipei.todayTarget)
        XCTAssertEqual(tokyo.todayCompleted, 1)
        XCTAssertEqual(tokyo.spentSeconds, 60)
        XCTAssertTrue(tokyo.todayFinished)
        now = try Date("2026-12-19T04:00:00+09:00", strategy: .iso8601)
        try tokyo.prepareNext()
        XCTAssertNil(tokyo.todayMinutes)
        XCTAssertEqual(tokyo.todayCompleted, 0)
        XCTAssertFalse(tokyo.todayFinished)
    }

    func testTodayOverrideResetsAtFourWithoutReplacingOrGradingTheOpenQuestion() throws {
        now = try Date("2027-01-15T03:59:56Z", strategy: .iso8601)
        let original = try session()
        try original.add(words)
        try original.setTodayMinutes(2)
        let target = original.todayTarget
        try original.setDailyMinutes(7)
        let card = try show(original)
        try original.reveal(true, for: card.id)
        try original.rate(true, for: card.id)
        let question = try show(original)
        let resumed = try session()
        XCTAssertEqual(resumed.dailyMinutes, 2)
        XCTAssertEqual(resumed.todayTarget, target)
        now.addTimeInterval(5)
        try resumed.prepareNext()
        XCTAssertEqual(resumed.presentation?.id, question.id)
        XCTAssertNil(resumed.todayMinutes)
        XCTAssertEqual(resumed.dailyMinutes, 7)
        XCTAssertGreaterThan(resumed.todayTarget, target)
        try resumed.answer(question.exercise.entry.id, for: question.id)
        try resumed.next(question.id)
        let replay = try session()
        XCTAssertEqual(replay.todayCompleted, 1)
        XCTAssertEqual(replay.answers.map(\.correct), [true])
        let status = replay.memory.status(question.exercise.entry.id, direction: question.exercise.direction, at: now)
        XCTAssertNil(status.lastReview)
        XCTAssertEqual(status.lastExposure, now)
    }

    func testTodayOnlyAdjustmentKeepsTheNormalBudgetObservationWindow() throws {
        let original = try session()
        try original.add(words)
        try original.prepareToday()
        now.addTimeInterval(14 * 86400)
        try original.prepareToday()
        XCTAssertTrue(original.recentUsage.remind)
        try original.setTodayMinutes(5)
        XCTAssertEqual(try session().recentDailySeconds, 0)
        now.addTimeInterval(86400)
        try original.prepareToday()
        XCTAssertTrue(try session().recentUsage.remind)
        try original.setDailyMinutes(5)
        XCTAssertNil(try session().recentDailySeconds)
    }

    func testReviewRetainsTheFullScopeAtPresentationAcrossExamEdits() throws {
        let study = try session()
        try study.add([words[0], words[1], words[2], words[6]])
        func exam(_ terms: [String], days: Int) -> StudyExam {
            StudyExam(id: UUID(), name: "段考", deadline: now.addingTimeInterval(Double(days) * 86400),
                      timeZoneID: "Asia/Taipei", items: terms.map { ExamItem(term: $0, wordID: nil) })
        }
        let first = exam(["unlisted", "another"], days: 1)
        try study.saveExam(first)
        try study.saveExam(exam(["UNLISTED"], days: 2))
        try study.saveExam(exam(["expired"], days: -1))
        let card = try show(study)
        try study.reveal(true, for: card.id)
        try study.rate(true, for: card.id)
        let question = try show(study)
        try study.removeExam(first.id)
        try study.add([words[4], words[5]])
        try study.answer(question.exercise.entry.id, for: question.id)
        let replay = try session()
        XCTAssertEqual(replay.answers.first?.evidence.scopeCount, 6)
    }

    func testSavedPhasesTrainOnceIncludingLastSliceAndExcludeBackground() throws {
        let original = try session()
        try original.add(words)
        try original.startActivity()
        let target = original.todayTarget
        let card = try show(original)
        let prediction = try XCTUnwrap(card.duration)
        XCTAssertNotNil(card.snapshot)
        now.addTimeInterval(2)
        try original.reveal(true, for: card.id)
        now.addTimeInterval(3)
        try original.cardPhase(.example, for: card.id)
        now.addTimeInterval(4)
        try original.stopActivity()
        now.addTimeInterval(600)
        let resumed = try session()
        XCTAssertEqual(resumed.phase, .example)
        XCTAssertEqual(resumed.slices.map(\.phase), [.recall, .reading, .example])
        XCTAssertEqual(resumed.slices.map(\.seconds), [2, 3, 4])
        try resumed.startActivity()
        now.addTimeInterval(1)
        try resumed.rate(true, for: card.id)
        XCTAssertEqual(resumed.durations.errors.bias, prediction.seconds - 10, accuracy: 0.001)
        XCTAssertTrue(resumed.answers.isEmpty)
        let choice = try show(resumed)
        now.addTimeInterval(6)
        try resumed.answer(choice.exercise.entry.id, for: choice.id)
        now.addTimeInterval(0.5)
        try resumed.next(choice.id)
        let delayed = try show(resumed)
        now.addTimeInterval(1.5)
        try resumed.stopActivity()
        now.addTimeInterval(90)
        let waiting = try session()
        XCTAssertEqual(waiting.waitedSeconds, 1.5)
        try waiting.startActivity()
        now.addTimeInterval(0.5)
        try waiting.reveal(true, for: delayed.id)
        now.addTimeInterval(7)
        try waiting.answer(XCTUnwrap(delayed.exercise.options.first { $0 != delayed.exercise.entry }).id,
                           for: delayed.id)
        now.addTimeInterval(5)
        try waiting.stopActivity()
        XCTAssertEqual(waiting.slices.map(\.phase), [.waiting, .waiting, .choosing, .correction])
        XCTAssertEqual(waiting.slices.map(\.seconds), [1.5, 0.5, 7, 5])
        try waiting.next(delayed.id)
        let replay = try session()
        XCTAssertEqual(replay.waitedSeconds, 0)
        XCTAssertEqual(replay.spentSeconds, 30.5)
        XCTAssertEqual(replay.durations.errors.count, 3)
        let sum = prediction.seconds + (try XCTUnwrap(choice.duration)).seconds + (try XCTUnwrap(delayed.duration)).seconds
        XCTAssertEqual(replay.durations.errors.bias, (sum - 30.5) / 3, accuracy: 0.001)
        XCTAssertEqual(replay.todayTarget, target)
    }

    func testLongEnrollmentHistoryReplaysInInsertionOrder() throws {
        let entries = (0..<1103).map {
            StudyWord(id: "id\($0)", word: "word\($0)", aliases: [], partOfSpeech: "noun",
                      meaning: "義\($0)", example: "", translation: "")
        }
        let catalog = Catalog(words: entries.reversed(), version: "test")
        let study = try StudySession(catalog: catalog, url: url)
        let day = study.plan.savedDay(containing: now)
        try study.file.withDatabase { db in
            for word in entries {
                try StudySession.insert(.added([word.id], day: day, target: nil, batch: .dictionary(day.start)), into: db)
            }
        }
        let replay = try StudySession(catalog: catalog, url: url)
        XCTAssertEqual(replay.queue.map(\.id), entries.map(\.id))
    }

    func testCorruptEventAfterLongHistoryRollsBackExpiry() throws {
        _ = try session()
        let file = SQLiteFile(fileURL: url, schema: "")
        try file.withDatabase { db in
            try check(sqlite3_exec(db, """
                INSERT INTO events(data, expires) VALUES ('{"opened":{"_0":"demo-01","_1":0}}', 0);
                WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<1200)
                INSERT INTO events(data) SELECT '{"budget":{"minutes":10}}' FROM n;
                INSERT INTO events(data) VALUES ('{');
                """, nil, nil, nil), expected: SQLITE_OK, database: db)
        }
        XCTAssertThrowsError(try session()) { XCTAssertTrue($0 is DecodingError) }
        try file.withDatabase { db in
            try withStatement(db, sql: "SELECT count(*) FROM events WHERE expires = 0") { statement in
                try check(sqlite3_step(statement), expected: SQLITE_ROW, database: db)
                XCTAssertEqual(sqlite3_column_int(statement, 0), 1)
            }
        }
    }

    func testSuspendingPreviousAnswerKeepsOpenMatchingChoiceInForecastAndReview() throws {
        let study = try session(catalog: .preview)
        let word = try XCTUnwrap(study.catalog.words.first { $0.word == "gradually" })
        try study.record(.exposed(study.catalog.words.filter { $0.partOfSpeech == word.partOfSpeech }.map(\.id), now))
        let peers = study.catalog.words.filter { $0.partOfSpeech == word.partOfSpeech && $0.id != word.id }
        try study.open(word)
        try study.add([word])
        now.addTimeInterval(2 * 86400)
        let first = try show(study)
        try study.answer(word.id, for: first.id)
        try study.next(first.id)
        for peer in peers { study.memory.practice(peer.id, at: now) }
        now.addTimeInterval(10)
        let previous = try show(study)
        try study.answer(word.id, for: previous.id)
        try study.next(previous.id)

        now.addTimeInterval(2 * 86400)
        let resumed = try session(catalog: .preview)
        for peer in peers { resumed.memory.practice(peer.id, at: now.addingTimeInterval(-86400)) }
        let current = try show(resumed)
        XCTAssertEqual(current.exercise.questionID, previous.exercise.questionID)
        XCTAssertNotEqual(current.exercise.options, previous.exercise.options)
        try resumed.pause(previous.id)
        XCTAssertEqual(resumed.excludedAnswers, [previous.id])
        let exam = StudyExam(id: UUID(), name: "小考", deadline: now.addingTimeInterval(60),
                             timeZoneID: "UTC", items: [.init(term: word.word, wordID: word.id)])
        let progress = try XCTUnwrap(ExamForecast(session: resumed, exam: exam).simulate().first).progress
        XCTAssertEqual(progress.english.checked + progress.chinese.checked, 2)
        try resumed.reveal(true, for: current.id)
        try resumed.answer(word.id, for: current.id)
        for state in [resumed, try session(catalog: .preview)] {
            XCTAssertEqual(state.feedback?.evidence.eligible, true)
            XCTAssertEqual(state.memory.status(word.id, direction: current.exercise.direction, at: now).lastDelayedCorrect, true)
        }
        let regenerated = Exercise.make(entry: word, words: resumed.catalog.words, step: 1, paused: resumed.paused)
        XCTAssertEqual(regenerated.mode, .card)
    }

    func testSuspendingPreviousAnswerKeepsEarlierIdenticalReviewAndCurrentFeedback() throws {
        let study = try session()
        func answer(_ word: StudyWord, correct: Bool) throws -> Presentation {
            let exercise = Exercise(entry: word, mode: .choice, direction: .englishToChinese,
                                    options: Array(words.prefix(4)))
            let shown = Presentation(id: UUID(), exercise: exercise, version: "test", date: now,
                                     delaySeconds: 0, day: study.plan.savedDay(containing: now))
            try study.record(.shown(shown))
            try study.answer(correct ? word.id : words[3].id, for: shown.id)
            return shown
        }
        let first = try answer(words[0], correct: true)
        try study.next(first.id)
        now.addTimeInterval(2 * 86400)
        let previous = try answer(words[0], correct: false)
        try study.next(previous.id)
        let current = try answer(words[1], correct: true)
        XCTAssertEqual(study.memory.status(words[0].id, direction: .englishToChinese, at: now).lastReview, previous.date)
        try study.pause(previous.id)
        for state in [study, try session()] {
            XCTAssertEqual(state.answers.map(\.correct), [true, false, true])
            XCTAssertEqual(state.paused, [previous.exercise.questionID])
            XCTAssertEqual(state.presentation?.id, current.id)
            XCTAssertEqual(state.feedback?.exercise, current.exercise)
            XCTAssertEqual(state.memory.status(words[1].id, direction: .englishToChinese, at: now).lastReview, current.date)
            let status = state.memory.status(words[0].id, direction: .englishToChinese, at: now)
            XCTAssertEqual(status.lastReview, first.date)
            XCTAssertEqual(status.lastExposure, previous.date)
        }
    }

    func testLookupExpiryAndSuspensionCannotAddEvidenceDuringReplay() throws {
        let original = try session()
        try original.add(words)
        let card = try show(original)
        try original.reveal(true, for: card.id)
        try original.rate(false, for: card.id)
        let question = try show(original)
        let word = question.exercise.entry
        try original.open(word, at: now)
        now.addTimeInterval(2)
        try original.answer(word.id, for: question.id)
        try original.next(question.id)
        let delayed = try show(original)
        let other = delayed.exercise
        try original.reveal(false, for: delayed.id)
        try original.answer(other.entry.id, for: delayed.id)
        XCTAssertEqual(original.memory.status(other.entry.id, direction: other.direction, at: now).lastReview, now)
        try original.pause(delayed.id)
        XCTAssertNil(original.memory.status(other.entry.id, direction: other.direction, at: now).lastReview)
        try expireLookups()
        let replay = try session()
        XCTAssertTrue(replay.recent.isEmpty)
        XCTAssertEqual(replay.answers.map(\.correct), [true, true])
        for exercise in [card.exercise, question.exercise, other] {
            let status = replay.memory.status(exercise.entry.id, direction: exercise.direction, at: now)
            XCTAssertNil(status.lastReview)
            XCTAssertNotNil(status.lastExposure)
        }
    }

    private func expireLookups() throws {
        try SQLiteFile(fileURL: url, schema: "").withDatabase { db in
            try check(sqlite3_exec(db, "UPDATE events SET expires = 0 WHERE expires IS NOT NULL", nil, nil, nil),
                      expected: SQLITE_OK, database: db)
        }
    }

    func testMerelyReopeningDoesNotRenewAnUnansweredQuestion() throws {
        let original = try session()
        try original.add(words)
        let card = try show(original)
        try original.reveal(true, for: card.id)
        try original.rate(true, for: card.id)
        let question = try show(original)
        now.addTimeInterval(71 * 3600)
        let reopened = try session()
        try reopened.prepareNext()
        XCTAssertEqual(reopened.presentation?.id, question.id)
        now.addTimeInterval(3601)
        let resumed = try session()
        try resumed.prepareNext()
        XCTAssertNil(resumed.presentation)
        try resumed.answer(question.exercise.entry.id, for: question.id)
        XCTAssertTrue(resumed.answers.isEmpty)
        XCTAssertEqual(resumed.todayCompleted, 0)
        XCTAssertNotNil(resumed.current)
    }
}
