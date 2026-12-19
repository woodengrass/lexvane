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
                    try StudySession.insert(.activity(day: .distantPast, seconds: 1), into: db)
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
        invalid.events.append(try JSONEncoder().encode(StudyEvent.planned(day: Date(), order: [removed.id])))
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
                                    delaySeconds: 0, day: study.plan.day(containing: date), spacedAtPresentation: true)
            try study.record(.shown(item))
            return item.id
        }
        let past = now.addingTimeInterval(-3 * 86400)
        try study.open(word, at: past.addingTimeInterval(-90000))
        let first = try show(at: past)
        let evidence = ReviewEvidence(version: 2, day: study.plan.day(containing: past), presentedAt: past,
                                      scopeCount: 4, eligible: true, lastExposure: past.addingTimeInterval(-90000),
                                      daysLeft: nil, budget: 660, spacedAtPresentation: true)
        try study.record(.recognized(first, optionID: word.id, choice: "原始答案", past, evidence: evidence))
        try study.next(first)
        let due = try XCTUnwrap(study.memory.status(word.id, direction: .englishToChinese, at: now).due)
        try study.open(other, at: past)
        try study.record(.insight(.dismissLookup(other.id, past)))
        try study.record(.planned(day: study.plan.day(containing: now), order: words.map(\.id),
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
        try session.add(words)
        try session.prepareNext()
        try session.present(XCTUnwrap(session.current))
        let card = try XCTUnwrap(session.presentation)
        try session.reveal(true, for: card.id)
        try session.rate(false, for: card.id)
        try session.present(XCTUnwrap(session.current))
        let question = try XCTUnwrap(session.presentation)
        let wrong = try XCTUnwrap(question.exercise.options.first { $0.id != question.exercise.entry.id })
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

    func testInvalidFilesAndUnreplayableEventsLeaveInstallationUntouched() throws {
        let target = store("active")
        let active = try target.open()
        try active.add([words[0]])
        let original = try target.export()
        let source = store("other")
        try source.open().add([words[1]])
        let valid = try source.export()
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
        future[StudyBackup.signature.count] = 2
        try reject(future, .newer)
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
