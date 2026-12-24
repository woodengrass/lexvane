import Foundation

struct ExamItem: Codable, Hashable {
    let term: String
    let wordID: String?
    var connectedByUpdate: Bool? = nil
}

struct ExamTermConnection: Codable {
    let term: String
    // Nil when the selected sense already has a row in the exam.
    let wordID: String?
}

struct StudyExam: Codable, Identifiable, Hashable {
    let id: UUID
    let name: String
    let deadline: Date
    let timeZoneID: String
    var items: [ExamItem]
    // Older exams and backups have no flag.
    var important: Bool? = nil

    var timeZone: TimeZone { TimeZone(identifier: timeZoneID) ?? .current }

    static func calendar(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    static func selectableDates(at now: Date, timeZone: TimeZone) -> PartialRangeFrom<Date> {
        let tomorrow = calendar(in: timeZone).dateInterval(of: .day, for: now)!.end
        return tomorrow...
    }

    func isActive(at date: Date) -> Bool { date < deadline }

    func connections(in catalog: Catalog) -> [ExamTermConnection] {
        var enrolled = Set(items.compactMap { $0.wordID.map(catalog.currentID) })
        return items.compactMap { item in
            guard item.wordID == nil,
                  let word = catalog.importRow(item.term, selecting: nil).selectedWords.first else { return nil }
            return ExamTermConnection(term: item.term, wordID: enrolled.insert(word.id).inserted ? word.id : nil)
        }
    }

    mutating func applyConnections(_ connections: [ExamTermConnection]) {
        let byTerm = Dictionary(connections.map { ($0.term, $0) }, uniquingKeysWith: { first, _ in first })
        items = items.compactMap { item in
            guard item.wordID == nil, let connection = byTerm[item.term] else { return item }
            return connection.wordID.map { ExamItem(term: item.term, wordID: $0, connectedByUpdate: true) }
        }
    }

    func progress(memory: MemoryModel, at date: Date, availableIDs: Set<String>? = nil) -> ExamProgress {
        var result = ExamProgress(total: items.count)
        for item in items {
            guard let id = item.wordID, availableIDs?.contains(id) != false else {
                result.missing.append(item)
                continue
            }
            let english = memory.status(id, direction: .englishToChinese, at: date)
            let chinese = memory.status(id, direction: .chineseToEnglish, at: date)
            if english.lastExposure == nil && chinese.lastExposure == nil { result.unseen.append(item) }
            result.english.include(item, status: english)
            result.chinese.include(item, status: chinese)
            if english.lastDelayedCorrect != nil && chinese.lastDelayedCorrect != nil { result.both += 1 }
            if [english, chinese].contains(where: {
                $0.lastDelayedCorrect == false || ($0.due.map { $0 <= date } ?? false)
            }) { result.atRisk.append(item) }
        }
        return result
    }
}

struct ExamProgress {
    struct Direction {
        var checked = 0
        var correct = 0
        var unchecked: [ExamItem] = []
        var recallTotal = 0.0

        mutating func include(_ item: ExamItem, status: MemoryStatus) {
            recallTotal += status.probability ?? 0
            if let success = status.lastDelayedCorrect {
                checked += 1
                if success { correct += 1 }
            } else {
                unchecked.append(item)
            }
        }
    }

    let total: Int
    var missing: [ExamItem] = []
    var unseen: [ExamItem] = []
    var atRisk: [ExamItem] = []
    var english = Direction()
    var chinese = Direction()
    var both = 0
    var available: Int { total - missing.count }
    var reached: Int { available - unseen.count }
    var averageRecall: Double? {
        guard available > 0 else { return nil }
        return (english.recallTotal + chinese.recallTotal) / (2 * Double(available))
    }
}

// Diff against the last explicitly saved scope, before dictionary updates
// resolve its IDs. This base is the same in current and historical replay.
struct StudyExamRevision: Codable, Sendable {
    let id: UUID
    let name: String
    let deadline: Date
    let timeZoneID: String
    let important: Bool?
    let removed: [Int]
    let inserted: [Insertion]

    struct Insertion: Codable, Sendable {
        let offset: Int
        let item: ExamItem
    }

    init(_ exam: StudyExam, from previous: [ExamItem]) {
        id = exam.id
        name = exam.name
        deadline = exam.deadline
        timeZoneID = exam.timeZoneID
        important = exam.important
        let changes = exam.items.difference(from: previous)
        removed = changes.removals.compactMap {
            if case .remove(let offset, _, _) = $0 { return offset }
            return nil
        }
        inserted = changes.insertions.compactMap {
            if case .insert(let offset, let item, _) = $0 { return Insertion(offset: offset, item: item) }
            return nil
        }
    }

    func applying(to previous: [ExamItem]) throws -> StudyExam {
        guard removed.allSatisfy(previous.indices.contains),
              removed.count <= previous.count else { throw CocoaError(.fileReadCorruptFile) }
        let newCount = previous.count - removed.count + inserted.count
        guard inserted.allSatisfy({ (0..<newCount).contains($0.offset) }) else { throw CocoaError(.fileReadCorruptFile) }
        let removals: [CollectionDifference<ExamItem>.Change] = removed.map {
            .remove(offset: $0, element: previous[$0], associatedWith: nil)
        }
        let additions: [CollectionDifference<ExamItem>.Change] = inserted.map {
            .insert(offset: $0.offset, element: $0.item, associatedWith: nil)
        }
        guard let changes = CollectionDifference(removals + additions),
              let items = previous.applying(changes) else { throw CocoaError(.fileReadCorruptFile) }
        return StudyExam(id: id, name: name, deadline: deadline, timeZoneID: timeZoneID, items: items, important: important)
    }

    func resolving(in scopes: [UUID: [ExamItem]]) throws -> StudyExam {
        guard let previous = scopes[id] else { throw CocoaError(.fileReadCorruptFile) }
        return try applying(to: previous)
    }

    static func smallerEncoding(of exam: StudyExam, previous: [ExamItem]?, than full: Data,
                                encoder: JSONEncoder) throws -> Data? {
        guard let previous else { return nil }
        let data = try encoder.encode(StudyEvent.examRevision(StudyExamRevision(exam, from: previous)))
        guard data.count < full.count else { return nil }
        guard case .examRevision(let revision) = try JSONDecoder().decode(StudyEvent.self, from: data),
              try revision.applying(to: previous) == exam else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }
}

struct ExamScope {
    struct Draft {
        let rows: [Catalog.ImportRow]
        let items: [ExamItem]
        let unavailable: Set<String>
    }

    private let catalog: Catalog
    let entries: [String: StudyWord]

    init(catalog: Catalog) {
        self.catalog = catalog
        entries = Dictionary(uniqueKeysWithValues: catalog.words.map { ($0.id, $0) })
    }

    func removing(_ key: String, from text: String, keeping items: [ExamItem]) -> (kept: [ExamItem], text: String) {
        (items.filter { catalog.importKey($0.term) != key }, catalog.removingImportTerm(key, from: text))
    }

    func resolve(_ text: String, selections: [String: Set<String>], keeping items: [ExamItem] = []) -> Draft {
        let terms = Catalog.importTerms(text)
        let inputKeys = Set(terms.map(catalog.importKey))
        let saved = Dictionary(grouping: items) { catalog.importKey($0.term) }
        var seen = Set<String>()
        let rows = (items.map(\.term) + terms).compactMap { term -> Catalog.ImportRow? in
            let key = catalog.importKey(term)
            guard seen.insert(key).inserted else { return nil }
            let kept = saved[key]
            let words = kept?.compactMap { $0.wordID.flatMap { entries[$0] } } ?? []
            // Editing keeps saved selections unless the learner re-enters or selects a missing term.
            let keepSelection = kept != nil && (!words.isEmpty || !inputKeys.contains(key))
            let selected = selections[key] ?? (keepSelection ? Set(words.map(\.id)) : nil)
            return catalog.importRow(term, selecting: selected, including: words)
        }
        let byKey = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let enteredIDs = Set(rows.lazy.filter { inputKeys.contains($0.id) }.flatMap(\.selected))
        var resolved: [ExamItem] = []
        var addedIDs = Set(items.compactMap { item -> String? in
            guard let id = item.wordID, entries[id] != nil,
                  byKey[catalog.importKey(item.term)]?.selected.contains(id) == true else { return nil }
            return id
        })
        var unavailable = Set<String>()
        var upgraded = Set<String>()
        for item in items {
            let key = catalog.importKey(item.term)
            let row = byKey[key]!
            if let id = item.wordID, entries[id] != nil {
                if row.selected.contains(id) {
                    resolved.append(item)
                }
            } else if (inputKeys.contains(key) || selections[key] != nil) && !row.selected.isEmpty {
                for word in row.selectedWords where addedIDs.insert(word.id).inserted {
                    resolved.append(ExamItem(term: word.word, wordID: word.id))
                }
            } else if row.core.count + row.other.count == 1, let word = (row.core + row.other).first,
                      enteredIDs.contains(word.id) && selections[key] == nil {
                upgraded.insert(key)
                if addedIDs.insert(word.id).inserted {
                    resolved.append(ExamItem(term: word.word, wordID: word.id))
                }
            } else {
                resolved.append(item)
                unavailable.insert(key)
            }
        }
        for row in rows {
            if row.isMissing, saved[row.id] == nil {
                resolved.append(ExamItem(term: row.term, wordID: nil))
                unavailable.insert(row.id)
            }
            for word in row.selectedWords where addedIDs.insert(word.id).inserted {
                resolved.append(ExamItem(term: word.word, wordID: word.id))
            }
        }
        return Draft(rows: rows.filter { !upgraded.contains($0.id) || unavailable.contains($0.id) },
                     items: resolved, unavailable: unavailable)
    }
}

extension StudySession {
    func saveExam(_ exam: StudyExam) throws { try record(.exam(exam)) }
    func removeExam(_ id: UUID) throws { try record(.removeExam(id)) }

    func applyExam(_ exam: StudyExam) {
        exams.removeAll { $0.id == exam.id }
        exams.append(exam)
        exams.sort { $0.deadline < $1.deadline }
    }

    func applyExamRemoval(_ id: UUID) {
        exams.removeAll { $0.id == id }
    }
}
