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

struct ExamScope {
    enum Source: Hashable {
        case saved(ExamItem)
        case input(String)
    }

    struct Row: Identifiable {
        let source: Source
        let item: ExamItem
        let choices: [StudyWord]
        var id: Source { source }
        var requiresSelection: Bool {
            if case .input = source { return item.wordID == nil && choices.count > 1 }
            return false
        }
    }

    private let candidates: [String: [StudyWord]]
    let entries: [String: StudyWord]

    init(catalog: Catalog) {
        entries = Dictionary(uniqueKeysWithValues: catalog.words.map { ($0.id, $0) })
        candidates = catalog.candidates
    }

    func resolve(_ text: String, selections: [String: String], keeping items: [ExamItem] = []) -> [Row] {
        let (saved, added) = matchedRows(text, selections: selections, keeping: items)
        var ids = Set<String>()
        var missing = Set<String>()
        return (saved + added).filter { row in
            if let id = row.item.wordID { return ids.insert(id).inserted }
            return missing.insert(Catalog.key(row.item.term)).inserted
        }
    }

    func removing(_ item: ExamItem, from text: String, selections: [String: String],
                  keeping items: [ExamItem]) -> (kept: [ExamItem], text: String) {
        let (saved, added) = matchedRows(text, selections: selections, keeping: items)
        func matches(_ candidate: ExamItem) -> Bool {
            if let id = item.wordID { return candidate.wordID == id }
            return candidate.wordID == nil && Catalog.key(candidate.term) == Catalog.key(item.term)
        }
        // Remove every input behind the visible row, including aliases collapsed during deduplication.
        let kept = zip(items, saved).compactMap { source, row in
            matches(row.item) ? nil : source
        }
        let removedKeys: Set<String> = Set(added.compactMap { row in
            if case let .input(key) = row.source, matches(row.item) { return key }
            return nil
        })
        if removedKeys.isEmpty { return (kept, text) }
        let remaining = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .filter { !removedKeys.contains(Catalog.key(Catalog.importTerm($0))) }
            .joined(separator: "\n")
        return (kept, remaining)
    }

    private func matchedRows(_ text: String, selections: [String: String], keeping items: [ExamItem])
        -> (saved: [Row], added: [Row]) {
        var addedIDs = Set<String>()
        var byKey = [String: Row]()
        let addedKeys = Catalog.importTerms(text).compactMap { term -> String? in
            let key = Catalog.key(term)
            guard byKey[key] == nil else { return nil }
            let choices = candidates[key] ?? []
            let entry = choices.count == 1 ? choices.first : choices.first(where: { $0.id == selections[key] })
            let row = Row(source: .input(key), item: ExamItem(term: entry?.word ?? term, wordID: entry?.id),
                          choices: choices)
            byKey[key] = row
            if let entry { addedIDs.insert(entry.id) }
            return key
        }

        let saved = items.map { item in
            let key = Catalog.key(item.term)
            let choices = candidates[key] ?? []
            if item.wordID.flatMap({ entries[$0] }) == nil {
                if let exact = byKey[key] {
                    if !exact.choices.isEmpty { return exact }
                    // Keep the saved identity when the re-entered spelling is still unlisted.
                    byKey[key] = Row(source: exact.source, item: item, choices: [])
                }
                if choices.count == 1, let entry = choices.first, addedIDs.contains(entry.id) {
                    return Row(source: .saved(item), item: ExamItem(term: entry.word, wordID: entry.id), choices: choices)
                }
            }
            return Row(source: .saved(item), item: item, choices: choices)
        }
        return (saved, addedKeys.compactMap { byKey[$0] })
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
