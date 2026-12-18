import Foundation
import Observation
import SQLite3

struct StudyWord: Identifiable, Codable, Hashable {
    let id: String
    let word: String
    let aliases: [String]
    let partOfSpeech: String
    let meaning: String
    let example: String
    let translation: String
    let prompt: String
    let options: [String]
    let explanation: String
}

struct Catalog {
    let words: [StudyWord]
    let version: String

    func search(_ text: String) -> [StudyWord] {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return words.filter { entry in
            key.isEmpty || ([entry.word] + entry.aliases).contains { $0.lowercased().hasPrefix(key) }
        }
    }

    struct Batch {
        var newWords: [StudyWord] = []
        var missing: [String] = []
        var duplicates = 0
    }

    func preview(_ text: String, enrolled: Set<String>) -> Batch {
        var result = Batch()
        var seen = enrolled
        var missing = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) {
            let term = line.trimmingCharacters(in: .whitespaces)
            if term.isEmpty { continue }
            let key = term.lowercased()
            if let entry = words.first(where: { ($0.aliases + [$0.word]).contains { $0.lowercased() == key } }) {
                if seen.insert(entry.id).inserted {
                    result.newWords.append(entry)
                    continue
                }
            } else if missing.insert(key).inserted {
                result.missing.append(term)
                continue
            }
            result.duplicates += 1
        }
        return result
    }
}

struct PracticeAnswer: Codable {
    let question: StudyWord
    let choice: String
    let version: String
    let date: Date
    var correct: Bool { choice.caseInsensitiveCompare(question.word) == .orderedSame }
}

private enum StudyEvent: Codable {
    case opened(String, Date)
    case added([String])
    case answered(PracticeAnswer)
    case next
    case restart
}

@Observable final class StudySession {
    let catalog: Catalog
    private let file: SQLiteFile
    private(set) var queue: [StudyWord] = []
    private(set) var recent: [StudyWord] = []
    private(set) var answers: [PracticeAnswer] = []
    private(set) var index = 0
    private(set) var feedback: PracticeAnswer?
    var current: StudyWord? { queue.indices.contains(index) ? queue[index] : nil }
    var enrolled: Set<String> { Set(queue.map(\.id)) }

    init(catalog: Catalog, url: URL) throws {
        self.catalog = catalog
        file = SQLiteFile(fileURL: url, schema: "CREATE TABLE events (id INTEGER PRIMARY KEY, data BLOB NOT NULL, expires REAL)")
        try file.withDatabase { db in
            try withStatement(db, sql: "DELETE FROM events WHERE expires <= unixepoch()") { statement in
                try check(sqlite3_step(statement), expected: SQLITE_DONE, database: db)
            }
            try withStatement(db, sql: "SELECT data FROM events ORDER BY id") { statement in
                while true {
                    let code = sqlite3_step(statement)
                    if code == SQLITE_DONE { break }
                    try check(code, expected: SQLITE_ROW, database: db)
                    guard let bytes = sqlite3_column_blob(statement, 0) else { throw CocoaError(.fileReadCorruptFile) }
                    let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                    apply(try JSONDecoder().decode(StudyEvent.self, from: data))
                }
            }
        }
    }

    func open(_ entry: StudyWord) throws {
        try record(.opened(entry.id, Date()))
    }

    func add(_ words: [StudyWord]) throws {
        var seen = enrolled
        let ids = words.map(\.id).filter { seen.insert($0).inserted }
        if !ids.isEmpty { try record(.added(ids)) }
    }

    func submit(_ choice: String, for entry: StudyWord) throws {
        guard feedback == nil, current == entry, entry.options.contains(choice) else { return }
        try record(.answered(PracticeAnswer(question: entry, choice: choice, version: catalog.version, date: Date())))
    }

    func next() throws {
        if feedback != nil { try record(.next) }
    }

    func restart() throws {
        if current == nil && !queue.isEmpty { try record(.restart) }
    }

    private func record(_ event: StudyEvent) throws {
        let data = try JSONEncoder().encode(event)
        try file.withDatabase { db in
            try withStatement(db, sql: "INSERT INTO events (data, expires) VALUES (?, ?)") { statement in
                if case .opened(_, let date) = event {
                    let expiry = date.timeIntervalSince1970 + 90 * 86400
                    try check(sqlite3_bind_double(statement, 2, expiry), expected: SQLITE_OK, database: db)
                }
                try data.withUnsafeBytes { bytes in
                    defer { sqlite3_clear_bindings(statement) }
                    try check(sqlite3_bind_blob(statement, 1, bytes.baseAddress, Int32(bytes.count), nil),
                              expected: SQLITE_OK, database: db)
                    try check(sqlite3_step(statement), expected: SQLITE_DONE, database: db)
                }
            }
        }
        apply(event)
    }

    private func apply(_ event: StudyEvent) {
        func entry(_ id: String) -> StudyWord? { catalog.words.first { $0.id == id } }
        switch event {
        case .opened(let id, _):
            if let word = entry(id) {
                recent.removeAll { $0.id == id }
                recent.insert(word, at: 0)
            }
        case .added(let ids):
            queue.append(contentsOf: ids.compactMap(entry))
        case .answered(let answer):
            answers.append(answer)
            feedback = answer
        case .next:
            index += 1
            feedback = nil
        case .restart:
            index = 0
        }
    }
}
