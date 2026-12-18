import XCTest
import SQLite3
@testable import Lexvane

final class StudyTests: XCTestCase {
    private let entry = StudyWord(id: "w1", word: "take", aliases: ["took"], partOfSpeech: "v.",
                                  meaning: "搭乘", example: "Take a bus.", translation: "搭公車。",
                                  prompt: "I ___ a bus.", options: ["read", "take", "make", "play"],
                                  explanation: "take a bus 表示搭公車。")

    func testAliasPrefixAndExactBatch() {
        let catalog = Catalog(words: [entry], version: "test")
        XCTAssertEqual(catalog.search(" TOo "), [entry])
        let batch = catalog.preview(" too\nTOOK\ntake\nXYZ\nxyz\n", enrolled: [])
        XCTAssertEqual(batch.newWords, [entry])
        XCTAssertEqual(batch.missing, ["too", "XYZ"])
        XCTAssertEqual(batch.duplicates, 2)
        XCTAssertEqual(catalog.preview("took", enrolled: ["w1"]).newWords, [])
    }

    func testResumeFeedbackWithoutScoringTwiceAndReplay() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let catalog = Catalog(words: [entry], version: "test")
        let first = try StudySession(catalog: catalog, url: url)
        try first.open(entry)
        XCTAssertTrue(first.queue.isEmpty)
        try first.add([entry, entry])
        try first.submit("read", for: entry)
        let resumed = try StudySession(catalog: catalog, url: url)
        try resumed.submit("take", for: entry)
        XCTAssertEqual(resumed.recent, [entry])
        XCTAssertEqual(resumed.queue, [entry])
        XCTAssertEqual(resumed.answers.map(\.choice), ["read"])
        XCTAssertEqual(resumed.feedback?.correct, false)
        try resumed.next()
        XCTAssertNil(resumed.current)
        try resumed.restart()
        XCTAssertEqual(resumed.current, entry)
        XCTAssertNil(resumed.feedback)
        try resumed.submit("take", for: entry)
        XCTAssertEqual(resumed.answers.map(\.correct), [false, true])
    }

    func testSingleQuestionReport() {
        let report = ReportTarget.question(entry).text(version: "test", issue: "解析", note: "  請核對 ")
        XCTAssertEqual(report, "lexvane｜解析\n題目：w1\n詞庫版本：test\n備註：請核對")
    }
}

final class LexvaneTests: XCTestCase {
    func testResumeSelectionBeforeScoringAndPauseAfterFeedback() throws {
        try withTemporaryDatabase { url in
            let words = StudyWord.previewWords
            let catalog = Catalog(words: words, version: "demo-1")
            let first = words[0]
            let session = try StudySession(catalog: catalog, url: url)
            try session.add([first])
            try session.present(first)
            XCTAssertEqual(try rawScalar(url, sql: "SELECT count(*) FROM events WHERE json_extract(CAST(data AS TEXT), '$.presented._0.options[0]') = 'inspect'"), 1)
            try session.select("inspect", for: first)
            let resumed = try StudySession(catalog: catalog, url: url)
            XCTAssertEqual(resumed.selection, "inspect")
            XCTAssertTrue(resumed.answers.isEmpty)
            try resumed.submit("inspect", for: first)
            try resumed.pause(first)
            let review = try StudySession(catalog: catalog, url: url)
            XCTAssertEqual(review.feedback?.question, first)
            XCTAssertEqual(review.answers.map(\.correct), [false])
            XCTAssertTrue(review.paused.contains(first.id))
            try review.next()
            try review.restart()
            XCTAssertNil(review.current)
            try review.add([first, words[1]])
            XCTAssertEqual(review.current, words[1])
            XCTAssertNil(review.selection)
            try review.submit(words[1].word, for: words[1])
            try review.next()
            let again = try StudySession(catalog: catalog, url: url)
            try again.restart()
            XCTAssertEqual(again.current, words[1])
        }
    }

    func testLookupWindowIsPerWordAcrossReopen() throws {
        try withTemporaryDatabase { url in
            let words = StudyWord.previewWords
            let catalog = Catalog(words: words, version: "demo-1")
            let session = try StudySession(catalog: catalog, url: url)
            let start = Date()
            try session.open(words[0], at: start)
            try session.open(words[1], at: start)
            let reopened = try StudySession(catalog: catalog, url: url)
            try reopened.open(words[0], at: start.addingTimeInterval(59))
            XCTAssertEqual(try rawScalar(url, sql: "SELECT count(*) FROM events"), 2)
            try reopened.open(words[0], at: start.addingTimeInterval(60))
            XCTAssertEqual(try rawScalar(url, sql: "SELECT count(*) FROM events"), 3)
        }
    }

    func testAppIdentity() {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "app.lexvane")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, "lexvane")
    }

    func testPersistenceSaveReopenReadAndDelete() throws {
        try withTemporaryDatabase { url in
            let writer = SQLiteProbeStore(fileURL: url)
            XCTAssertNil(try writer.value(forKey: 7))
            try writer.save(key: 7, value: 42)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

            // A different helper and connection must read committed on-disk data.
            let reader = SQLiteProbeStore(fileURL: url)
            XCTAssertEqual(try reader.value(forKey: 7), 42)
            XCTAssertEqual(try rawScalar(url, sql: "PRAGMA user_version"), 1)
            try reader.save(key: 7, value: -99)
            XCTAssertEqual(try writer.value(forKey: 7), -99)
            try reader.delete(key: 7)
            XCTAssertNil(try SQLiteProbeStore(fileURL: url).value(forKey: 7))
            print("Simulator SQLite \(String(cString: sqlite3_libversion())); source ID: \(String(cString: sqlite3_sourceid()))")
        }
    }

    func testPersistenceFailedMigrationPreservesExistingData() throws {
        try withTemporaryDatabase { url in
            // A conflicting unversioned table must fail, not reset existing data.
            try rawExecute(url, sql: "CREATE TABLE probe_values (key INTEGER PRIMARY KEY, value INTEGER NOT NULL); INSERT INTO probe_values VALUES (7, 42)")
            XCTAssertThrowsError(try SQLiteProbeStore(fileURL: url).save(key: 7, value: 99)) { error in
                guard case SQLiteProbeStore.Failure.sqlite = error else {
                    return XCTFail("Expected SQLite migration error, got \(error)")
                }
            }
            XCTAssertEqual(try rawScalar(url, sql: "PRAGMA user_version"), 0)
            XCTAssertEqual(try rawScalar(url, sql: "SELECT value FROM probe_values WHERE key = 7"), 42)
        }
    }

    func testPersistenceRejectsNewerSchemaWithoutDowngrading() throws {
        try withTemporaryDatabase { url in
            try rawExecute(url, sql: "PRAGMA user_version = 2")
            XCTAssertThrowsError(try SQLiteProbeStore(fileURL: url).save(key: 7, value: 42)) { error in
                XCTAssertEqual(error as? SQLiteProbeStore.Failure, .unsupportedSchema(2))
            }
            XCTAssertEqual(try rawScalar(url, sql: "PRAGMA user_version"), 2)
            XCTAssertEqual(try rawScalar(url, sql: "SELECT count(*) FROM sqlite_master WHERE name = 'probe_values'"), 0)
        }
    }

    private func withTemporaryDatabase(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Lexvane-T002-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                XCTFail("Could not clean persistence fixture: \(error)")
            }
        }
        try body(directory.appendingPathComponent("probe.sqlite"))
    }

    private func withRawDatabase<T>(_ url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        let result = sqlite3_open(url.path, &handle)
        let database = try XCTUnwrap(handle)
        defer { sqlite3_close(database) }
        XCTAssertEqual(result, SQLITE_OK)
        return try body(database)
    }

    private func rawExecute(_ url: URL, sql: String) throws {
        try withRawDatabase(url) { database in
            XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(database)))
        }
    }

    private func rawScalar(_ url: URL, sql: String) throws -> Int64 {
        try withRawDatabase(url) { database in
            var handle: OpaquePointer?
            let result = sqlite3_prepare_v2(database, sql, -1, &handle, nil)
            defer { sqlite3_finalize(handle) }
            XCTAssertEqual(result, SQLITE_OK)
            let statement = try XCTUnwrap(handle)
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            return sqlite3_column_int64(statement, 0)
        }
    }
}

final class ReportInputTests: XCTestCase {
    func testCambridgeSearchOnlyIncludesOneValidatedQuery() {
        XCTAssertEqual(ReportTarget.missing("  don't look-back  ").cambridgeURL?.absoluteString,
                       "https://dictionary.cambridge.org/search/english-chinese-traditional/direct/?q=don't%20look-back")
        XCTAssertNil(ReportTarget.missing("one&other=two").cambridgeURL)
    }

    func testInvalidMissingTermsProduceNoReport() {
        for term in ["borrow, abandon, clarify, look after, repair", "one;two", "one/two", "zero\n",
                     "one\ttwo", "one two three four five", "  ", "---", String(repeating: "a", count: 61)] {
            let target = ReportTarget.missing(term)
            XCTAssertNil(target.text(version: "v", issue: "未收錄", note: ""), term)
            XCTAssertNil(target.cambridgeURL, term)
        }
    }

    func testNoteLimitRejectsInsteadOfTruncating() {
        let target = ReportTarget.missing("look after")
        let note = String(repeating: "字", count: 300)
        XCTAssertEqual(target.text(version: "v", issue: "未收錄", note: note),
                       "lexvane｜未收錄\n缺詞：look after\n詞庫版本：v\n備註：\(note)")
        for excess in [note + "字", String(repeating: "字", count: 100_000)] {
            XCTAssertTrue(target.text(version: "v", issue: "未收錄", note: excess) == nil)
        }
    }
}
