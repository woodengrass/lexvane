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
    let candidates: [String: [StudyWord]]
    let entries: [String: StudyWord]

    init(catalog: Catalog) {
        entries = Dictionary(uniqueKeysWithValues: catalog.words.map { ($0.id, $0) })
        candidates = catalog.candidates
    }

    func terms(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let term = line.trimmingCharacters(in: .whitespaces).precomposedStringWithCanonicalMapping
            return term.isEmpty || !seen.insert(Catalog.key(term)).inserted ? nil : term
        }
    }

    func resolve(_ text: String, selections: [String: String], keeping items: [ExamItem] = [],
                 newDictionaryIDs: Set<String> = []) -> [ExamItem] {
        let resolved = resolvedItems(terms(text), selections: selections, keeping: items,
                                     newDictionaryIDs: newDictionaryIDs)
        var ids = Set<String>()
        var missing = Set<String>()
        return resolved.filter { item in
            if let id = item.wordID { return ids.insert(id).inserted }
            return missing.insert(Catalog.key(item.term)).inserted
        }
    }

    func removing(_ item: ExamItem, from text: String, selections: [String: String],
                  keeping items: [ExamItem], newDictionaryIDs: Set<String>) -> (kept: [ExamItem], text: String) {
        let terms = terms(text)
        let resolved = resolvedItems(terms, selections: selections, keeping: items,
                                     newDictionaryIDs: newDictionaryIDs)
        func matches(_ candidate: ExamItem) -> Bool {
            if let id = item.wordID { return candidate.wordID == id }
            return candidate.wordID == nil && Catalog.key(candidate.term) == Catalog.key(item.term)
        }
        // Remove every input behind the visible row, including aliases collapsed during deduplication.
        let kept = zip(items, resolved).compactMap { source, candidate in
            matches(candidate) ? nil : source
        }
        let removedKeys = Set(zip(terms, resolved.dropFirst(items.count)).compactMap { term, candidate in
            matches(candidate) ? Catalog.key(term) : nil
        })
        if removedKeys.isEmpty { return (kept, text) }
        let remaining = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .filter { !removedKeys.contains(Catalog.key(String($0))) }
            .joined(separator: "\n")
        return (kept, remaining)
    }

    private func resolvedItems(_ terms: [String], selections: [String: String], keeping items: [ExamItem],
                               newDictionaryIDs: Set<String>) -> [ExamItem] {
        var addedIDs = newDictionaryIDs.intersection(items.compactMap(\.wordID))
        var imported = [String: StudyWord]()
        let added = terms.map { term in
            let key = Catalog.key(term)
            if let matches = candidates[key], let entry = matches.first(where: { $0.id == selections[key] }) ?? matches.first {
                addedIDs.insert(entry.id)
                imported[key] = entry
                return ExamItem(term: entry.word, wordID: entry.id)
            }
            return ExamItem(term: term, wordID: nil)
        }

        func replacement(for key: String) -> StudyWord? {
            if let entry = imported[key] { return entry }
            guard let matches = candidates[key], matches.count == 1,
                  let entry = matches.first, addedIDs.contains(entry.id) else { return nil }
            return entry
        }

        return (items + added).map { item in
            if item.wordID == nil, let entry = replacement(for: Catalog.key(item.term)) {
                return ExamItem(term: entry.word, wordID: entry.id)
            }
            return item
        }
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
