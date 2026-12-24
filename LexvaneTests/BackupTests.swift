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

    private func legacyExamHistory(_ source: StudyStore, deleting: Bool) throws -> (StudyBackup, StudyExam) {
        let date = Date.now
        let items = words.map { ExamItem(term: $0.word, wordID: $0.id) }
        let exam = StudyExam(id: UUID(), name: "Updated exam", deadline: date.addingTimeInterval(86_400),
                             timeZoneID: "Asia/Taipei", items: items)
        let edited = StudyExam(id: exam.id, name: "Intermediate exam", deadline: exam.deadline,
                               timeZoneID: exam.timeZoneID, items: Array(items.dropLast()))
        let intermediate: StudyEvent = deleting ? .removeExam(exam.id) : .exam(edited)
        let events: [StudyEvent] = [
            .edition(try StudyEdition(source.catalog, build: "prior"), date), .exam(exam), intermediate, .exam(exam)
        ]
        return (try writeLegacyHistory(events, in: source, leadingSpaceAt: 2), exam)
    }

    private func writeLegacyHistory(_ events: [StudyEvent], in source: StudyStore,
                                    leadingSpaceAt index: Int? = nil) throws -> StudyBackup {
        let encoder = JSONEncoder()
        var backup = StudyBackup(catalogVersion: source.catalog.version)
        backup.senses = nil
        backup.events = try events.map { try encoder.encode($0) }
        if let index { backup.events[index].insert(0x20, at: 0) }
        try FileManager.default.createDirectory(at: source.folder, withIntermediateDirectories: true)
        let file = StudySession.database(at: source.folder.appending(path: "practice.sqlite"))
        try file.withDatabase { db in
            for (event, data) in zip(events, backup.events) {
                try StudySession.insert(event, original: data, into: db)
            }
        }
        return backup
    }

    func testLegacyExamEditWithLeadingSpaceIsTheNextRevisionBase() throws {
        let source = store("exam-edit")
        let (_, exam) = try legacyExamHistory(source, deleting: false)
        _ = try source.open(history: .recent)
        XCTAssertEqual(try source.open().exams, [exam])
        let rewritten = try StudyBackup(data: source.export())
        XCTAssertTrue(try rewritten.events.contains {
            if case .examRevision = try JSONDecoder().decode(StudyEvent.self, from: $0) { return true }
            return false
        })
    }

    func testLegacyExamDeletionWithLeadingSpaceClearsTheRevisionBase() throws {
        let source = store("exam-delete")
        let (_, exam) = try legacyExamHistory(source, deleting: true)
        _ = try source.open(history: .recent)
        XCTAssertEqual(try source.open().exams, [exam])
    }

    func testRestoredLegacyExamRecreationReplaysAfterInstall() throws {
        let (backup, exam) = try legacyExamHistory(store("exam-source"), deleting: true)
        let destination = store("exam-restore")
        let current = try destination.open()
        let prepared = try destination.prepare(backup)
        try destination.install(prepared, replacing: current)
        XCTAssertEqual(try destination.open().exams, [exam])
    }

    func testHistoryRewriteThatLosesTheReservedDrawKeepsTheOriginalHistory() throws {
        let source = store("lost-draw")
        let date = Date.now
        let day = DailyPlan(calendar: .current).savedDay(containing: date)
        let word = words[0]
        let card = Exercise(entry: word, mode: .card, direction: .englishToChinese, options: [])
        let first = Presentation(id: UUID(), exercise: card, version: source.catalog.version,
                                 date: date, delaySeconds: 0, nextPresentationID: UUID(), day: day)
        // No new reservation in the last prompt: the first prompt still owns it.
        let last = Presentation(id: UUID(), exercise: card, version: source.catalog.version,
                                date: date, delaySeconds: 0, day: day)
        let backup = try writeLegacyHistory([
            .edition(try StudyEdition(source.catalog, build: "prior"), date),
            .added([word.id], day: day, target: 2, batch: .dictionary(day.start)),
            .planned(day: day, order: [word.id, word.id], target: 2),
            .shown(first), .revealed(first.id, Reveal(date: date, manual: true)),
            .rated(first.id, familiar: true, gap: nil, date, day: day), .shown(last)
        ], in: source)

        let opened = try source.open(history: .recent)
        XCTAssertEqual(opened.presentation?.id, last.id)
        XCTAssertEqual(try StudyBackup(data: source.export()).events, backup.events)

        let destination = store("lost-draw-restore")
        try destination.open().setDailyMinutes(25)
        let original = try destination.export()
        XCTAssertThrowsError(try destination.prepare(backup)) { error in
            XCTAssertEqual(error as? BackupFailure, .replay)
        }
        XCTAssertEqual(try destination.export(), original)
        XCTAssertEqual(try destination.open().dailyMinutes, 25)
    }

    func testLegacyHistoryKeepsAnAttemptThatCannotRoundTripThroughPacking() throws {
        let options = words + (0..<9).map { help("legacy-option-\($0)", "n.") }
        let catalog = Catalog(words: options, version: "legacy-options")
        let source = store("odd-day", catalog: catalog)
        let session = try source.open()
        let date = Date.now
        let day = DailyPlan(calendar: .current).savedDay(containing: date)
        let oddDay = StudyDay(start: day.start, offset: 86401)
        let entry = words[0]
        let exercise = Exercise(entry: entry, mode: .card, direction: .englishToChinese, options: [])
        let choice = Exercise(entry: entry, mode: .choice, direction: .englishToChinese, options: options)
        let recentChoice = Exercise(entry: entry, mode: .choice, direction: .englishToChinese, options: Array(words.prefix(4)))
        func card(_ saved: StudyDay, _ time: Date) -> [StudyEvent] {
            let p = Presentation(id: UUID(), exercise: exercise, version: source.catalog.version,
                                 date: time, delaySeconds: 0, day: saved)
            return [.shown(p), .revealed(p.id, Reveal(date: time, manual: true)),
                    .rated(p.id, familiar: true, gap: nil, time, day: saved)]
        }
        func answer(_ exercise: Exercise) -> [StudyEvent] {
            let p = Presentation(id: UUID(), exercise: exercise, version: source.catalog.version,
                                 date: date, delaySeconds: 0, day: day)
            let evidence = ReviewEvidence(version: 2, day: day, presentedAt: date, scopeCount: options.count,
                                          eligible: true, reviewGap: nil, daysLeft: nil, budget: 600)
            return [.shown(p), .recognized(p.id, optionID: entry.id, choice: entry.meaning, date, evidence: evidence),
                    .advanced(p.id, date, day: day)]
        }
        let events: [StudyEvent] = [
            .edition(try StudyEdition(source.catalog, build: StudyEdition.currentBuild), date),
            .added([entry.id], day: day, target: 6, batch: .dictionary(day.start)),
            .planned(day: day, order: Array(repeating: entry.id, count: 6), target: 6)
        ] + card(oddDay, date) + card(day, .distantFuture.addingTimeInterval(1)) + answer(choice)
            + card(day, date) + answer(recentChoice) + answer(recentChoice)
        var legacy = StudyBackup(catalogVersion: source.catalog.version)
        legacy.senses = nil
        legacy.events = try events.map { try JSONEncoder().encode($0) }
        try session.file.withDatabase { db in
            try check(sqlite3_exec(db, """
                DELETE FROM events; DROP TABLE study_senses;
                """, nil, nil, nil), expected: SQLITE_OK, database: db)
            for (event, data) in zip(events, legacy.events) { try StudySession.insert(event, original: data, into: db) }
        }
        _ = try source.open(history: .recent)
        let reopened = try source.open()
        XCTAssertEqual(reopened.step, 6)
        XCTAssertEqual(reopened.answers.first?.exercise, choice)
        let exported = try StudyBackup(data: source.export())
        for index in [3, 6, 9] { XCTAssertTrue(exported.events.contains(legacy.events[index])) }
        XCTAssertFalse(exported.events.contains(legacy.events[12]))
        for (index, backup) in [legacy, exported].enumerated() {
            let destination = store("restore-odd-day-\(index)", catalog: catalog)
            let current = try destination.open()
            let prepared = try destination.prepare(backup)
            try destination.install(prepared, replacing: current)
            XCTAssertEqual(try destination.open().step, 6)
            XCTAssertEqual(try destination.open().answers.first?.exercise, choice)
        }
    }

    func testHistoryConversionRollsBackAndRetriesWithTheOriginalQuestionAndPlan() throws {
        let source = store("conversion")
        try FileManager.default.createDirectory(at: source.folder, withIntermediateDirectories: true)
        let file = SQLiteFile(fileURL: source.folder.appending(path: "practice.sqlite"),
                              schema: "CREATE TABLE events(id INTEGER PRIMARY KEY, data BLOB NOT NULL, expires REAL, boundary INTEGER)")
        let date = Date.now
        let day = DailyPlan(calendar: .current).savedDay(containing: date)
        let ids = words.map(\.id)
        let options = Array(words.prefix(4))
        let exercise = Exercise(entry: words[0], mode: .choice, direction: .englishToChinese, options: options)
        let questions = (0..<70).map { index in
            Presentation(id: UUID(), exercise: exercise, version: source.catalog.version,
                         date: date.addingTimeInterval(Double(index - 69) * 10), delaySeconds: 0, day: day)
        }
        let card = Presentation(id: UUID(), exercise: Exercise(entry: words[4], mode: .card, direction: .englishToChinese, options: []),
                                version: source.catalog.version, date: date.addingTimeInterval(-700), delaySeconds: 0, day: day)
        var events: [StudyEvent] = [
            .edition(try StudyEdition(source.catalog, build: "prior"), date),
            .added(ids, day: day, target: 120, batch: .dictionary(day.start)),
            .planned(day: day, order: [words[4].id] + Array(repeating: ids[0], count: questions.count) + Array(ids.dropFirst()), target: 120),
            .shown(card), .revealed(card.id, Reveal(date: card.date, manual: true)),
            .rated(card.id, familiar: false, gap: 3, card.date, day: day)
        ]
        for q in questions {
            events.append(.shown(q))
            if q.id == questions.last?.id { break }
            let evidence = ReviewEvidence(version: 2, day: day, presentedAt: q.date, scopeCount: ids.count,
                                          eligible: true, reviewGap: nil, daysLeft: nil, budget: 900)
            events.append(.recognized(q.id, optionID: words[1].id, choice: words[1].meaning, q.date, evidence: evidence))
            events.append(.advanced(q.id, q.date, day: day))
        }
        try file.withDatabase { db in
            for event in events { try StudySession.insert(event, into: db) }
            try check(sqlite3_exec(db, """
                CREATE TRIGGER interrupt BEFORE DELETE ON events BEGIN SELECT RAISE(ABORT, 'disk full'); END
                """, nil, nil, nil), expected: SQLITE_OK, database: db)
        }
        XCTAssertThrowsError(try source.open(history: .recent))
        try file.withDatabase { db in
            try withStatement(db, sql: "SELECT count(*) FROM events") { row in
                try check(sqlite3_step(row), expected: SQLITE_ROW, database: db)
                XCTAssertEqual(Int(sqlite3_column_int(row, 0)), events.count)
            }
            try check(sqlite3_exec(db, "DROP TRIGGER interrupt", nil, nil, nil), expected: SQLITE_OK, database: db)
        }
        let converted = try source.open(history: .recent)
        let backup = try StudyBackup(data: source.export())
        for session in [converted, try source.open(), try source.open(history: .recent), try store("copy").prepare(backup)] {
            XCTAssertEqual(session.answerCount, 69)
            XCTAssertEqual(session.presentation?.id, questions.last?.id)
            XCTAssertEqual(session.presentation?.exercise, exercise)
            XCTAssertEqual(session.answers.last?.option, words[1])
            XCTAssertEqual(session.todayTarget, 120)
            XCTAssertEqual(session.index, 70)
            XCTAssertEqual(session.queue.filter { $0.id == words[4].id }, [words[4], words[4], words[4]])
            XCTAssertEqual(session.memory.practiceCounts[words[1].id], 69)
        }
        let correction = CatalogCorrection(fromVersion: source.catalog.version, withdrawnQuestions: [exercise.questionID],
                                           affectedSenseIDs: [], explanation: "題目已撤回")
        let revised = Catalog(words: Array(words.dropFirst(2)), version: "new", corrections: [correction])
        let updated = try store("conversion", catalog: revised).open()
        XCTAssertEqual(updated.excludedAnswers, Set(questions.dropLast().map(\.id)))
        XCTAssertEqual(updated.answers.last?.exercise, exercise)
    }

    // Plans may be retired at an edition boundary.
    private func records(_ backup: StudyBackup) throws -> [Data] {
        try backup.events.filter {
            if case .planned = try JSONDecoder().decode(StudyEvent.self, from: $0) { return false }
            return true
        }
    }

    func testVocabularyUpdateConnectsOnlyUnlistedTermsInActiveExamScope() throws {
        let known = StudyWord(id: "know", word: "know", aliases: [], partOfSpeech: "v.",
                              meaning: "知道", example: "", translation: "")
        let preferred = StudyWord(id: "see", word: "see", aliases: ["saw", "seen"], partOfSpeech: "v.",
                                  meaning: "看見", example: "", translation: "")
        let competing = StudyWord(id: "saw", word: "saw", aliases: [], partOfSpeech: "n.",
                                  meaning: "鋸子", example: "", translation: "")
        let revisedKnown = StudyWord(id: known.id, word: known.word, aliases: ["knew"], partOfSpeech: known.partOfSpeech,
                                     meaning: known.meaning, example: "", translation: "")
        let old = Catalog(words: [known, competing], version: "before")
        let new = Catalog(senses: [.init(competing), .init(preferred), .init(revisedKnown)], version: "after",
                          preferredSenses: ["saw": preferred.id])
        let source = store("exam-scope", catalog: old)
        let session = try source.open()
        let chosen = ExamItem(term: competing.word, wordID: competing.id)
        let previouslyKnown = ExamItem(term: known.word, wordID: known.id)
        let stillMissing = ExamItem(term: "unlisted", wordID: nil)
        let withdrawn = ExamItem(term: "see", wordID: "withdrawn")
        let missing = [ExamItem(term: "saw", wordID: nil), .init(term: "seen", wordID: nil), .init(term: "knew", wordID: nil)]
        let active = StudyExam(id: UUID(), name: "Active", deadline: .distantFuture, timeZoneID: "UTC",
                               items: [chosen, previouslyKnown, stillMissing, withdrawn] + missing)
        let ended = StudyExam(id: UUID(), name: "Ended", deadline: .distantPast, timeZoneID: "UTC", items: missing)
        try session.saveExam(active)
        try session.saveExam(ended)

        let sameVocabulary = try StudySession(catalog: old, url: session.file.fileURL, build: "app-update")
        XCTAssertEqual(sameVocabulary.exams, [ended, active])
        let oldBackup = try StudyBackup(data: source.export())
        let updated = store("exam-scope", catalog: new)
        let upgraded = try updated.open(history: .recent)
        try upgraded.prepareToday()
        XCTAssertEqual(upgraded.exams.first, ended)
        let connected = try XCTUnwrap(upgraded.exams.first { $0.id == active.id })
        XCTAssertEqual(connected.items.compactMap(\.wordID), [competing.id, known.id, "withdrawn", preferred.id])
        XCTAssertEqual(connected.items.filter { $0.wordID == nil }, [stillMissing])
        XCTAssertEqual(Set(upgraded.queue.map(\.id)), [competing.id, known.id, preferred.id])
        XCTAssertEqual(try updated.open(history: .recent).exams, upgraded.exams)
        XCTAssertEqual(try store("restore-old-exam", catalog: new).prepare(oldBackup).exams, upgraded.exams)
        let newBackup = try StudyBackup(data: updated.export())
        XCTAssertEqual(try store("restore-updated-exam", catalog: new).prepare(newBackup).exams, upgraded.exams)

        var edited = connected
        edited.items.removeAll { $0.wordID == preferred.id }
        try upgraded.saveExam(edited)
        let latest = store("exam-scope", catalog: Catalog(senses: [.init(competing), .init(preferred), .init(revisedKnown)],
                                                         version: "next", preferredSenses: ["saw": preferred.id]))
        XCTAssertEqual(try updated.open(history: .recent).exams, [ended, edited])
        XCTAssertEqual(try latest.open(history: .recent).exams, [ended, edited])
        XCTAssertEqual(try store("restore-edited-exam", catalog: new)
            .prepare(StudyBackup(data: latest.export())).exams, [ended, edited])
    }

    func testUpdatesAtRandomPracticeBoundariesKeepLearningAndReplan() throws {
        enum Fact {
            case exposure(String, Date)
            case answer(PracticeAnswer)
        }
        var seed: UInt64 = 0x5122_DAEC
        func draw(_ limit: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 32) % limit
        }
        let original = Catalog(words: words, version: "before")
        let retained = words.dropFirst(3).map { DictionarySense($0) }
        let merged = Catalog(senses: [DictionarySense(help("both", "動詞・名詞"), replaces: [words[0].id, words[1].id])]
                             + retained, version: "after")
        let split = Catalog(senses: [DictionarySense(help("verb", "動詞"), replaces: [words[0].id, "both"]),
                                     DictionarySense(help("noun", "名詞"), replaces: [words[1].id])]
                            + retained, version: "after") // Same version label, different content.
        var covered = Set<String>()
        for trial in 0..<36 {
            let source = store("trial\(trial)", catalog: original)
            var clock = DailyPlan(calendar: .current).day(containing: Date()).addingTimeInterval(3600)
            let url = try source.open().file.fileURL
            if trial == 0 { clock.addTimeInterval(-14 * 86400) }
            var s = try StudySession(catalog: original, url: url, policy: source.policy, now: { clock })
            var facts: [Fact] = []
            try s.setDailyMinutes(12 + draw(10))
            try s.add(words)
            if trial == 0 {
                for _ in 0..<14 {
                    try s.startActivity()
                    clock.addTimeInterval(60)
                    try s.stopActivity()
                    clock.addTimeInterval(86400 - 60)
                }
                try s.prepareToday()
                XCTAssertEqual(s.recentUsage.seconds, 60)
                XCTAssertTrue(s.recentUsage.remind)
                let updated = try StudySession(catalog: original, url: url, policy: source.policy,
                                               build: "after-usage", now: { clock })
                try updated.prepareToday()
                XCTAssertEqual(updated.recentUsage.seconds, s.recentUsage.seconds)
                XCTAssertEqual(updated.recentUsage.remind, s.recentUsage.remind)
                s = updated
            }
            let exam = StudyExam(id: UUID(), name: "複習", deadline: clock.addingTimeInterval(7 * 86400),
                                 timeZoneID: "Asia/Taipei", items: [words[1], words[2], words[4]].map { .init(term: $0.word, wordID: $0.id) })
            try s.saveExam(exam)
            try s.removeAdditions([words[4].id, words[5 + draw(5)].id])
            if draw(2) == 0 { try s.removeExam(exam.id) }
            try s.startActivity()
            let end = draw(15)
            let cut = draw(5)
            var extra = false
            for turn in 0...end {
                if turn == 5 {
                    if trial.isMultiple(of: 3) {
                        clock.addTimeInterval(60)
                        try s.stopActivity()
                        try s.setTodayMinutes(1)
                        extra = try s.startExtraPractice()
                    } else {
                        try s.stopActivity()
                        clock.addTimeInterval(2 * 86400)
                    }
                    try s.startActivity()
                }
                try s.prepareNext(extraPractice: extra)
                guard let word = s.current else { break }
                if turn == end && cut == 0 { break }
                try s.present(word)
                let shown = try XCTUnwrap(s.presentation)
                if s.isRetry { covered.insert("retry") }
                if shown.extra == true { covered.insert("extra") }
                clock.addTimeInterval(3)
                if turn == end && cut == 1 { break }
                try s.reveal(true, for: shown.id)
                if shown.exercise.mode == .card { facts.append(.exposure(word.id, clock)) }
                clock.addTimeInterval(Double(1 + draw(3)))
                if turn == end && cut == 2 { break }
                if shown.exercise.mode == .card {
                    try s.rate(turn != 0 && draw(2) == 0, for: shown.id)
                } else {
                    let options = shown.exercise.options
                    try s.answer(draw(2) == 0 ? word.id : options[draw(options.count)].id, for: shown.id)
                    let answer = try XCTUnwrap(s.feedback)
                    facts.append(.answer(answer))
                    if !answer.correct { facts.append(.exposure(answer.option.id, clock)) }
                    if draw(8) == 0 { try s.pause(shown.id) }
                    if turn == end && cut == 3 { break }
                    clock.addTimeInterval(1)
                    try s.next(shown.id)
                }
            }
            try s.stopActivity()
            if trial.isMultiple(of: 2) { try s.removeAdditions([words[0].id]) }
            if s.feedback != nil { covered.insert("submitted") }
            else if s.presentation != nil { covered.insert("open") }
            let count = s.todayCompleted + (s.feedback == nil ? 0 : 1)
            let editions = trial.isMultiple(of: 2) ? [original, merged, split] : [merged, split]
            var expectedAdditions = s.additionIDs
            var expectedExams = s.exams
            for catalog in editions {
                let build = trial.isMultiple(of: 2) ? "next" : source.build
                let updated = try StudySession(catalog: catalog, url: url, policy: source.policy, build: build, now: { clock })
                try updated.prepareNext()
                let label = "trial \(trial) \(catalog.words.first!.id)"
                let available = Set(catalog.words.map(\.id))
                let examIDs = expectedExams.flatMap(\.items).compactMap(\.wordID)
                let members = Set((Array(expectedAdditions) + examIDs).map(catalog.currentID)).intersection(available)
                XCTAssertEqual(updated.additionIDs, Set(expectedAdditions.map(catalog.currentID)), label)
                XCTAssertEqual(updated.exams.map(\.id), expectedExams.map(\.id), label)
                XCTAssertEqual(updated.exams.flatMap(\.items).compactMap(\.wordID),
                               examIDs.map(catalog.currentID), label)
                XCTAssertEqual(updated.normalMinutes, s.normalMinutes)
                XCTAssertEqual(updated.todayMinutes, s.todayMinutes)
                XCTAssertEqual(updated.todayCompleted, count, label)
                XCTAssertEqual(updated.spentSeconds, s.spentSeconds)
                XCTAssertNil(updated.presentation, label)
                XCTAssertNil(updated.feedback, label)
                XCTAssertEqual(updated.index, 0, label)
                XCTAssertEqual(updated.queue.count, members.count, label)
                XCTAssertEqual(Set(updated.queue.map(\.id)), members, label)
                XCTAssertEqual(updated.answers.map(\.presentationID), s.answers.map(\.presentationID), label)
                XCTAssertEqual(updated.answers.map(\.correct), s.answers.map(\.correct), label)
                XCTAssertEqual(updated.excludedAnswers, s.excludedAnswers, label)

                // No lookups expire in these sessions: the model can infer gaps directly
                // from the actual views and taps, independently of the storage reader.
                var expected = MemoryModel()
                for fact in facts {
                    switch fact {
                    case .exposure(let id, let at): expected.practice(catalog.currentID(id), at: at)
                    case .answer(let a):
                        let e = a.evidence
                        expected.review(catalog.currentID(a.exercise.entry.id), direction: a.exercise.direction,
                                        correct: a.correct, at: a.date, day: e.day.start,
                                        eligible: e.eligible && !s.excludedAnswers.contains(a.presentationID),
                                        daysLeft: e.daysLeft, budget: e.budget, presentedAt: e.presentedAt,
                                        scopeCount: e.scopeCount, load: e.load, choices: a.exercise.options.count)
                    }
                }
                if catalog.version == original.version { expected = s.memory }
                for id in available {
                    for direction in [Exercise.Direction.englishToChinese, .chineseToEnglish] {
                        let want = expected.status(id, direction: direction, at: clock)
                        let got = updated.memory.status(id, direction: direction, at: clock)
                        XCTAssertEqual(got.due, want.due, "\(label) \(id)")
                        XCTAssertEqual(got.probability, want.probability, "\(label) \(id)")
                        XCTAssertEqual(got.lastExposure, want.lastExposure, "\(label) \(id)")
                        XCTAssertEqual(got.lastReview, want.lastReview, "\(label) \(id)")
                        XCTAssertEqual(got.delayedSuccesses, want.delayedSuccesses, "\(label) \(id)")
                    }
                }
                if catalog.words.first?.id == "both" {
                    let combined = try XCTUnwrap(catalog.words.first)
                    let renamed = StudyExam(id: exam.id, name: "合義後複習", deadline: exam.deadline,
                                            timeZoneID: exam.timeZoneID, items: [.init(term: combined.word, wordID: combined.id)])
                    try updated.saveExam(renamed)
                    try updated.removeAdditions([combined.id])
                    try updated.addFromDictionary(combined)
                    expectedAdditions.subtract([words[0].id, words[1].id])
                    expectedAdditions.insert("verb")
                    expectedExams = [StudyExam(id: renamed.id, name: renamed.name, deadline: renamed.deadline,
                                               timeZoneID: renamed.timeZoneID, items: [.init(term: combined.word, wordID: "verb")])]
                } else if catalog.words.first?.id == "verb" {
                    let exam = try XCTUnwrap(updated.exams.first)
                    XCTAssertEqual(exam.name, "合義後複習", label)
                    XCTAssertEqual(updated.examEnrollmentIDs, ["verb"], label)
                    XCTAssertTrue(exam.progress(memory: updated.memory, at: clock, availableIDs: available).missing.isEmpty, label)
                }
            }
        }
        XCTAssertEqual(covered, ["retry", "extra", "submitted", "open"])
    }

    func testRemovingCompletedPredecessorsBeforeUpgradeKeepsOnlySurvivingMemberships() throws {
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
                XCTAssertNil(session.presentation)
                try session.prepareNext()
                XCTAssertEqual(session.index, 0)
                XCTAssertEqual(session.queue.count, 4)
                XCTAssertEqual(Set(session.queue), Set(new.words))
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
            let backup = try StudyBackup(data: source.export())
            let update = store(name, catalog: new)
            let replay = try update.open()
            XCTAssertEqual(replay.answers.map(\.correct), [false, true])
            XCTAssertEqual(replay.completed, study.completed)
            XCTAssertTrue(replay.enrolled.contains(merged.id))
            let restored = try store(name + "-copy", catalog: new).prepare(backup)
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
        let latest = Catalog(senses: [DictionarySense(final, replaces: [merged.id, verb.id, noun.id, third.id]),
                                      DictionarySense(restoredAdjective, replaces: [adjective.id, combined.id]),
                                      DictionarySense(restoredPerson, replaces: [person.id])], version: "latest")
        let source = store("source", catalog: old)
        let session = try source.open()
        try session.add([verb, noun, adjective, third])
        let now = Date()
        try session.saveExam(StudyExam(id: UUID(), name: "test", deadline: now.addingTimeInterval(86400), timeZoneID: "UTC",
                                       items: [ExamItem(term: person.word, wordID: person.id)]))
        try session.prepareToday()
        let card = Exercise(entry: person, mode: .card, direction: .englishToChinese, options: [])
        let past = now.addingTimeInterval(-2 * 86400)
        let shown = Presentation(id: UUID(), exercise: card, version: old.version, date: past, delaySeconds: 0)
        try session.record(.shown(shown))
        try session.record(.revealed(shown.id, Reveal(date: past, manual: true)))
        let before = try StudyBackup(data: source.export())
        let intermediate = store("source", catalog: middle)
        _ = try intermediate.open(history: .recent)
        let resumed = try intermediate.open(history: .recent)
        XCTAssertTrue(try records(StudyBackup(data: intermediate.export())).starts(with: records(before)))
        XCTAssertNil(resumed.presentation)
        try resumed.setDailyMinutes(12)
        let choice = Exercise(entry: combined, mode: .choice, direction: .englishToChinese,
                              options: [combined, merged, third])
        let prompt = Presentation(id: UUID(), exercise: choice, version: middle.version,
                                  date: now, delaySeconds: 0, day: resumed.plan.savedDay(containing: now))
        try resumed.record(.shown(prompt))
        try resumed.answer(combined.id, for: prompt.id)
        let reviewedAt = try XCTUnwrap(resumed.feedback?.date)
        XCTAssertEqual(resumed.memory.status(combined.id, direction: choice.direction, at: now).lastReview, reviewedAt)
        let backup = try StudyBackup(data: intermediate.export())
        XCTAssertTrue(try records(backup).starts(with: records(before)))
        let updated = store("source", catalog: latest)
        let target = store("copy", catalog: latest)
        for s in [try updated.open(history: .recent), try updated.open(), try target.prepare(backup)] {
            XCTAssertEqual(s.additionIDs, [final.id, restoredAdjective.id])
            XCTAssertEqual(s.examEnrollmentIDs, [restoredPerson.id])
            XCTAssertEqual(s.todayCompleted, 1)
            XCTAssertEqual(s.answers.map(\.presentationID), [prompt.id])
            XCTAssertNil(s.memory.status(restoredPerson.id, direction: choice.direction, at: now).lastReview)
            XCTAssertEqual(s.memory.status(restoredAdjective.id, direction: choice.direction, at: now).lastReview, reviewedAt)
            XCTAssertEqual(s.memory.lastExposure(restoredPerson.id), session.memory.lastExposure(person.id))
            XCTAssertEqual(s.memory.lastExposure(restoredAdjective.id), reviewedAt)
            XCTAssertEqual(Set(s.queue.map(\.id)), [final.id, restoredAdjective.id, restoredPerson.id])
        }
    }

    func testMergedSensesKeepBothHistoriesAndReplanOneItemAfterUpgradeAndRestore() throws {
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
        try study.removeAdditions([noun.id])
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
                                          reviewGap: nil, daysLeft: nil, budget: 600)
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
            XCTAssertNil(session.presentation)
            XCTAssertEqual(session.answers.last?.exercise.entry, verb)
            XCTAssertEqual(session.answers.last?.version, old.version)
            XCTAssertFalse(session.revealed)
            XCTAssertEqual(session.queue.dropFirst(session.index).filter { $0 == merged }.count, 1)
        }
        XCTAssertTrue(try records(StudyBackup(data: updated.export())).starts(with: records(snapshot)))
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
        let revised = Catalog(words: words.filter { $0 != removed }, version: "revised")
        let updated = store("source", catalog: revised)
        let target = store("target", catalog: revised)

        let imported = try target.prepare(StudyBackup(data: source.export()))
        XCTAssertEqual(imported.answers.map(\.presentationID), [choice.id])
        let reopened = try updated.open()
        let next = try XCTUnwrap(reopened.current)
        XCTAssertEqual(imported.current, next)
        XCTAssertEqual(reopened.answers.map(\.exercise), [choice.exercise])
        if !fromExam {
            // Put suspension and the new open question in a later SQLite replay batch.
            try reopened.file.withDatabase { db in
                for _ in 0..<1024 {
                    try StudySession.insert(.activity(day: StudyDay(start: .distantPast, offset: 0), seconds: 1), into: db)
                }
            }
            try reopened.present(next)
            try reopened.pause(choice.id)
        }
        let backup = try StudyBackup(data: updated.export())
        let restored = try target.prepare(backup)
        try target.install(restored, replacing: nil)
        let result = try target.open()
        XCTAssertEqual(try StudyBackup(data: target.export()).events, backup.events)
        XCTAssertEqual(result.answers.map(\.exercise), [choice.exercise])
        XCTAssertEqual(result.answers.map(\.version), [choice.version])
        XCTAssertEqual(result.answers.map(\.correct), [true])
        XCTAssertEqual(Set(result.queue), Set(old.queue).subtracting([removed]))
        XCTAssertEqual(result.queue, reopened.queue)
        XCTAssertEqual(result.index, 0)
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

    func testRemovalAcrossCatalogUpdatePreservesOrderAndDoesNotAuthorizeLaterPlans() throws {
        let old = try store("source").open()
        let removed = words[0]
        try old.add([removed])
        try old.prepareToday()
        try old.removeAdditions([removed.id])
        let revised = Catalog(words: Array(words.dropFirst()), version: "revised")
        let updated = store("source", catalog: revised)
        let reopened = try updated.open()
        XCTAssertTrue(reopened.enrolled.isEmpty)
        try reopened.add([words[2], words[1]])
        let backup = try StudyBackup(data: updated.export())
        let target = store("target", catalog: revised)
        try target.install(target.prepare(backup), replacing: nil)
        let result = try target.open()
        XCTAssertEqual(try StudyBackup(data: target.export()).events, backup.events)
        XCTAssertEqual(result.queue, [words[2], words[1]])
        try result.removeAdditions([words[2].id, words[1].id])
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
                                      scopeCount: 4, eligible: true, reviewGap: .days(1),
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
            XCTAssertEqual(session.feedback?.evidence.eligible, false)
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
                XCTAssertEqual(session.feedback?.evidence.reviewGap, gap)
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
        XCTAssertEqual(reopened.todayCompleted, 2)
        XCTAssertEqual(Set(reopened.queue.map(\.id)), session.enrolled)
        XCTAssertNil(reopened.feedback)
        XCTAssertNil(reopened.presentation)
        XCTAssertEqual(reopened.answers.last?.option, wrong)
        XCTAssertEqual(reopened.answers.last?.exercise, question.exercise)
        XCTAssertEqual(reopened.answers.last?.version, question.version)
        XCTAssertEqual(reopened.recent.map(\.id), [lookup.id])
        let status = reopened.memory.status(lookup.id, direction: .englishToChinese, at: date)
        XCTAssertEqual(status.lastExposure, date.addingTimeInterval(25))
        let review = reopened.memory.status(question.exercise.entry.id, direction: question.exercise.direction, at: date)
        XCTAssertEqual(review.lastReview, session.feedback?.date)
        XCTAssertNotNil(review.due)
        XCTAssertTrue(try records(StudyBackup(data: target.export())).starts(with: records(backup)))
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

    func testInvalidFilesAndUnreplayableEventsLeaveInstallationUntouched() throws {
        let target = store("active")
        let active = try target.open()
        try active.add([words[0]])
        let original = try target.export()
        let source = store("other")
        try source.open().add([words[1]])
        let valid = try source.export()
        XCTAssertEqual(valid[StudyBackup.signature.count], StudyBackup.version)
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
        let header = try XCTUnwrap(backup.events.first)
        backup.events = [header, try JSONEncoder().encode(StudyEvent.budget(minutes: Int.max))]
        try reject(backup.encoded(), .replay)
        backup.events = [header, try JSONEncoder().encode(StudyEvent.advanced(UUID(), Date(), day: active.plan.savedDay(containing: .now)))]
        try reject(backup.encoded(), .replay)
        backup.events = [header, try JSONEncoder().encode(StudyEvent.added(["unmapped"],
            day: active.plan.savedDay(containing: .now), target: nil, batch: .dictionary(.now)))]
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
        let records = try StudyBackup(data: target.export()).events
        XCTAssertEqual(records.count, 1)
        guard case .edition = try JSONDecoder().decode(StudyEvent.self, from: records[0]) else {
            return XCTFail("Erase left personal data in the log")
        }
        XCTAssertEqual(try Data(contentsOf: content), Data("offline".utf8))
    }
}
