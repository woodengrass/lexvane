import Foundation
import SQLite3
import XCTest
@testable import Lexvane

final class BackupTests: XCTestCase {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let words = StudyWord.previewWords

    private func store(_ name: String, catalog: Catalog = .preview) -> StudyStore {
        StudyStore(folder: root.appending(path: name, directoryHint: .isDirectory), catalog: catalog,
                   policy: PracticePolicy(choiceCount: 4, choiceDelaySeconds: 4))
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func help(_ id: String, _ part: String) -> StudyWord {
        StudyWord(id: id, word: "help", aliases: [], partOfSpeech: part, meaning: "幫助", example: "", translation: "")
    }

    func testRemovingCompletedPredecessorsBeforeReplanningKeepsThePendingTail() throws {
        let first = help("verb", "動詞"), second = help("noun", "名詞")
        let walk = StudyWord(id: "walk", word: "walk", aliases: [], partOfSpeech: "動詞",
                             meaning: "步行", example: "", translation: "")
        let stroll = StudyWord(id: "stroll", word: "walk", aliases: [], partOfSpeech: "名詞",
                               meaning: "散步", example: "", translation: "")
        let original = [first, walk, second, stroll] + words.prefix(2)
        let old = Catalog(words: original, version: "before")
        let new = Catalog(senses: [DictionarySense(help("both", "動詞・名詞"), replaces: [first.id, second.id]),
                                   DictionarySense(words[2], replaces: [walk.id, stroll.id])]
                          + words.prefix(2).map { DictionarySense($0) }, version: "after")
        for count in 1...2 {
            let source = store("old\(count)", catalog: old)
            let study = try source.open()
            try study.add(original)
            try study.prepareNext()
            func show(_ word: StudyWord) throws -> UUID {
                let card = Exercise(entry: word, mode: .card, direction: .englishToChinese, options: [])
                let shown = Presentation(id: UUID(), exercise: card, version: old.version, date: Date(), delaySeconds: 0)
                try study.record(.shown(shown))
                try study.reveal(true, for: shown.id)
                return shown.id
            }
            for word in original.prefix(4) { try study.rate(true, for: show(word)) }
            let apple = try show(words[0])
            try study.removeAdditions(original.prefix(count).map(\.id))
            try study.prepareNext()
            try study.rate(true, for: apple)
            if count == 2 { _ = try show(words[1]) }
            let backup = try StudyBackup(data: source.export())
            let updated = store("old\(count)", catalog: new)
            let copy = store("copy\(count)", catalog: new)
            for session in [try updated.open(history: .recent), try updated.open(), try copy.prepare(backup)] {
                XCTAssertEqual(session.todayCompleted, 5)
                XCTAssertEqual(session.current, words[1])
                XCTAssertEqual(Array(session.queue.dropFirst(session.index)), [words[1]])
            }
        }
    }

    func testRemovalDuringFeedbackClosesOnlyTheOriginalSenseBeforeTheNextAnswer() throws {
        let verb = help("verb", "動詞"), noun = help("noun", "名詞"), merged = help("merged", "動詞・名詞")
        let other = Array(words.prefix(4))
        let old = Catalog(words: [verb, noun] + other, version: "before")
        let new = Catalog(senses: [DictionarySense(merged, replaces: [verb.id, noun.id])] + other.map { DictionarySense($0) },
                          version: "after")
        for exam in [true, false] {
            let name = exam ? "exam" : "personal"
            let source = store(name, catalog: old)
            let study = try source.open()
            let now = Date()
            let scope = StudyExam(id: UUID(), name: name, deadline: now.addingTimeInterval(86400), timeZoneID: "UTC",
                                  items: [verb, noun].map { ExamItem(term: $0.word, wordID: $0.id) })
            try study.add(other)
            if exam { try study.saveExam(scope) } else { try study.add([verb, noun]) }
            func answer(_ word: StudyWord) throws -> UUID {
                let question = Exercise(entry: word, mode: .choice, direction: .englishToChinese,
                                        options: [word] + other.dropFirst())
                let shown = Presentation(id: UUID(), exercise: question, version: old.version, date: now, delaySeconds: 0)
                try study.record(.shown(shown))
                try study.answer(word == verb ? other[1].id : word.id, for: shown.id)
                return shown.id
            }
            _ = try answer(verb)
            if exam {
                var edited = scope
                edited.items.removeFirst()
                try study.saveExam(edited)
            } else {
                try study.removeAdditions([verb.id])
            }
            let next = try answer(other[0])
            try study.next(next)
            let update = store(name, catalog: new)
            let replay = try update.open()
            XCTAssertEqual(replay.answers.map(\.correct), [false, true])
            XCTAssertEqual(replay.completed, study.completed)
            XCTAssertTrue(replay.enrolled.contains(merged.id))
            let restored = try store(name + "-copy", catalog: new).prepare(StudyBackup(data: source.export()))
            XCTAssertEqual(restored.answers.map(\.presentationID), study.answers.map(\.presentationID))
            XCTAssertEqual(restored.completed, study.completed)
        }
    }

    func testMergedReviewsUseTheShorterOfRecordedAndSharedExposureGaps() throws {
        let verb = help("verb", "動詞"), noun = help("noun", "名詞"), merged = help("merged", "動詞・名詞")
        let other = Array(words.prefix(3))
        let old = Catalog(words: [verb, noun] + other, version: "before")
        let new = Catalog(senses: [DictionarySense(merged, replaces: [verb.id, noun.id])] + other.map { DictionarySense($0) },
                          version: "after")
        let now = Date(timeIntervalSince1970: 1_795_312_800)
        func reviews(_ name: String, _ sequence: [StudyWord]) throws -> StudySession {
            let study = try store(name, catalog: old).open()
            try study.add(old.words)
            for (i, word) in sequence.enumerated() {
                let date = now.addingTimeInterval([0, 28, 30][i] * 86400)
                let day = study.plan.savedDay(containing: date)
                let question = Exercise(entry: word, mode: .choice, direction: .englishToChinese, options: [word] + other)
                let shown = Presentation(id: UUID(), exercise: question, version: old.version, date: date, delaySeconds: 0, day: day)
                try study.record(.shown(shown))
                let gaps: [Double] = name == "one" ? [2, 27, 1] : [2, 29, 29]
                let evidence = ReviewEvidence(version: 2, day: day, presentedAt: date, scopeCount: 5, eligible: true,
                                              reviewGap: .days(gaps[i]), daysLeft: nil, budget: 900)
                let submitted = date.addingTimeInterval(5)
                try study.record(.recognized(shown.id, optionID: word.id, choice: word.meaning, submitted, evidence: evidence))
                try study.record(.advanced(shown.id, submitted, day: day))
            }
            return try store(name, catalog: new).open()
        }
        let alternating = try reviews("both", [verb, noun, verb])
        let single = try reviews("one", [verb, verb, verb])
        XCTAssertEqual(alternating.memory.status(merged.id, direction: .englishToChinese, at: now).due,
                       single.memory.status(merged.id, direction: .englishToChinese, at: now).due)
    }

    func testFurtherMergeAndReversedMergeRetainOriginalSourcesThroughBackup() throws {
        let verb = help("verb", "動詞"), noun = help("noun", "名詞")
        let adjective = words[0], person = words[1], third = words[2]
        let old = Catalog(words: [verb, noun, adjective, person, third], version: "before")
        let merged = help("merged", "動詞・名詞"), combined = words[3]
        let middle = Catalog(senses: [DictionarySense(merged, replaces: [verb.id, noun.id]),
                                      DictionarySense(combined, replaces: [adjective.id, person.id]),
                                      DictionarySense(third)], version: "middle")
        let final = help("final", "動詞・名詞"), restoredAdjective = words[4], restoredPerson = words[5]
        let latest = Catalog(senses: [DictionarySense(final, replaces: [merged.id, third.id]),
                                      DictionarySense(restoredAdjective, replaces: [adjective.id]),
                                      DictionarySense(restoredPerson, replaces: [person.id])], version: "latest")
        let source = store("source", catalog: old)
        let session = try source.open()
        try session.add([verb, noun, adjective, third])
        let now = Date()
        try session.saveExam(StudyExam(id: UUID(), name: "test", deadline: now.addingTimeInterval(86400), timeZoneID: "UTC",
                                       items: [ExamItem(term: person.word, wordID: person.id)]))
        try session.prepareToday()
        let card = Exercise(entry: person, mode: .card, direction: .englishToChinese, options: [])
        let shown = Presentation(id: UUID(), exercise: card, version: old.version, date: now, delaySeconds: 0)
        try session.record(.shown(shown))
        try session.reveal(true, for: shown.id)
        let before = try StudyBackup(data: source.export())
        let intermediate = store("source", catalog: middle)
        _ = try intermediate.open(history: .recent)
        let resumed = try intermediate.open(history: .recent)
        XCTAssertEqual(try StudyBackup(data: intermediate.export()).events, before.events)
        try resumed.rate(true, for: shown.id)
        try resumed.setDailyMinutes(12)
        let backup = try StudyBackup(data: intermediate.export())
        XCTAssertTrue(backup.events.starts(with: before.events))
        let updated = store("source", catalog: latest)
        let target = store("copy", catalog: latest)
        for s in [try updated.open(history: .recent), try updated.open(), try target.prepare(backup)] {
            XCTAssertEqual(s.additionIDs, [final.id, restoredAdjective.id])
            XCTAssertEqual(s.examEnrollmentIDs, [restoredPerson.id])
            XCTAssertEqual(s.todayCompleted, 1)
            XCTAssertEqual(s.memory.lastExposure(restoredPerson.id), session.memory.lastExposure(person.id))
            XCTAssertNil(s.memory.lastExposure(restoredAdjective.id))
            XCTAssertEqual(Set(s.queue.dropFirst(s.index).map(\.id)), [final.id, restoredAdjective.id])
        }
    }

    func testMergedSensesReplayBothHistoriesAndResumeOneItemAfterUpgradeAndRestore() throws {
        let verb = help("verb", "動詞"), noun = help("noun", "名詞"), merged = help("merged", "動詞・名詞")
        let defaultHelp = StudyWord(id: "default", word: "help", aliases: [], partOfSpeech: "動詞",
                                    meaning: "避免", example: "", translation: "")
        let other = Array(words.prefix(3))
        let old = Catalog(words: [verb, noun] + other, version: "before")
        let new = Catalog(senses: [DictionarySense(defaultHelp), DictionarySense(merged, replaces: [verb.id, noun.id])]
                          + other.map { DictionarySense($0) },
                          version: "after")
        let source = store("before", catalog: old)
        let study = try source.open()
        let now = Date()
        try study.add([verb])
        try study.add([noun])
        try study.undoAddition()
        try study.add([noun] + other)
        try study.saveExam(StudyExam(id: UUID(), name: "Test", deadline: now.addingTimeInterval(86400), timeZoneID: "UTC",
                                     items: [verb, noun].map { ExamItem(term: $0.word, wordID: $0.id) }))
        try study.prepareToday()
        var dates: [Exercise.Direction: Date] = [:]
        for (i, word) in [verb, noun, verb].enumerated() {
            let direction: Exercise.Direction = i == 1 ? .chineseToEnglish : .englishToChinese
            let date = now.addingTimeInterval(Double(i - 3) * 86400)
            let day = study.plan.savedDay(containing: date)
            let question = Exercise(entry: word, mode: .choice, direction: direction, options: [word] + other)
            let shown = Presentation(id: UUID(), exercise: question, version: old.version, date: date, delaySeconds: 0, day: day)
            try study.record(.shown(shown))
            let evidence = ReviewEvidence(version: 2, day: day, presentedAt: date, scopeCount: 5, eligible: true,
                                          daysLeft: nil, budget: 600)
            try study.record(.recognized(shown.id, optionID: word.id, choice: question.label(for: word), date, evidence: evidence))
            if i == 2 { try study.pause(shown.id) } else { dates[direction] = date }
            try study.record(.advanced(shown.id, date, day: day))
        }
        try study.open(noun, at: now.addingTimeInterval(-10))
        try study.open(noun, at: now)
        let card = Exercise(entry: noun, mode: .card, direction: .englishToChinese, options: [])
        let open = Presentation(id: UUID(), exercise: card, version: old.version, date: now, delaySeconds: 0)
        try study.record(.shown(open))
        try study.reveal(true, for: open.id)
        let snapshot = try StudyBackup(data: source.export())
        let updated = store("before", catalog: new)
        let upgraded = try updated.open(history: .recent)
        XCTAssertEqual(upgraded.enrolled, Set([merged.id] + other.map(\.id)))
        let restored = try store("restored", catalog: new).prepare(snapshot)
        for session in [upgraded, restored, try updated.open(history: .recent)] {
            XCTAssertEqual(session.exams.first?.items.compactMap(\.wordID), [merged.id])
            let exam = try XCTUnwrap(session.exams.first)
            let draft = ExamScope(catalog: new).resolve("", selections: [:], keeping: exam.items)
            XCTAssertEqual(draft.rows.map(\.selected), [Set([merged.id])])
            XCTAssertEqual(draft.items, exam.items)
            let batch = new.preview("help", enrolled: session.additionIDs, selections: ["help": [merged.id]])
            XCTAssertEqual(batch.existing, [merged.id])
            XCTAssertTrue(batch.newWords.isEmpty)
            XCTAssertEqual(session.recent.map(\.id), [merged.id])
            XCTAssertEqual(session.answerCount, 3)
            XCTAssertEqual(session.paused, [Exercise.QuestionID(entryID: merged.id, direction: .englishToChinese,
                                                                optionIDs: Set([merged.id] + other.map(\.id)))])
            for (direction, date) in dates {
                XCTAssertEqual(session.memory.status(merged.id, direction: direction, at: now).lastReview, date)
            }
            XCTAssertEqual(session.presentation?.id, open.id)
            XCTAssertEqual(session.presentation?.exercise, card)
            XCTAssertEqual(session.presentation?.version, old.version)
            XCTAssertEqual(session.answers.last?.exercise.entry, verb)
            XCTAssertEqual(session.answers.last?.version, old.version)
            XCTAssertEqual(session.current, merged)
            XCTAssertTrue(session.revealed)
            XCTAssertEqual(session.queue.dropFirst(session.index).filter { $0 == merged }.count, 1)
        }
        XCTAssertEqual(try StudyBackup(data: updated.export()).events, snapshot.events)
        let exam = try XCTUnwrap(upgraded.exams.first)
        let draft = ExamScope(catalog: new).resolve("", selections: [:], keeping: exam.items)
        try upgraded.saveExam(StudyExam(id: exam.id, name: "Renamed", deadline: exam.deadline,
                                        timeZoneID: exam.timeZoneID, items: draft.items))
        try upgraded.rate(true, for: open.id)
        try upgraded.setDailyMinutes(12)
        let next = try store("again", catalog: new).prepare(StudyBackup(data: updated.export()))
        XCTAssertNil(next.presentation)
        XCTAssertEqual(next.queue.map(\.id), upgraded.queue.map(\.id))
        XCTAssertEqual(next.todayCompleted, upgraded.todayCompleted)
        XCTAssertEqual(next.exams.first?.name, "Renamed")
        XCTAssertEqual(next.exams.first?.items, exam.items)
    }

    func testUpgradePreservesRetryAfterLegacyCorrection() throws {
        try checkCorrectionOrder(restore: false)
    }

    func testRestorePreservesRetryAfterLegacyCorrection() throws {
        try checkCorrectionOrder(restore: true)
    }

    private func checkCorrectionOrder(restore: Bool) throws {
        let group = [0, 1, 2, 4, 5, 6].map { words[$0] }
        let catalog = Catalog(words: group, version: "retry")
        let source = store("source", catalog: catalog)
        let url = try source.open().file.fileURL
        var now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(43200)
        let session = try StudySession(catalog: catalog, url: url, now: { now })
        try session.setDailyMinutes(2)
        try session.add(group)
        try session.startActivity()
        for i in 0..<4 {
            // Replay the original shown order even if a newer scheduler would change it.
            let q = Exercise(entry: group[i], mode: i == 0 ? .card : .choice,
                             direction: .englishToChinese, options: i == 0 ? [] : Array(group.prefix(4)))
            let day = session.plan.savedDay(containing: now)
            let shown = Presentation(id: UUID(), exercise: q, version: catalog.version, date: now, delaySeconds: 3, day: day)
            try session.record(.shown(shown))
            now.addTimeInterval(13)
            if i == 0 { try session.reveal(true, for: shown.id) }
            now.addTimeInterval(13)
            if i == 0 {
                try session.rate(false, for: shown.id)
            } else {
                let selected = i == 2 ? group[3] : group[i]
                let evidence = ReviewEvidence(version: 2, day: day, presentedAt: shown.date, scopeCount: group.count,
                                              eligible: true, daysLeft: nil, budget: 120)
                try session.record(.recognized(shown.id, optionID: selected.id, choice: selected.meaning, now, evidence: evidence))
                try session.next(shown.id)
            }
        }
        try session.stopActivity()
        let db: URL
        if restore {
            let target = store("restored", catalog: catalog)
            let prepared = try target.prepare(StudyBackup(data: source.export()))
            try target.install(prepared, replacing: nil)
            db = prepared.file.fileURL
        } else {
            db = url
        }
        let reopened = try StudySession(catalog: catalog, url: db, history: .recent, now: { now })
        try reopened.prepareNext()
        XCTAssertEqual(reopened.todayCompleted, 4)
        XCTAssertEqual(reopened.spentSeconds, 104)
        XCTAssertEqual(reopened.queue.dropFirst(reopened.index).map(\.word), ["abandon", "expand", "hesitate"])
        XCTAssertTrue(reopened.isRetry)
        XCTAssertEqual(reopened.current, group[0])
        XCTAssertEqual(reopened.memory.status(group[3].id, direction: .englishToChinese, at: now).lastReview, now)
    }

    @MainActor
    func testNinetyMinuteSettingSurvivesBackupAndIncreasesThePlan() async throws {
        let source = store("source")
        let study = try source.open()
        let longer = try XCTUnwrap(DailyPlan.selectableMinutes.first { $0 == 90 })
        try study.add(words)
        try study.prepareToday()

        try await study.updateBudget(.normal(60))
        let shortPlan = study.todayTarget
        try await study.updateBudget(.normal(longer))
        XCTAssertGreaterThan(study.todayTarget, shortPlan)

        try await study.updateBudget(.today(60))
        let shortOverride = study.todayTarget
        try await study.updateBudget(.today(longer))
        XCTAssertGreaterThan(study.todayTarget, shortOverride)
        let longPlan = study.todayTarget

        let reopened = try source.open()
        let restored = try store("target").prepare(StudyBackup(data: source.export()))
        for session in [reopened, restored] {
            XCTAssertEqual(session.normalMinutes, 90)
            XCTAssertEqual(session.todayMinutes, 90)
            XCTAssertEqual(session.todayTarget, longPlan)
        }
    }

    func testRemovingAWordKeepsItsReviewAndResumesItAfterBackupRestore() throws {
        let source = store("source")
        let session = try source.open()
        try session.add(words)
        try session.prepareNext()
        try session.present(XCTUnwrap(session.current))
        let card = try XCTUnwrap(session.presentation)
        try session.reveal(true, for: card.id)
        try session.rate(true, for: card.id)
        try session.present(XCTUnwrap(session.current))
        let question = try XCTUnwrap(session.presentation)
        let word = question.exercise.entry
        try session.answer(word.id, for: question.id)
        let review = try XCTUnwrap(session.feedback?.date)
        try session.removeAdditions([word.id])
        try session.prepareNext()
        XCTAssertFalse(session.queue.contains(word))
        XCTAssertNotEqual(session.current, word)
        XCTAssertEqual(session.answers.map(\.presentationID), [question.id])

        let target = store("target")
        try target.install(target.prepare(StudyBackup(data: source.export())), replacing: nil)
        let reopened = try target.open(history: .recent)
        let restored = try target.open(history: .recent)
        XCTAssertEqual(restored.queue, reopened.queue)
        XCTAssertFalse(restored.enrolled.contains(word.id))
        XCTAssertFalse(restored.additionBatches.flatMap(\.words).contains(word))
        let direction = question.exercise.direction
        let date = session.now()
        let status = restored.memory.status(word.id, direction: direction, at: date)
        XCTAssertEqual(status.lastReview, review)
        XCTAssertNotNil(status.probability)
        try restored.addFromDictionary(word)
        let resumed = restored.memory.status(word.id, direction: direction, at: date)
        XCTAssertEqual(resumed.lastReview, review)
        XCTAssertEqual(resumed.probability, status.probability)
        XCTAssertTrue(restored.queue.contains(word))
    }

    func testDictionaryDayAndSubmissionsStaySeparateAndBatchRemovalKeepsExamEnrollment() throws {
        let source = store("source")
        let session = try source.open()
        try session.addFromDictionary(words[0])
        try session.add(Array(words[1...2]))
        try session.addFromDictionary(words[3])
        try session.add([words[4]])
        let exam = StudyExam(id: UUID(), name: "Quiz", deadline: .distantFuture, timeZoneID: "UTC",
                             items: [words[1], words[5]].map { ExamItem(term: $0.word, wordID: $0.id) })
        try session.saveExam(exam)
        try session.prepareToday()
        let batches = session.additionBatches
        XCTAssertEqual(batches.map(\.words), [[words[4]], [words[0], words[3]], Array(words[1...2])])
        try session.removeAdditions(batch: try XCTUnwrap(batches.last).id)
        try session.prepareToday()
        XCTAssertFalse(session.queue.contains(words[2]))
        XCTAssertTrue(session.queue.contains(words[1]))
        XCTAssertTrue(session.queue.contains(words[5]))
        XCTAssertEqual(session.exams, [exam])

        let target = store("target")
        let restored = try target.prepare(StudyBackup(data: source.export()))
        XCTAssertEqual(restored.additionBatches.map(\.words), [[words[4]], [words[0], words[3]]])
        XCTAssertEqual(restored.exams, [exam])
        XCTAssertEqual(restored.enrolled, session.enrolled)
        XCTAssertEqual(restored.queue, session.queue)
    }

    func testLegacyDeletedExamStillReplaysAnAnswerRecordedAfterDeletion() throws {
        let source = store("source")
        let session = try source.open()
        let exam = StudyExam(id: UUID(), name: "Quiz", deadline: Date.now.addingTimeInterval(86400), timeZoneID: "UTC",
                             items: words.map { ExamItem(term: $0.word, wordID: $0.id) })
        try session.saveExam(exam)
        try session.prepareNext()
        try session.present(XCTUnwrap(session.current))
        let card = try XCTUnwrap(session.presentation)
        try session.reveal(true, for: card.id)
        try session.rate(true, for: card.id)
        try session.present(XCTUnwrap(session.current))
        let question = try XCTUnwrap(session.presentation)
        try session.answer(question.exercise.entry.id, for: question.id)
        let answer = try XCTUnwrap(session.feedback)

        // Old clients could plan and answer with the exam already gone.
        var legacy = try StudyBackup(data: source.export())
        legacy.events = try legacy.events.flatMap { data -> [Data] in
            switch try JSONDecoder().decode(StudyEvent.self, from: data) {
            case .exam: [data, try JSONEncoder().encode(StudyEvent.removeExam(exam.id))]
            case .reconcileExamEnrollment: []
            default: [data]
            }
        }
        let target = store("target")
        try target.install(target.prepare(legacy), replacing: nil)
        let restored = try target.open(history: .recent)
        XCTAssertTrue(restored.enrolled.isEmpty)
        XCTAssertNil(restored.presentation)
        XCTAssertEqual(restored.answers.map(\.presentationID), [answer.presentationID])
        try restored.add([question.exercise.entry])
        let reopened = try target.open()
        XCTAssertEqual(reopened.enrolled, [question.exercise.entry.id])
        XCTAssertEqual(reopened.answers.map(\.presentationID), [answer.presentationID])
        XCTAssertEqual(reopened.memory.status(question.exercise.entry.id, direction: question.exercise.direction,
                                               at: Date.now).lastReview, answer.date)
    }

    func testRemovedDictionaryAnswerAndPreviousSuspensionSurviveBatchedRestore() throws {
        try roundTripRemovedAnswer(fromExam: false)
    }

    func testRemovedExamAnswerRemainsInScopeAsAGapAfterRestore() throws {
        try roundTripRemovedAnswer(fromExam: true)
    }

    private func roundTripRemovedAnswer(fromExam: Bool) throws {
        let source = store("source")
        let old = try source.open()
        let exam = StudyExam(id: UUID(), name: "期中考", deadline: Date.now.addingTimeInterval(86400), timeZoneID: "UTC",
                             items: words.map { ExamItem(term: $0.word, wordID: $0.id) })
        if fromExam { try old.saveExam(exam) } else { try old.add(words) }
        try old.prepareNext()
        try old.present(XCTUnwrap(old.current))
        let card = try XCTUnwrap(old.presentation)
        try old.reveal(true, for: card.id)
        try old.rate(true, for: card.id)
        try old.present(XCTUnwrap(old.current))
        let choice = try XCTUnwrap(old.presentation)
        let removed = choice.exercise.entry
        try old.answer(removed.id, for: choice.id)
        try old.next(choice.id)
        let next = try XCTUnwrap(old.current)
        let revised = Catalog(words: words.filter { $0 != removed }, version: "revised")
        let updated = store("source", catalog: revised)
        let target = store("target", catalog: revised)

        // A different installation still studying this ID must not silently lose it.
        XCTAssertThrowsError(try target.prepare(StudyBackup(data: source.export()))) {
            XCTAssertEqual($0 as? BackupFailure, .incompatible)
        }
        let reopened = try updated.open()
        XCTAssertEqual(reopened.current, next)
        XCTAssertEqual(reopened.answers.map(\.exercise), [choice.exercise])
        if !fromExam {
            // Put suspension and the new open question in a later SQLite replay batch.
            try reopened.file.withDatabase { db in
                for _ in 0..<1024 {
                    try StudySession.insert(.activity(day: StudyDay(start: .distantPast, offset: nil), seconds: 1), into: db)
                }
            }
            try reopened.present(next)
            try reopened.pause(choice.id)
        }
        let backup = try StudyBackup(data: updated.export())
        let legacy = StudyBackup(catalogVersion: revised.version, events: backup.events)
        XCTAssertEqual(try target.prepare(legacy).answers.map(\.presentationID), [choice.id])
        let restored = try target.prepare(backup)
        try target.install(restored, replacing: nil)
        let result = try target.open()
        XCTAssertEqual(try StudyBackup(data: target.export()).events, backup.events)
        XCTAssertEqual(result.answers.map(\.exercise), [choice.exercise])
        XCTAssertEqual(result.answers.map(\.version), [choice.version])
        XCTAssertEqual(result.answers.map(\.correct), [true])
        XCTAssertEqual(result.queue, old.queue.filter { $0 != removed })
        XCTAssertEqual(result.index, 1)
        XCTAssertEqual(result.current, next)
        XCTAssertFalse(result.enrolled.contains(removed.id))
        if fromExam {
            XCTAssertEqual(result.exams, [exam])
            let progress = try XCTUnwrap(result.exams.first).progress(memory: result.memory, at: .now, availableIDs: result.enrolled)
            XCTAssertEqual(progress.total, words.count)
            XCTAssertEqual(progress.missing, [ExamItem(term: removed.word, wordID: removed.id)])
        } else {
            XCTAssertEqual(result.excludedAnswers, [choice.id])
            XCTAssertEqual(result.paused, [choice.exercise.questionID])
            XCTAssertEqual(result.presentation?.id, try XCTUnwrap(reopened.presentation?.id))
            var invalid = backup
            invalid.events.append(try JSONEncoder().encode(StudyEvent.suspended(UUID(), Date())))
            XCTAssertThrowsError(try target.prepare(invalid)) { XCTAssertEqual($0 as? BackupFailure, .replay) }
        }
    }

    func testUndoAcrossCatalogRemovalPreservesOrderAndDoesNotAuthorizeLaterPlans() throws {
        let old = try store("source").open()
        let removed = words[0]
        try old.add([removed])
        try old.prepareToday()
        try old.undoAddition()
        let revised = Catalog(words: Array(words.dropFirst()), version: "revised")
        let updated = store("source", catalog: revised)
        let reopened = try updated.open()
        XCTAssertTrue(reopened.enrolled.isEmpty)
        try reopened.add([words[2], words[1]])
        let backup = try StudyBackup(data: updated.export())
        let target = store("target", catalog: revised)
        let legacy = StudyBackup(catalogVersion: revised.version, events: backup.events)
        XCTAssertEqual(try target.prepare(legacy).queue, [words[2], words[1]])
        try target.install(target.prepare(backup), replacing: nil)
        let result = try target.open()
        XCTAssertEqual(try StudyBackup(data: target.export()).events, backup.events)
        XCTAssertEqual(result.queue, [words[2], words[1]])
        XCTAssertEqual(result.undoableIDs, [words[2].id, words[1].id])
        try result.undoAddition()
        XCTAssertTrue(try target.open().enrolled.isEmpty)
        var invalid = backup
        invalid.events.append(try JSONEncoder().encode(StudyEvent.planned(day: result.plan.savedDay(containing: Date()), order: [removed.id])))
        XCTAssertThrowsError(try target.prepare(invalid)) { XCTAssertEqual($0 as? BackupFailure, .replay) }
    }

    func testOnlyAnAlreadyMissingUnseenExamItemCanRemainMissing() throws {
        let old = try store("source").open()
        let items = words.prefix(2).map { ExamItem(term: $0.word, wordID: $0.id) }
        try old.saveExam(StudyExam(id: UUID(), name: "期中考", deadline: .distantFuture, timeZoneID: "UTC", items: items))
        let revised = Catalog(words: Array(words.dropFirst()), version: "revised")
        let updated = store("source", catalog: revised)
        let local = try updated.open()
        let backup = try StudyBackup(data: updated.export())
        let target = store("target", catalog: revised)
        let restored = try target.prepare(backup)
        XCTAssertEqual(restored.exams, local.exams)
        XCTAssertEqual(restored.enrolled, [words[1].id])
        let unrelated = store("foreign", catalog: Catalog(words: Array(words.dropFirst(2)), version: revised.version))
        XCTAssertThrowsError(try unrelated.prepare(backup)) { XCTAssertEqual($0 as? BackupFailure, .incompatible) }
    }

    func testVersionedWithdrawalIsVisibleOnUpgradeAndRestoreEvenBeforeFirstQuestion() throws {
        let source = store("source")
        let old = try source.open()
        let retired = words[0], retained = words[1]
        try old.add([retired, retained])
        try old.open(retained)
        let exam = StudyExam(id: UUID(), name: "期中考", deadline: .distantFuture, timeZoneID: "UTC",
                             items: [retired, retained].map { ExamItem(term: $0.word, wordID: $0.id) })
        try old.saveExam(exam)
        let backup = try StudyBackup(data: source.export())
        let correction = CatalogCorrection(fromVersion: source.catalog.version, withdrawnQuestions: [],
                                           affectedSenseIDs: [retired.id], explanation: "已撤回舊義項。")
        let catalog = Catalog(words: Array(words.dropFirst()), version: "next", corrections: [correction])
        let target = store("target", catalog: catalog)
        let foreign = StudyBackup(catalogVersion: "unrelated", events: backup.events)
        XCTAssertThrowsError(try target.prepare(foreign)) { XCTAssertEqual($0 as? BackupFailure, .incompatible) }
        func check(_ session: StudySession) {
            XCTAssertEqual(session.correctionNotices, [correction.explanation])
            XCTAssertEqual(session.additionBatches.flatMap(\.words), [retained])
            XCTAssertEqual(session.enrolled, [retained.id])
            XCTAssertEqual(session.exams, [exam])
            XCTAssertEqual(session.exams.first?.progress(memory: session.memory, at: .now,
                                                        availableIDs: session.enrolled).missing, [exam.items[0]])
            XCTAssertNotNil(session.memory.status(retained.id, direction: .englishToChinese, at: .now).lastExposure)
        }
        check(try store("source", catalog: catalog).open())
        check(try target.prepare(backup))
    }

    func testClearLookupsKeepsReviewsAndProtectsTheOpenQuestionAcrossBackup() throws {
        let source = store("device")
        let study = try source.open()
        try study.add(words)
        try study.setDailyMinutes(11)
        let now = Date()
        let word = words[0]
        let other = words[1]
        func show(at date: Date) throws -> UUID {
            let exercise = Exercise(entry: word, mode: .choice, direction: .englishToChinese,
                                    options: Array(words.prefix(4)))
            let item = Presentation(id: UUID(), exercise: exercise, version: study.catalog.version, date: date,
                                    delaySeconds: 0, day: study.plan.savedDay(containing: date), spacedAtPresentation: true)
            try study.record(.shown(item))
            return item.id
        }
        let past = now.addingTimeInterval(-3 * 86400)
        try study.open(word, at: past.addingTimeInterval(-90000))
        let first = try show(at: past)
        let evidence = ReviewEvidence(version: 2, day: study.plan.savedDay(containing: past), presentedAt: past,
                                      scopeCount: 4, eligible: true, lastExposure: past.addingTimeInterval(-90000),
                                      daysLeft: nil, budget: 660, spacedAtPresentation: true)
        try study.record(.recognized(first, optionID: word.id, choice: "原始答案", past, evidence: evidence))
        try study.next(first)
        let due = try XCTUnwrap(study.memory.status(word.id, direction: .englishToChinese, at: now).due)
        try study.open(other, at: past)
        try study.record(.insight(.dismissLookup(other.id, past)))
        try study.record(.planned(day: study.plan.savedDay(containing: now), order: words.map(\.id),
                                  reasons: [other.id: "查詢後診斷"]))
        let current = try show(at: now)
        try study.open(word)
        try study.open(word)
        XCTAssertTrue(study.diagnosticIDs.contains(other.id))
        let cleared = try study.clearingLookupHistory()
        let backup = try StudyBackup(data: source.export())
        XCTAssertTrue(backup.exposures.isEmpty)
        for data in backup.events {
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(["opened", "dismissLookup", "lastExposure", "查詢後診斷"].contains(where: text.contains))
        }
        let target = store("restored")
        let restored = try target.prepare(backup)
        try target.install(restored, replacing: nil)
        for session in [cleared, try target.open()] {
            XCTAssertTrue(session.recent.isEmpty)
            XCTAssertFalse(session.hasLookupHistory)
            XCTAssertTrue(session.diagnosticIDs.isEmpty)
            XCTAssertNil(session.memory.status(other.id, direction: .englishToChinese, at: now).lastExposure)
            XCTAssertEqual(session.normalMinutes, 11)
            XCTAssertEqual(session.queue, study.queue)
            XCTAssertEqual(session.answers.map(\.choice), ["原始答案"])
            XCTAssertEqual(session.memory.status(word.id, direction: .englishToChinese, at: now).due, due)
            try session.answer(word.id, for: current)
            XCTAssertEqual(session.feedback?.evidence?.eligible, false)
            XCTAssertEqual(session.memory.status(word.id, direction: .englishToChinese, at: now).delayedSuccesses, 1)
            try session.open(word)
            XCTAssertEqual(session.recent, [word])
        }
    }

    func testOpenChoiceForecastPreservesReviewGapAcrossLookupDeletionAndRestore() throws {
        let word = words[0]
        let start = Calendar.current.startOfDay(for: Date()).addingTimeInterval(43200)
        let exam = StudyExam(id: UUID(), name: "小考", deadline: start.addingTimeInterval(21), timeZoneID: "UTC",
                             items: [.init(term: word.word, wordID: word.id)])
        let cases: [(TimeInterval, ReviewGap, Int)] = [
            (1, .revealed, 0), (-30, .tooSoon, 0), (-900, .short, 0), (-87000, .days(1), 1)
        ]
        for (offset, gap, expected) in cases {
            var now = start.addingTimeInterval(-90000)
            let source = store("source-\(offset)")
            let study = try StudySession(catalog: .preview, url: source.open().file.fileURL, now: { now })
            try study.add([word])
            try study.record(.exposed([words[1].id, words[2].id, words[4].id], now))
            study.memory.practice(words[1].id, at: now)
            try study.prepareNext()
            try study.present(word)
            let card = try XCTUnwrap(study.presentation)
            try study.reveal(true, for: card.id)
            try study.rate(true, for: card.id)
            now = start
            if offset < 0 { try study.open(word, at: start.addingTimeInterval(offset)) }
            try study.prepareNext()
            try study.present(word)
            let choice = try XCTUnwrap(study.presentation)
            XCTAssertEqual(choice.exercise.direction, .chineseToEnglish)
            now.addTimeInterval(1)
            if offset > 0 { try study.open(word) }
            func checkForecast(_ session: StudySession) throws {
                let scenarios = try ExamForecast(session: session, exam: exam).simulate()
                XCTAssertEqual(scenarios.map(\.progress.chinese.checked), [expected, expected, expected], "\(gap)")
                XCTAssertEqual(exam.progress(memory: session.memory, at: now).chinese.checked, 0)
                XCTAssertTrue(session.answers.isEmpty)
            }
            try checkForecast(study)
            let cleared = try study.clearingLookupHistory()
            let target = store("target-\(offset)")
            try target.install(target.prepare(StudyBackup(data: source.export())), replacing: nil)
            let restored = try StudySession(catalog: .preview, url: target.open().file.fileURL, now: { now })
            for session in [cleared, restored] {
                XCTAssertEqual(session.presentation?.reviewGap, gap)
                try checkForecast(session)
                try session.answer(word.id, for: choice.id)
                XCTAssertEqual(session.feedback?.evidence?.reviewGap, gap)
                XCTAssertEqual(exam.progress(memory: session.memory, at: now).chinese.checked, expected)
            }
        }
    }

    func testFailedLookupDeletionRollsBackBothTablesAndKeepsLiveSession() throws {
        let source = store("device")
        let study = try source.open()
        try study.open(words[0])
        try study.open(words[0])
        let before = try source.export()
        try study.file.withDatabase { db in
            try check(sqlite3_exec(db, """
                CREATE TRIGGER refuse BEFORE DELETE ON repeat_exposure BEGIN SELECT RAISE(ABORT, 'stop'); END;
                """, nil, nil, nil), expected: SQLITE_OK, database: db)
        }
        XCTAssertThrowsError(try study.clearingLookupHistory())
        XCTAssertEqual(try source.export(), before)
        XCTAssertEqual(study.recent, [words[0]])
        try study.add(words)
    }

    func testOpenWALRoundTripPreservesLookupsExamsAndOriginalAnswerAfterCatalogUpdate() throws {
        let source = store("source")
        let session = try source.open()
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(session.file.fileURL.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(sqlite3_exec(handle, "PRAGMA journal_mode=WAL; BEGIN; SELECT * FROM events", nil, nil, nil), SQLITE_OK)
        let date = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down))
        let exam = StudyExam(id: UUID(), name: "期中考", deadline: date.addingTimeInterval(86400), timeZoneID: "Asia/Taipei",
                             items: [ExamItem(term: words[0].word, wordID: words[0].id), ExamItem(term: "缺詞", wordID: nil)])
        try session.saveExam(exam)
        try session.setDailyMinutes(11)
        try session.add([words[0], words[1], try XCTUnwrap(words.last)])
        try session.record(.exposed([words[4].id], date))
        try session.prepareNext()
        try session.present(XCTUnwrap(session.current))
        let card = try XCTUnwrap(session.presentation)
        try session.reveal(true, for: card.id)
        try session.rate(false, for: card.id)
        try session.present(XCTUnwrap(session.current))
        let question = try XCTUnwrap(session.presentation)
        // Withdrawing an enrolled word without a correction is rejected, so use a distractor outside the plan.
        let wrong = try XCTUnwrap(question.exercise.options.first { !session.enrolled.contains($0.id) })
        try session.answer(wrong.id, for: question.id)
        let lookup = try XCTUnwrap(words.last)
        try session.open(lookup, at: date)
        try session.open(lookup, at: date.addingTimeInterval(25))

        let backup = try StudyBackup(data: source.export())
        let revised = source.catalog.words.map {
            StudyWord(id: $0.id, word: $0.word, aliases: [], partOfSpeech: $0.partOfSpeech,
                      meaning: "新版釋義", example: "", translation: "")
        }
        let target = store("target", catalog: Catalog(words: revised, version: "next"))
        let restored = try target.prepare(backup)
        try target.install(restored, replacing: nil)
        let reopened = try target.open()
        XCTAssertEqual(reopened.enrolled, session.enrolled)
        XCTAssertEqual(reopened.exams, [exam])
        XCTAssertEqual(reopened.normalMinutes, 11)
        XCTAssertEqual(reopened.todayCompleted, 1)
        XCTAssertEqual(reopened.queue.map(\.id), session.queue.map(\.id))
        XCTAssertEqual(reopened.feedback?.option, wrong)
        XCTAssertEqual(reopened.presentation?.exercise, question.exercise)
        XCTAssertEqual(reopened.presentation?.version, question.version)
        XCTAssertEqual(reopened.presentation?.snapshot, question.snapshot)
        XCTAssertEqual(reopened.recent.map(\.id), [lookup.id])
        let status = reopened.memory.status(lookup.id, direction: .englishToChinese, at: date)
        XCTAssertEqual(status.lastExposure, date.addingTimeInterval(25))
        let review = reopened.memory.status(question.exercise.entry.id, direction: question.exercise.direction, at: date)
        XCTAssertEqual(review.lastReview, session.feedback?.date)
        XCTAssertNotNil(review.due)
        XCTAssertEqual(try StudyBackup(data: target.export()).events, backup.events)
        try restored.next(question.id)
        XCTAssertNil(try target.open().presentation)

        // A removed distractor retires the open feedback, but keeps the submitted answer.
        let withdrawn = Catalog(words: revised.filter { $0.id != wrong.id }, version: "withdrawn")
        let retired = try store("withdrawn", catalog: withdrawn).prepare(backup)
        XCTAssertNil(retired.presentation)
        XCTAssertEqual(retired.todayCompleted, 2)
        XCTAssertEqual(retired.answers.map(\.option), [wrong])
        XCTAssertEqual(retired.answers.map(\.exercise), [question.exercise])
    }

    func testRestoreVersionOneBackupAndReexportInCurrentFormat() throws {
        // Exported by f644eee after adding demo-02.
        let legacy = try XCTUnwrap(Data(base64Encoded:
            "TGV4dmFuZSBCYWNrdXAKAUJglj95x2pM3D/c1HrDS3TH2LCKrAqVByylFwMrT+8feyJjYXRhbG9nVmVyc2lvbiI6ImRlbW8t" +
            "MyIsImV2ZW50cyI6WyJleUpoWkdSbFpDSTZleUowWVhKblpYUWlPamd5TENKMWJtUnZZV0pzWlNJNmRISjFaU3dpWHpBaU9s" +
            "c2laR1Z0Ynkwd01pSmRMQ0prWVhraU9qZ3hPVE14Tmpnd01IMTkiXSwiZXhwb3N1cmVzIjpbXSwidW5hdmFpbGFibGVBdEV4cG9ydCI6W119"))
        let target = store("legacy")
        try target.install(target.prepare(StudyBackup(data: legacy)), replacing: nil)
        XCTAssertEqual(try target.open().enrolled, ["demo-02"])
        XCTAssertEqual(try target.export()[StudyBackup.signature.count], 4)
    }

    func testInvalidFilesAndUnreplayableEventsLeaveInstallationUntouched() throws {
        let target = store("active")
        let active = try target.open()
        try active.add([words[0]])
        let original = try target.export()
        let source = store("other")
        try source.open().add([words[1]])
        let valid = try source.export()
        XCTAssertEqual(valid[StudyBackup.signature.count], 4)
        func reject(_ data: Data, _ reason: BackupFailure) throws {
            XCTAssertThrowsError(try target.prepare(StudyBackup(data: data))) {
                XCTAssertEqual($0 as? BackupFailure, reason)
            }
            XCTAssertEqual(try target.export(), original)
            XCTAssertEqual(try target.open().enrolled, [words[0].id])
        }
        try reject(Data(contentsOf: active.file.fileURL), .wrongFormat)
        try reject(valid.dropLast(), .damaged)
        var future = valid
        future[StudyBackup.signature.count] = StudyBackup.version + 1
        try reject(future, .newer)
        var obsolete = valid
        obsolete[StudyBackup.signature.count] = 0
        try reject(obsolete, .incompatible)
        var backup = try StudyBackup(data: valid)
        backup.events.append(Data(#"{"unknown":{}}"#.utf8))
        try reject(backup.encoded(), .replay)
        backup.events = [try JSONEncoder().encode(StudyEvent.budget(minutes: Int.max))]
        try reject(backup.encoded(), .replay)
        backup.events = [try JSONEncoder().encode(StudyEvent.advanced(UUID(), Date()))]
        try reject(backup.encoded(), .replay)
        backup.events = [try JSONEncoder().encode(StudyEvent.added(["unmapped"]))]
        try reject(backup.encoded(), .incompatible)
        let restored = try target.prepare(StudyBackup(data: valid))
        try target.install(restored, replacing: active)
        XCTAssertThrowsError(try active.add([words[2]]))
        XCTAssertEqual(try target.open().enrolled, [words[1].id])
    }

    func testRestoreOverUnreadableLegacyDatabaseAndEraseRemoveSidecarsButKeepContent() throws {
        let target = store("device")
        try FileManager.default.createDirectory(at: target.folder, withIntermediateDirectories: true)
        let content = target.folder.appending(path: "catalog")
        try Data("offline".utf8).write(to: content)
        let legacy = target.folder.appending(path: "practice.sqlite")
        try Data("damaged".utf8).write(to: legacy)
        XCTAssertThrowsError(try target.open())
        let source = store("other")
        let old = try source.open()
        try old.open(words[0])
        try old.open(words[0])
        try old.add(words)
        try old.setDailyMinutes(9)
        let replacement = try target.prepare(StudyBackup(data: source.export()))
        try target.install(replacement, replacing: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        let restored = try target.open()
        XCTAssertEqual(restored.recent, [words[0]])
        XCTAssertEqual(restored.normalMinutes, 9)
        let sidecars = ["-wal", "-shm", "-journal"].map { URL(filePath: restored.file.fileURL.path + $0) }
        for url in sidecars { try Data("private".utf8).write(to: url) }
        try target.install(target.prepare(nil), replacing: restored)
        for url in sidecars { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
        let blank = try target.open()
        XCTAssertTrue(blank.enrolled.isEmpty)
        XCTAssertTrue(blank.recent.isEmpty)
        XCTAssertNil(blank.memory.status(words[0].id, direction: .englishToChinese, at: Date()).lastExposure)
        XCTAssertEqual(blank.normalMinutes, 15)
        XCTAssertTrue(try StudyBackup(data: target.export()).events.isEmpty)
        XCTAssertEqual(try Data(contentsOf: content), Data("offline".utf8))
    }
}
