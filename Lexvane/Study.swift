import Foundation
import Observation
import SQLite3

enum CardDetail: Equatable {
    case answerOnly, standard, usage(english: String, translation: String?)
}

struct StudyWord: Identifiable, Codable, Hashable {
    let id: String
    let word: String
    let aliases: [String]
    let partOfSpeech: String
    let meaning: String
    let example: String
    let translation: String

    enum FirstUsage: Codable, Hashable {
        case example
        case phrase(String, translation: String?)
    }
    var firstUsage: FirstUsage? = nil

    fileprivate func usageDetail() -> CardDetail {
        let english: String
        let chinese: String?
        switch firstUsage {
        case .phrase(let phrase, let meaning):
            english = phrase
            chinese = meaning
        case .example, nil:
            english = example
            chinese = translation
        }
        let text = english.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.contains(where: { $0.isASCII && $0.isLetter }),
              text.caseInsensitiveCompare(word) != .orderedSame else { return .standard }
        let note = chinese?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .usage(english: text, translation: note == "" ? nil : note)
    }
}

struct PracticePolicy: Decodable {
    let choiceCount: Int
    let choiceDelaySeconds: Int
    let retryGapWords: Int
    let correctFeedbackMilliseconds: Int

    init(choiceCount: Int, choiceDelaySeconds: Int, retryGapWords: Int? = nil, correctFeedbackMilliseconds: Int? = nil) {
        self.choiceCount = choiceCount
        self.choiceDelaySeconds = choiceDelaySeconds
        self.retryGapWords = retryGapWords ?? 3
        self.correctFeedbackMilliseconds = correctFeedbackMilliseconds ?? 550
    }

    private enum CodingKeys: CodingKey {
        case choiceCount, choiceDelaySeconds, retryGapWords, correctFeedbackMilliseconds
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(choiceCount: values.decode(Int.self, forKey: .choiceCount),
                      choiceDelaySeconds: values.decode(Int.self, forKey: .choiceDelaySeconds),
                      retryGapWords: values.decodeIfPresent(Int.self, forKey: .retryGapWords),
                      correctFeedbackMilliseconds: values.decodeIfPresent(Int.self, forKey: .correctFeedbackMilliseconds))
    }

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
        guard (2...8).contains(practice.choiceCount), (1...30).contains(practice.choiceDelaySeconds),
              practice.retryGapWords > 0, practice.correctFeedbackMilliseconds > 0 else {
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
    case rated(UUID, familiar: Bool, gap: Int?, Date)
    case suspended(UUID, Date)
    case advanced(UUID, Date)
    case newRound
    case planned(day: Date, order: [String]?)
    case budget(minutes: Int)
    case activity(day: Date, seconds: TimeInterval)
}

@Observable final class StudySession {
    let catalog: Catalog
    private let file: SQLiteFile
    private(set) var queue: [StudyWord] = []
    private(set) var enrolledWords: [StudyWord] = []
    private var retries: [String: Exercise.Direction] = [:]
    private var priority: [String: Exercise.Direction] = [:]
    private var nextPriority: [String: Exercise.Direction] = [:]
    private(set) var recent: [StudyWord] = []
    private(set) var answers: [PracticeAnswer] = []
    private(set) var index = 0
    private(set) var feedback: PracticeAnswer?
    private(set) var selection: String?
    private(set) var paused: Set<Exercise.QuestionID> = []
    private var lastOpened: [String: Date] = [:]
    private let policy: PracticePolicy
    private let plan: DailyPlan
    private let now: () -> Date
    private var plannedDay: Date?
    private var activityStart: Date?
    private var elapsed: [Date: TimeInterval] = [:]
    private var completed: [Date: Int] = [:]
    private var recentWords: [String] = []
    private var stoppedForToday = false
    private(set) var dailyMinutes = 15
    private let estimatedSeconds: TimeInterval = 8

    private func activeSeconds(on day: Date, until end: Date) -> TimeInterval {
        guard let activityStart else { return 0 }
        // Without another interaction, only the first minute is evidence of activity.
        let activeEnd = min(end, activityStart.addingTimeInterval(60))
        return max(0, activeEnd.timeIntervalSince(max(day, activityStart)))
    }

    var spentSeconds: TimeInterval {
        let date = now()
        let day = plan.day(containing: date)
        return elapsed[day, default: 0] + activeSeconds(on: day, until: date)
    }

    private func canFit(_ count: Int) -> Bool {
        plan.canBegin(remainingSeconds: Double(dailyMinutes) * 60 - spentSeconds,
                      estimatedSeconds: estimatedSeconds * Double(count))
    }

    var todayTarget: Int { Int(Double(dailyMinutes) * 60 / estimatedSeconds) }
    var todayCompleted: Int { completed[plan.day(containing: now()), default: 0] }
    var todayFinished: Bool { todayCompleted >= todayTarget || !canFit(1) }
    private var step = 0
    private var lastRegularStep: [String: Int] = [:]
    private(set) var presentation: Presentation?
    private var revealInfo: Reveal?
    var revealed: Bool { revealInfo != nil }
    private var firstPresentation = false
    private var familiarSince: [String: Int] = [:]

    var cardDetail: CardDetail {
        guard revealed, let exercise = presentation?.exercise, exercise.mode == .card else { return .standard }
        let word = exercise.entry
        if firstPresentation { return word.firstUsage == nil ? .standard : word.usageDetail() }

        // Answer indices preserve event order even when ratings and choices share a timestamp.
        let valid = { [paused] (answer: PracticeAnswer) in
            answer.exercise.entry.id == word.id && !paused.contains(answer.exercise.questionID)
        }
        if let start = familiarSince[word.id], !answers[start...].contains(where: { !$0.correct && valid($0) }) {
            return .answerOnly
        }
        let recent = answers.reversed().lazy.filter(valid).prefix(2)
        return recent.count == 2 && recent.allSatisfy({ !$0.correct }) ? word.usageDetail() : .standard
    }
    var current: StudyWord? {
        presentation?.exercise.entry ?? (!stoppedForToday && queue.indices.contains(index) ? queue[index] : nil)
    }
    var enrolled: Set<String> { Set(enrolledWords.map(\.id)) }
    var isRetry: Bool { current.map { retries[$0.id] != nil } ?? false }
    var correctFeedbackMilliseconds: Int { policy.correctFeedbackMilliseconds }

    init(catalog: Catalog, url: URL, policy: PracticePolicy = PracticePolicy(choiceCount: 4, choiceDelaySeconds: 4),
         calendar: Calendar = .current, now: @escaping () -> Date = Date.init) throws {
        self.catalog = catalog
        self.policy = policy
        self.plan = DailyPlan(calendar: calendar)
        self.now = now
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

    func setDailyMinutes(_ value: Int) throws {
        guard value > 0, value != dailyMinutes else { return }
        try record(.budget(minutes: value))
    }

    func startActivity() throws {
        guard activityStart == nil else { return }
        try prepareToday()
        activityStart = now()
    }

    func stopActivity() throws {
        guard activityStart != nil else { return }
        try record(nil)
        activityStart = nil
    }

    func prepareToday() throws {
        let date = now()
        let day = plan.day(containing: date)
        guard day != plannedDay else { return }
        // Existing demo-2 sessions have no day marker. Keep their queue intact.
        if plannedDay == nil && (index > 0 || presentation != nil) {
            try record(.planned(day: day, order: nil))
        } else {
            try schedule(at: date)
        }
    }

    func prepareNext(extraPractice: Bool = false) throws {
        try prepareToday()
        guard presentation == nil else { return }
        stoppedForToday = !extraPractice && todayFinished
        guard !stoppedForToday, current == nil, !enrolledWords.isEmpty else { return }
        try schedule(at: now(), continuing: true)
    }

    private func schedule(at date: Date, continuing: Bool = false) throws {
        let attempts = answers.compactMap { answer -> DailyPlan.Attempt? in
            guard !paused.contains(answer.exercise.questionID) else { return nil }
            return .init(wordID: answer.exercise.entry.id, date: answer.date, correct: answer.correct,
                         direction: answer.exercise.direction.rawValue)
        }
        let pending = Set(priority.keys).union(nextPriority.keys).union(retries.keys)
        var order = plan.order(wordIDs: enrolledWords.map(\.id), attempts: attempts, priority: pending, now: date,
                               stepsSinceSeen: lastRegularStep.mapValues { step - $0 })
        if let id = presentation?.exercise.entry.id {
            order.removeAll { $0 == id }
            order.insert(id, at: 0)
        } else if continuing {
            plan.spaceReviews(&order, priority: pending, recentWords: recentWords)
        }
        try record(.planned(day: plan.day(containing: date), order: order))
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
        let exercise: Exercise
        if let direction = retries[entry.id] ?? priority[entry.id] {
            exercise = Exercise(entry: entry, mode: .card, direction: direction, options: [])
        } else {
            exercise = Exercise.make(entry: entry, words: catalog.words.shuffled(), step: step,
                                     seed: .random(in: .min ... .max), choiceCount: policy.choiceCount, paused: paused)
        }
        try record(.shown(Presentation(id: UUID(), exercise: exercise, version: catalog.version, date: now(),
                                       delaySeconds: policy.choiceDelaySeconds)))
    }

    func reveal(_ manual: Bool, for id: UUID) throws {
        guard let presentation, presentation.id == id, !revealed,
              manual || presentation.exercise.mode == .delayed else { return }
        try record(.revealed(id, Reveal(date: now(), manual: manual)))
    }

    func rate(_ familiar: Bool, for id: UUID, extraPractice: Bool = false) throws {
        guard let presentation, presentation.id == id, revealed, presentation.exercise.mode == .card else { return }
        let gap = policy.retryGapWords
        let fits = gap < queue.count - index && (extraPractice || canFit(gap + 1))
        try record(.rated(id, familiar: familiar, gap: fits ? gap : nil, now()))
    }

    func answer(_ optionID: String, for id: UUID) throws {
        guard let presentation, presentation.id == id, revealed, feedback == nil,
              let option = presentation.exercise.options.first(where: { $0.id == optionID }) else { return }
        try record(.recognized(id, optionID: option.id, choice: presentation.exercise.label(for: option), now()))
    }

    func pause(_ id: UUID) throws {
        guard presentation?.id == id, let feedback, !paused.contains(feedback.exercise.questionID) else { return }
        try record(.suspended(id, now()))
    }

    func next(_ id: UUID) throws {
        guard presentation?.id == id, feedback != nil else { return }
        try record(.advanced(id, now()))
    }

    func restart() throws {
        if current == nil && !queue.isEmpty { try schedule(at: now()) }
    }

    private func record(_ event: StudyEvent?) throws {
        let end = now()
        var events: [StudyEvent] = []
        if let event { events.append(event) }
        if let activityStart, end > activityStart {
            let firstDay = plan.day(containing: activityStart)
            let lastDay = plan.day(containing: end)
            let today = activeSeconds(on: lastDay, until: end)
            if firstDay != lastDay {
                let earlier = activeSeconds(on: firstDay, until: lastDay)
                events.append(.activity(day: firstDay, seconds: earlier))
            }
            if today > 0 { events.append(.activity(day: lastDay, seconds: today)) }
        }
        guard !events.isEmpty else { return }
        try file.withDatabase { db in
            for event in events {
                try insert(event, into: db)
            }
        }
        events.forEach(apply)
        if activityStart != nil { activityStart = end }
    }

    private func insert(_ event: StudyEvent, into db: OpaquePointer) throws {
        let data = try JSONEncoder().encode(event)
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

    private func advance(_ exercise: Exercise, at date: Date) {
        completed[plan.day(containing: date), default: 0] += 1
        let id = exercise.entry.id
        recentWords.removeAll { $0 == id }
        recentWords.append(id)
        if recentWords.count > policy.retryGapWords { recentWords.removeFirst() }
        index += 1
        feedback = nil
        presentation = nil
        revealInfo = nil
        selection = nil
    }

    private func applyRating(_ exercise: Exercise, familiar: Bool, gap: Int?) {
        let word = exercise.entry
        familiarSince[word.id] = familiar ? answers.count : nil
        priority.removeValue(forKey: word.id)
        let wasRetry = retries.removeValue(forKey: word.id) != nil
        guard !familiar else { return }
        if !wasRetry, let gap {
            var seen = Set<String>()
            for position in queue.indices.dropFirst(index + 1) {
                seen.insert(queue[position].id)
                if seen.count == gap {
                    queue.insert(word, at: position + 1)
                    retries[word.id] = exercise.direction
                    return
                }
            }
        }
        nextPriority[word.id] = exercise.direction
    }

    private func apply(_ event: StudyEvent) {
        func entry(_ id: String) -> StudyWord? { catalog.words.first { $0.id == id } }
        switch event {
        case .budget(let minutes):
            dailyMinutes = minutes
        case .activity(let day, let seconds):
            elapsed[day, default: 0] += seconds
        case .planned(let day, let order):
            plannedDay = day
            guard let order else { return }
            priority.merge(nextPriority) { _, new in new }
            priority.merge(retries) { _, new in new }
            nextPriority.removeAll()
            retries.removeAll()
            index = 0
            queue = order.compactMap(entry)
        case .opened(let id, let date):
            lastOpened[id] = date
            if let word = entry(id) {
                recent.removeAll { $0.id == id }
                recent.insert(word, at: 0)
            }
        case .added(let ids):
            let added = ids.compactMap(entry)
            enrolledWords.append(contentsOf: added)
            queue.append(contentsOf: added)
        case .presented, .selected, .answered, .paused, .next, .restart:
            break
        case .shown(let shown):
            step += 1
            let id = shown.exercise.entry.id
            firstPresentation = lastRegularStep[id] == nil
            if retries[id] == nil { lastRegularStep[id] = step }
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
            if let presentation, presentation.id == id { paused.insert(presentation.exercise.questionID) }
        case .rated(let id, let familiar, let gap, let date):
            guard let presentation, presentation.id == id else { return }
            applyRating(presentation.exercise, familiar: familiar, gap: gap)
            advance(presentation.exercise, at: date)
        case .advanced(let id, let date):
            guard let presentation, presentation.id == id else { return }
            advance(presentation.exercise, at: date)
        case .newRound:
            index = 0
            priority = nextPriority
            nextPriority.removeAll()
            queue = enrolledWords.filter { priority[$0.id] != nil } + enrolledWords.filter { priority[$0.id] == nil }
        }
    }
}
