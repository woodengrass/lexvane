import Foundation

struct ExamItem: Codable, Hashable {
    let term: String
    let wordID: String?
}

struct StudyExam: Codable, Identifiable, Hashable {
    let id: UUID
    let name: String
    let deadline: Date
    let timeZoneID: String
    let items: [ExamItem]

    var timeZone: TimeZone { TimeZone(identifier: timeZoneID) ?? .current }

    func isActive(at date: Date) -> Bool { date < deadline }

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

        mutating func include(_ item: ExamItem, status: MemoryStatus) {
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
}

struct ExamScope {
    let candidates: [String: [StudyWord]]
    let entries: [String: StudyWord]

    init(catalog: Catalog) {
        entries = Dictionary(uniqueKeysWithValues: catalog.words.map { ($0.id, $0) })
        var matches = Dictionary(grouping: catalog.words) { Self.key($0.word) }
        let exact = Set(matches.keys)
        for word in catalog.words {
            for alias in Set(word.aliases.map(Self.key)) where !exact.contains(alias) {
                matches[alias, default: []].append(word)
            }
        }
        candidates = matches
    }

    private static func key(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()
    }

    func terms(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let term = line.trimmingCharacters(in: .whitespaces).precomposedStringWithCanonicalMapping
            return term.isEmpty || !seen.insert(Self.key(term)).inserted ? nil : term
        }
    }

    func resolve(_ text: String, selections: [String: String], keeping items: [ExamItem] = []) -> [ExamItem] {
        var result = items
        var ids = Set(items.compactMap(\.wordID))
        var missing = Set(items.filter { $0.wordID == nil }.map { Self.key($0.term) })
        for term in terms(text) {
            let key = Self.key(term)
            if let matches = candidates[key], let entry = matches.first(where: { $0.id == selections[key] }) ?? matches.first {
                if ids.insert(entry.id).inserted { result.append(ExamItem(term: entry.word, wordID: entry.id)) }
            } else if missing.insert(key).inserted {
                result.append(ExamItem(term: term, wordID: nil))
            }
        }
        return result
    }
}

extension StudySession {
    func saveExam(_ exam: StudyExam) throws { try record(.exam(exam)) }
    func removeExam(_ id: UUID) throws { try record(.removeExam(id)) }

    func applyExam(_ exam: StudyExam) {
        exams.removeAll { $0.id == exam.id }
        exams.append(exam)
        exams.sort { $0.deadline < $1.deadline }
        enroll(exam.items.compactMap(\.wordID))
    }

    func applyExamRemoval(_ id: UUID) {
        exams.removeAll { $0.id == id }
    }
}
