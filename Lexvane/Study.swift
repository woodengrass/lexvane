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
}

struct PracticePolicy: Decodable {
    let choiceCount: Int
    let choiceDelaySeconds: Int

    static func bundled() throws -> PracticePolicy {
        struct Policy: Decodable {
            struct Product: Decodable { let practice: PracticePolicy }
            let product: Product
        }
        guard let url = Bundle.main.url(forResource: "policy-v1", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let practice = try decoder.decode(Policy.self, from: Data(contentsOf: url)).product.practice
        guard (2...8).contains(practice.choiceCount), (1...30).contains(practice.choiceDelaySeconds) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return practice
    }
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

struct Presentation: Codable, Identifiable {
    let id: UUID
    let exercise: Exercise
    let version: String
    let date: Date
    let delaySeconds: Int
}

struct Reveal: Codable {
    let date: Date
    let manual: Bool
}

struct PracticeAnswer {
    let exercise: Exercise
    let version: String
    let reveal: Reveal
    let option: StudyWord
    let choice: String
    let date: Date
    var correct: Bool { option.id == exercise.entry.id }
}

private enum StudyEvent: Codable {
    case opened(String, Date)
    case added([String])
    // Decode the demo-1 case names without reading the retired sentence payloads.
    case presented, selected, answered, paused, next, restart
    case shown(Presentation)
    case revealed(UUID, Reveal)
    case draft(UUID, String, Date)
    case recognized(UUID, optionID: String, choice: String, Date)
    case suspended(UUID, Date)
    case advanced(UUID, Date)
    case newRound
}

@Observable final class StudySession {
    let catalog: Catalog
    private let file: SQLiteFile
    private(set) var queue: [StudyWord] = []
    private(set) var recent: [StudyWord] = []
    private(set) var answers: [PracticeAnswer] = []
    private(set) var index = 0
    private(set) var feedback: PracticeAnswer?
    private(set) var selection: String?
    private(set) var paused: Set<String> = []
    private var lastOpened: [String: Date] = [:]
    private let policy: PracticePolicy
    private var step = 0
    private(set) var presentation: Presentation?
    private var revealInfo: Reveal?
    var revealed: Bool { revealInfo != nil }
    var current: StudyWord? {
        presentation?.exercise.entry ?? (queue.indices.contains(index) ? queue[index] : nil)
    }
    var enrolled: Set<String> { Set(queue.map(\.id)).union(paused) }
    var allPaused: Bool { !paused.isEmpty && queue.allSatisfy { paused.contains($0.id) } }

    init(catalog: Catalog, url: URL, policy: PracticePolicy = PracticePolicy(choiceCount: 4, choiceDelaySeconds: 4)) throws {
        self.catalog = catalog
        self.policy = policy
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

    func open(_ entry: StudyWord, at date: Date = Date()) throws {
        if let last = lastOpened[entry.id], (0..<60).contains(date.timeIntervalSince(last)) { return }
        try record(.opened(entry.id, date))
    }

    func add(_ words: [StudyWord]) throws {
        var seen = enrolled
        let ids = words.map(\.id).filter { seen.insert($0).inserted }
        if !ids.isEmpty { try record(.added(ids)) }
    }

    func present(_ entry: StudyWord) throws {
        guard current == entry, feedback == nil, presentation == nil else { return }
        let exercise = Exercise.make(entry: entry, words: catalog.words.shuffled(), step: step,
                                     seed: .random(in: .min ... .max), choiceCount: policy.choiceCount)
        try record(.shown(Presentation(id: UUID(), exercise: exercise, version: catalog.version, date: Date(),
                                       delaySeconds: policy.choiceDelaySeconds)))
    }

    func reveal(_ manual: Bool, for id: UUID) throws {
        guard let presentation, presentation.id == id, !revealed,
              manual || presentation.exercise.mode == .delayed else { return }
        try record(.revealed(id, Reveal(date: Date(), manual: manual)))
    }

    func select(_ option: String, for id: UUID) throws {
        guard let presentation, presentation.id == id, revealed, feedback == nil, selection != option,
              presentation.exercise.options.contains(where: { $0.id == option }) else { return }
        try record(.draft(id, option, Date()))
    }

    func submit(_ id: UUID) throws {
        guard let presentation, presentation.id == id, revealed, feedback == nil,
              let option = presentation.exercise.options.first(where: { $0.id == selection }) else { return }
        try record(.recognized(id, optionID: option.id, choice: presentation.exercise.label(for: option), Date()))
    }

    func pause(_ id: UUID) throws {
        guard presentation?.id == id, let feedback, !paused.contains(feedback.exercise.entry.id) else { return }
        try record(.suspended(id, Date()))
    }

    func next(_ id: UUID) throws {
        guard let presentation, presentation.id == id,
              feedback != nil || (presentation.exercise.mode == .card && revealed) else { return }
        try record(.advanced(id, Date()))
    }

    func restart() throws {
        if current == nil && !queue.isEmpty { try record(.newRound) }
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
        case .opened(let id, let date):
            lastOpened[id] = date
            if let word = entry(id) {
                recent.removeAll { $0.id == id }
                recent.insert(word, at: 0)
            }
        case .added(let ids):
            queue.append(contentsOf: ids.compactMap(entry))
        case .presented, .selected, .answered, .paused, .next, .restart:
            break
        case .shown(let shown):
            step += 1
            presentation = shown
            // Ordinary choices are visible at presentation.
            revealInfo = shown.exercise.mode == .choice ? Reveal(date: shown.date, manual: false) : nil
        case .revealed(let id, let reveal):
            if presentation?.id == id { revealInfo = reveal }
        case .draft(let id, let option, _):
            if presentation?.id == id { selection = option }
        case .recognized(let id, let optionID, let choice, let date):
            guard let presentation, presentation.id == id, let revealInfo,
                  let option = presentation.exercise.options.first(where: { $0.id == optionID }) else { return }
            let answer = PracticeAnswer(exercise: presentation.exercise, version: presentation.version,
                                        reveal: revealInfo, option: option, choice: choice, date: date)
            answers.append(answer)
            feedback = answer
            selection = nil
        case .suspended(let id, _):
            if let presentation, presentation.id == id { paused.insert(presentation.exercise.entry.id) }
        case .advanced(let id, _):
            guard presentation?.id == id else { return }
            if let feedback, paused.contains(feedback.exercise.entry.id) {
                queue.removeAll { $0.id == feedback.exercise.entry.id }
            } else {
                index += 1
            }
            feedback = nil
            presentation = nil
            revealInfo = nil
            selection = nil
        case .newRound:
            index = 0
        }
    }
}
