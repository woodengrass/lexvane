import CryptoKit
import Foundation
import Observation
import OSLog
import SQLite3
import Synchronization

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
    var excludedOptionIDs: [String]? = nil

    func usageDetail() -> CardDetail {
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

    func recordRecent(_ id: String, in words: inout [String]) {
        words.removeAll { $0 == id }
        words.append(id)
        if words.count > retryGapWords { words.removeFirst() }
    }

    init(choiceCount: Int, choiceDelaySeconds: Int, retryGapWords: Int? = nil, correctFeedbackMilliseconds: Int? = nil) {
        self.choiceCount = choiceCount
        self.choiceDelaySeconds = choiceDelaySeconds
        self.retryGapWords = retryGapWords ?? 3
        self.correctFeedbackMilliseconds = correctFeedbackMilliseconds ?? 550
    }

    func withDelay(_ seconds: Int) -> PracticePolicy {
        PracticePolicy(choiceCount: choiceCount, choiceDelaySeconds: seconds, retryGapWords: retryGapWords,
                       correctFeedbackMilliseconds: correctFeedbackMilliseconds)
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

struct CatalogCorrection: Codable, Equatable, Sendable {
    let fromVersion: String
    let withdrawnQuestions: Set<Exercise.QuestionID>
    let affectedSenseIDs: Set<String>
    let explanation: String

    func applies(to version: String) -> Bool {
        // Editorial variants of the same reviewed edition share withdrawals.
        version == fromVersion || version.hasPrefix("\(fromVersion):")
    }

    func matches(_ shown: Presentation) -> Bool {
        applies(to: shown.version) && (affectedSenseIDs.contains(shown.exercise.entry.id)
            || withdrawnQuestions.contains(shown.exercise.questionID))
    }
}

// Exercise snapshots keep only the study prompt and its primary usage.
// Additional dictionary text belongs to the catalog, not each saved attempt.
struct DictionarySense: Identifiable {
    struct Pair {
        let english: String
        let translation: String?
        var part: String?
    }
    let entryID: String
    let study: StudyWord
    let isFoundational: Bool
    var id: String { study.id }
    let examples: [Pair]
    let collocations: [Pair]
    let replaces: [String]

    init(_ study: StudyWord, entryID: String? = nil, isFoundational: Bool = true,
         additionalExamples: [Pair] = [], collocations: [Pair]? = nil, primaryPart: String? = nil, replaces: [String] = []) {
        self.study = study
        self.replaces = replaces
        self.entryID = entryID ?? Catalog.key(study.word)
        self.isFoundational = isFoundational
        if study.example.isEmpty {
            examples = additionalExamples
        } else {
            var examples = [Pair(english: study.example, translation: study.translation, part: primaryPart)]
            examples.append(contentsOf: additionalExamples)
            self.examples = examples
        }
        if let collocations {
            self.collocations = collocations
        } else if case let .phrase(text, translation) = study.firstUsage {
            self.collocations = [Pair(english: text, translation: translation)]
        } else {
            self.collocations = []
        }
    }
}

struct DictionaryEntry: Identifiable {
    struct Part: Identifiable {
        var id: String { senses[0].id }
        let label: String
        let senses: [DictionarySense]
    }
    let id: String
    let senses: [DictionarySense]
    let parts: [Part]

    init(id: String, senses: [DictionarySense]) {
        self.id = id
        self.senses = senses
        var groups: [Part] = []
        var remaining = senses[...]
        while let first = remaining.first {
            let label = first.study.partOfSpeech
            let group = remaining.prefix { $0.study.partOfSpeech == label }
            groups.append(Part(label: label, senses: Array(group)))
            remaining = remaining.dropFirst(group.count)
        }
        parts = groups
    }
}

struct Catalog {
    // The ASCII index packs one byte per character.
    private static let prefixLength = 5
    private enum Prefix: Hashable {
        case ascii(UInt64)
        case text(String)

        init(_ prefix: some StringProtocol) {
            var code: UInt64 = 0
            for byte in prefix.utf8 {
                guard byte < 128, byte != 13 else {
                    self = .text(String(prefix))
                    return
                }
                code = Self.appending(byte, to: code)
            }
            self = .ascii(code)
        }

        static func appending(_ byte: UInt8, to code: UInt64) -> UInt64 {
            (code << 8) | (UInt64(byte) + 1)
        }
    }

    private struct SpellingPositions {
        let first: Int
        var others: [Int] = []

        mutating func append(_ position: Int) -> Bool {
            if (others.last ?? first) != position { others.append(position) }
            return first == position
        }
    }

    private struct AliasMatches {
        private var lastPosition: Int?
        var words: [StudyWord] = []

        mutating func append(_ word: StudyWord, at position: Int) {
            guard lastPosition != position else { return }
            words.append(word)
            lastPosition = position
        }
    }

    let optionCache = Exercise.OptionCache()
    private let prefixes: [Prefix: [Int]]
    private let spellings: [String: SpellingPositions]
    private let spellingAlphabet: [UInt8]
    private let spellingFallback: Set<Int>
    let words: [StudyWord]
    let version: String
    let digest: String?
    let corrections: [CatalogCorrection]
    private let overlappingAliases: [String: [StudyWord]]
    let candidates: [String: [StudyWord]]
    let dictionary: [String: DictionaryEntry]
    let replacements: [String: String]
    private let otherSenseIDs: Set<String>
    private let preferredSenses: [String: String]

    func currentID(_ id: String) -> String { replacements[id] ?? id }

    func predecessors(of id: String) -> [String] {
        dictionary[id]?.senses.first { $0.id == id }?.replaces ?? []
    }

    static func key(_ text: String) -> String {
        if text.utf8.allSatisfy({ (33...126).contains($0) }) { return text.lowercased() }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()
    }

    init(words: [StudyWord], version: String, corrections: [CatalogCorrection] = []) {
        self.init(senses: words.map { DictionarySense($0) }, version: version, corrections: corrections)
    }

    init(senses: [DictionarySense], version: String, corrections: [CatalogCorrection] = [],
          preferredSenses: [String: String] = [:], digest: String? = nil) {
        self.digest = digest
        var bySense = [String: DictionaryEntry](minimumCapacity: senses.count)
        for (id, group) in Dictionary(grouping: senses, by: \.entryID) {
            let entry = DictionaryEntry(id: id, senses: group)
            for sense in group { bySense[sense.id] = entry }
        }
        dictionary = bySense
        replacements = Dictionary(uniqueKeysWithValues: senses.flatMap { sense in
            sense.replaces.map { ($0, sense.id) }
        })
        otherSenseIDs = Set(senses.lazy.filter { !$0.isFoundational }.map(\.id))
        words = senses.map(\.study)
        self.version = version
        self.corrections = corrections
        self.preferredSenses = preferredSenses
        var exact = [String: [StudyWord]](minimumCapacity: words.count / 2)
        var forms = [String: AliasMatches](minimumCapacity: words.count / 2)
        var prefixIndex = [Prefix: [Int]]()
        var spellingIndex = [String: SpellingPositions](minimumCapacity: words.count)
        var alphabet = [Bool](repeating: false, count: 128)
        var fallback = Set<Int>()
        func append(_ position: Int, to positions: inout [Int]) {
            if positions.last != position { positions.append(position) }
        }
        func index(_ text: String, at position: Int) -> String {
            let plain = text.utf8.allSatisfy { (32...126).contains($0) && !(65...90).contains($0) }
            let lower = plain ? text : text.lowercased()
            let bytes = lower.utf8
            let first = spellingIndex[lower, default: SpellingPositions(first: position)].append(position)
            if plain || bytes.allSatisfy({ $0 < 128 && $0 != 13 }) {
                var code: UInt64 = 0
                for byte in bytes.prefix(Self.prefixLength) {
                    code = Prefix.appending(byte, to: code)
                    append(position, to: &prefixIndex[.ascii(code), default: []])
                }
                if first {
                    for byte in bytes { alphabet[Int(byte)] = true }
                }
            } else {
                var prefix = ""
                for character in lower.prefix(Self.prefixLength) {
                    prefix.append(character)
                    let key = Prefix(prefix.precomposedStringWithCanonicalMapping)
                    append(position, to: &prefixIndex[key, default: []])
                }
                fallback.insert(position)
            }
            if plain, bytes.first != 32, bytes.last != 32 { return lower }
            return Self.key(text)
        }
        for (position, word) in words.enumerated() {
            let headword = index(word.word, at: position)
            exact[headword, default: []].append(word)
            for alias in word.aliases {
                let key = index(alias, at: position)
                if !key.isEmpty {
                    forms[key, default: AliasMatches()].append(word, at: position)
                }
            }
        }
        prefixes = prefixIndex
        spellings = spellingIndex
        spellingAlphabet = alphabet.indices.compactMap { alphabet[$0] ? UInt8($0) : nil }
        spellingFallback = fallback
        var overlaps = [String: [StudyWord]]()
        for (key, group) in forms {
            if exact[key] != nil {
                overlaps[key] = group.words
            } else {
                exact[key] = group.words
            }
        }
        overlappingAliases = overlaps
        candidates = exact
    }

    // Keep the first matching sense for navigation, including inflected and recent lookups.
    func dictionaryMatches(_ hits: some Sequence<StudyWord>, limit: Int = .max) -> [StudyWord] {
        guard limit > 0 else { return [] }
        var seen = Set<String>()
        var results: [StudyWord] = []
        for word in hits {
            guard let entry = dictionary[word.id], seen.insert(entry.id).inserted else { continue }
            results.append(word)
            if results.count == limit { break }
        }
        return results
    }

    private func matchingForms(_ key: String) -> [StudyWord] {
        let matches = candidates[key] ?? []
        guard let aliases = overlappingAliases[key] else { return matches }
        var seen = Set(matches.map(\.id))
        return matches + aliases.filter { seen.insert($0.id).inserted }
    }

    private func exactCase(_ spelling: String, in matches: [StudyWord]) -> Set<String> {
        Set(matches.lazy.filter { $0.word == spelling || $0.aliases.contains(spelling) }.map(\.id))
    }

    private func casePriority(_ spelling: String, key: String, matches: [StudyWord]) -> Set<String> {
        guard matches.count > 1 else { return [] }
        if let preferred = preferredSenses[spelling] { return [preferred] }
        let exact = exactCase(spelling, in: matches)
        // A title-cased ordinary word (e.g. "Led" at the start of a sentence)
        // still uses its lowercase spelling when there is no exact match.
        let priority = exact.isEmpty && spelling != key ? exactCase(key, in: matches) : exact
        return priority.count < matches.count ? priority : []
    }

    private static func placingFirst(_ ids: Set<String>, in matches: [StudyWord]) -> [StudyWord] {
        guard !ids.isEmpty else { return matches }
        return matches.filter { ids.contains($0.id) } + matches.filter { !ids.contains($0.id) }
    }

    func search(_ text: String) -> [StudyWord] {
        let key = Self.key(text)
        if key.isEmpty { return words }
        let spelling = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = matchingForms(key)
        var result = Self.placingFirst(casePriority(spelling, key: key, matches: matches), in: matches)
        var seen = Set<String>()
        if let first = result.first, Self.key(first.word) != key {
            result = result.filter { seen.insert($0.id).inserted }
        } else {
            seen = Set(result.map(\.id))
        }
        let prefix = key.prefix(Self.prefixLength)
        let positions = prefixes[Prefix(prefix)] ?? []
        let shortQuery = prefix.endIndex == key.endIndex
        if shortQuery && seen.isEmpty { return positions.map { words[$0] } }
        if shortQuery { result.reserveCapacity(result.count + positions.count) }
        for position in positions {
            let word = words[position]
            guard !seen.contains(word.id) else { continue }
            if shortQuery || word.word.lowercased().hasPrefix(key) || word.aliases.contains(where: { $0.lowercased().hasPrefix(key) }) {
                result.append(word)
            }
        }
        return result
    }

    func suggestions(_ text: String) -> [StudyWord] {
        let key = Self.key(text)
        guard key.count >= 2 else { return [] }
        func nearby(_ form: String) -> Bool {
            let candidate = form.lowercased()
            let common = key.commonPrefix(with: candidate).count
            let a = key.dropFirst(common)
            let b = candidate.dropFirst(common)
            return a.dropFirst() == b || a == b.dropFirst() || a.dropFirst() == b.dropFirst() ||
                (a.prefix(2).elementsEqual(b.prefix(2).reversed()) && a.dropFirst(2) == b.dropFirst(2))
        }
        // Enumerate one-edit ASCII neighbors; keep the original Unicode comparison
        // for non-ASCII spellings and queries where enumeration would be expensive.
        if key.utf8.count <= 32, key.utf8.allSatisfy({ $0 < 128 && $0 != 13 }) {
            let bytes = Array(key.utf8)
            var positions = Set(spellingFallback)
            func include(_ spelling: String) {
                if let hits = spellings[spelling] {
                    positions.insert(hits.first)
                    positions.formUnion(hits.others)
                }
            }
            include(key)
            for i in 0...bytes.count {
                var longer = bytes
                longer.insert(0, at: i)
                for byte in spellingAlphabet {
                    longer[i] = byte
                    include(String(decoding: longer, as: UTF8.self))
                }
                guard i < bytes.count else { break }
                var changed = bytes
                changed.remove(at: i)
                include(String(decoding: changed, as: UTF8.self))
                changed = bytes
                if i + 1 < bytes.count {
                    changed.swapAt(i, i + 1)
                    include(String(decoding: changed, as: UTF8.self))
                    changed.swapAt(i, i + 1)
                }
                for byte in spellingAlphabet {
                    changed[i] = byte
                    include(String(decoding: changed, as: UTF8.self))
                }
            }
            return dictionaryMatches(positions.sorted().lazy.map { words[$0] }.filter {
                nearby($0.word) || $0.aliases.contains(where: nearby)
            }, limit: 3)
        }
        return dictionaryMatches(words.lazy.filter { nearby($0.word) || $0.aliases.contains(where: nearby) }, limit: 3)
    }

    struct ImportRow: Identifiable {
        let id: String
        let term: String
        let core: [StudyWord]
        let other: [StudyWord]
        let selected: Set<String>
        var isMissing: Bool { core.isEmpty && other.isEmpty }
        var selectedWords: [StudyWord] { (core + other).filter { selected.contains($0.id) } }
    }

    struct Batch {
        var rows: [ImportRow] = []
        var existing = Set<String>()
        var newWords: [StudyWord] = []
        var missing: [String] = []
        var repeated: [String] = []
    }

    static func importTerm(_ line: Substring) -> String {
        line.dropFirst(line.first == "\u{feff}" ? 1 : 0)
            .trimmingCharacters(in: .whitespaces).precomposedStringWithCanonicalMapping
    }

    static func importTerms(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map(importTerm).filter { !$0.isEmpty }
    }

    func removingImportTerm(_ key: String, from text: String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .filter { importKey(Self.importTerm($0)) != key }
            .joined(separator: "\n")
    }

    // Keep case variants in different rows only when capitalization resolves
    // a collision. TOOK and took otherwise keep the same selection and remove together.
    func importKey(_ term: String) -> String {
        let key = Self.key(term)
        guard term != key else { return key }
        let matches = matchingForms(key)
        guard matches.count > 1 else { return key }
        if preferredSenses[term] != nil { return term }
        let exact = exactCase(term, in: matches)
        return !exact.isEmpty && exact.count < matches.count && exact != exactCase(key, in: matches) ? term : key
    }

    func importRow(_ term: String, selecting selection: Set<String>?,
                   excluding existing: Set<String> = [], including saved: [StudyWord] = []) -> ImportRow {
        let key = Self.key(term)
        let hits = matchingForms(key)
        let priority = casePriority(term, key: key, matches: hits)
        var seen = Set<String>()
        let matches = Self.placingFirst(priority, in: hits + saved).filter { seen.insert($0.id).inserted }
        var core = matches.filter { !otherSenseIDs.contains($0.id) }
        if let preferred = preferredSenses[key], priority.isEmpty || priority.contains(preferred),
           let offset = core.firstIndex(where: { $0.id == preferred }) {
            let first = core.remove(at: offset)
            core.insert(first, at: 0)
        }
        var other = matches.filter { otherSenseIDs.contains($0.id) }
        // Keep the preselected match visible even if that spelling is only
        // available for a supplementary sense of the matching headword.
        if !priority.isEmpty, core.first.map({ priority.contains($0.id) }) != true,
           let offset = other.firstIndex(where: { priority.contains($0.id) }) {
            core.insert(other.remove(at: offset), at: 0)
        }
        let fallback = (core.first ?? other.first).map { Set([$0.id]) } ?? []
        return ImportRow(id: importKey(term), term: term, core: core, other: other,
                         selected: (selection ?? fallback).intersection(seen).subtracting(existing))
    }

    func preview(_ text: String, enrolled: Set<String>, selections: [String: Set<String>] = [:]) -> Batch {
        var result = Batch()
        var seen = Set<String>()
        var terms = Set<String>()
        for term in Self.importTerms(text) {
            let key = importKey(term)
            guard terms.insert(key).inserted else {
                result.repeated.append(term)
                continue
            }
            let row = importRow(term, selecting: selections[key], excluding: enrolled)
            guard !row.isMissing else {
                result.missing.append(term)
                continue
            }
            result.rows.append(row)
            for entry in row.core + row.other where enrolled.contains(entry.id) {
                result.existing.insert(entry.id)
            }
            var repeated = false
            for entry in row.selectedWords {
                if seen.insert(entry.id).inserted {
                    result.newWords.append(entry)
                } else {
                    repeated = true
                }
            }
            if repeated { result.repeated.append(term) }
        }
        return result
    }
}

struct Presentation: Codable, Equatable, Identifiable {
    static let fallbackReason = "，缺少可用選項或題目已暫停，改用單字卡"
    // The reveal itself can change which alternatives would be available now.
    var choiceUnavailable: Bool { exercise.mode == .card && reason?.hasSuffix(Self.fallbackReason) == true }

    let id: UUID
    let exercise: Exercise
    let version: String
    let date: Date
    let delaySeconds: Int
    var delayExperimentVersion: Int?
    var delayObservationClosed: Bool?
    var nextPresentationID: UUID?
    var day: StudyDay?
    var duration: DurationEstimate?
    var probability: Double?
    var snapshot: MemorySnapshot?
    var inheritsSnapshot: Bool?
    var reason: String?
    var reviewGap: ReviewGap?
    var extra: Bool?
    var scopeCount: Int?
    var daysLeft: Int?
    var budget: Double?
    var spacedAtPresentation: Bool?
    var load: Double?
    var retry = false
}

struct Reveal: Codable, Equatable {
    let date: Date
    let manual: Bool
}

// The history, timing and delay observations all refer to the same immutable submission.
final class PracticeAnswer: Codable, Equatable, Sendable {
    let presentationID: UUID
    let exercise: Exercise
    let version: String
    let reveal: Reveal
    let option: StudyWord
    let choice: String
    let date: Date
    let evidence: ReviewEvidence
    var correct: Bool { option.id == exercise.entry.id }

    static func == (lhs: PracticeAnswer, rhs: PracticeAnswer) -> Bool {
        lhs.sameHistory(as: rhs) && lhs.exercise == rhs.exercise && lhs.option == rhs.option && lhs.choice == rhs.choice
    }

    // Older answers no longer keep dictionary wording or the displayed label.
    fileprivate func sameHistory(as other: PracticeAnswer) -> Bool {
        presentationID == other.presentationID && version == other.version && reveal == other.reveal
            && date == other.date && evidence == other.evidence && option.id == other.option.id
            && exercise.entry.id == other.exercise.entry.id && exercise.mode == other.exercise.mode
            && exercise.direction == other.exercise.direction
            && exercise.options.elementsEqual(other.exercise.options, by: { $0.id == $1.id })
    }

    init(_ shown: Presentation, reveal: Reveal, option: StudyWord, choice: String, date: Date, evidence: ReviewEvidence) {
        presentationID = shown.id
        exercise = shown.exercise
        version = shown.version
        self.reveal = reveal
        self.option = option
        self.choice = choice
        self.date = date
        self.evidence = evidence
    }
}

struct ReviewEvidence: Codable, Equatable {
    let version: Int
    let day: StudyDay
    let presentedAt: Date
    let scopeCount: Int?
    let eligible: Bool
    let reviewGap: ReviewGap?
    let daysLeft: Int?
    let budget: Double
    var spacedAtPresentation: Bool?
    var load: Double?
    var independentDelayProbe: Bool?
}

// Only the live plan keeps its full order.
struct PlanOrder: Codable, Sendable {
    let ids: [String]
    var reasons: [String: String]

    func encoded() throws -> Data {
        let raw = try JSONEncoder().encode(self)
        return Data([0]) + (try (raw as NSData).compressed(using: .lz4) as Data)
    }

    static func decode(_ data: Data) throws -> Self {
        let json = try data.first == 0 ? (data.dropFirst() as NSData).decompressed(using: .lz4) as Data : data
        return try JSONDecoder().decode(Self.self, from: json)
    }
}

extension StudyEvent {
    // Backups and replay need a self-contained plan at the original event position.
    func includingOrder(_ data: Data) throws -> StudyEvent {
        guard case .planned(let day, nil, let target, nil, let load, let comparison, let keep?, let open) = self else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let order = try PlanOrder.decode(data)
        return .planned(day: day, order: order.ids, target: target, reasons: order.reasons,
                        load: load, comparison: comparison, keepProgress: keep, open: open)
    }
}

enum AdditionBatchID: Codable, Hashable {
    // Dates are calendar-day labels stored as midnight UTC, independent of the study day's 4 a.m. boundary.
    case dictionary(Date)
    case submission(UUID, day: Date)
    var day: Date {
        switch self {
        case .dictionary(let day), .submission(_, let day): day
        }
    }
}

struct AdditionBatch: Identifiable {
    let id: AdditionBatchID
    let words: [StudyWord]
}

struct StudyEdition: Codable, Equatable {
    let build: String
    let version: String
    let digest: String
    var corrections: [CatalogCorrection]

    static let currentBuild: String = {
        let bundle = Bundle.main
        var value = "\(bundle.infoDictionary?["CFBundleShortVersionString"] ?? "")-\(bundle.infoDictionary?["CFBundleVersion"] ?? "")"
        #if DEBUG
        // Local Command-R builds often reuse the bundle version.
        if let image = bundle.url(forResource: "Lexvane.debug", withExtension: "dylib") ?? bundle.executableURL,
           let date = try? image.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            value += "-\(date.timeIntervalSinceReferenceDate)"
        }
        #endif
        return value
    }()

    init(_ catalog: Catalog, build: String) throws {
        self.build = build
        version = catalog.version
        corrections = catalog.corrections
        if let digest = catalog.digest { self.digest = digest }
        else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let data = try encoder.encode(catalog.words) + encoder.encode(catalog.replacements)
            digest = Data(SHA256.hash(data: data)).base64EncodedString()
        }
    }
}

enum StudyEvent: Codable {
    case edition(StudyEdition, Date)
    case opened(String, Date, displaying: [String], enrolled: Bool)
    case exposed([String], Date)
    case added([String], day: StudyDay, target: Int?, batch: AdditionBatchID)
    case removedAdditions([String])
    case shown(Presentation)
    case resumedAnswer(UUID, Date)
    case revealed(UUID, Reveal)
    case recognized(UUID, optionID: String, choice: String, Date, evidence: ReviewEvidence)
    case rated(UUID, familiar: Bool, gap: Int?, Date, day: StudyDay)
    case suspended(UUID, Date)
    case advanced(UUID, Date, day: StudyDay)
    case expired(UUID, Date)
    case planned(day: StudyDay, order: [String]?, target: Int? = nil, reasons: [String: String]? = nil,
                 load: Double? = nil, comparison: RetentionPlan? = nil, keepProgress: Bool? = nil,
                 open: String? = nil)
    case cancelComparison(Date)
    case budget(minutes: Int, day: StudyDay? = nil, target: Int? = nil)
    case todayBudget(minutes: Int?, day: StudyDay, target: Int?)
    case activity(day: StudyDay, seconds: TimeInterval, extra: Bool = false)
    case phase(UUID, StudyPhase, Date)
    case slice(TimeSlice)
    case exam(StudyExam)
    case examRevision(StudyExamRevision)
    case connectExamTerms(UUID, [ExamTermConnection])
    case removeExam(UUID)
    case unenrolled([String], Date, clearsPlans: Bool? = nil)
    case extraRound(StudyDay, remaining: [String], elapsed: TimeInterval)
    case retiredExtraRound(StudyDay, elapsed: TimeInterval)
    case insight(InsightEvent)
}

@Observable final class StudySession {
    let catalog: Catalog
    @ObservationIgnored var file: SQLiteFile
    private let eventEncoder = JSONEncoder()
    private let entries: [String: StudyWord]
    private(set) var enrolled: Set<String> = []
    private(set) var queue: [StudyWord] = []
    private(set) var enrolledWords: [StudyWord] = []
    private struct AdditionMembership: Codable {
        let batch: AdditionBatchID
        let sequence: Int
    }
    private var additions: [String: AdditionMembership] = [:]
    private var additionSequence = 0
    private(set) var examEnrollmentIDs: Set<String> = []
    private let build: String
    private struct Retry: Codable, Equatable {
        let direction: Exercise.Direction
        let gap: Int
    }
    private var retries: [String: Retry] = [:]
    private var priority: [String: Exercise.Direction] = [:]
    private var nextPriority: [String: Exercise.Direction] = [:]
    private(set) var recent: [StudyWord] = []
    private(set) var answers: [PracticeAnswer] = []
    private var archivedAnswers = 0
    var answerCount: Int { archivedAnswers + answers.count }
    private(set) var index = 0
    private(set) var feedback: PracticeAnswer?
    private(set) var paused: Set<Exercise.QuestionID> = []
    private(set) var excludedAnswers: Set<UUID> = []
    private var seenCorrections: Set<Int> = []
    private(set) var pendingCorrections: Set<String> = []

    var correctionNotices: [String] {
        catalog.corrections.indices.compactMap { index in
            let correction = catalog.corrections[index]
            // Withdrawn enrollments can predate the learner's first question.
            guard seenCorrections.contains(index) || correction.affectedSenseIDs.contains(where: {
                entries[$0] == nil && (isPersonallyAdded($0) || examEnrollmentIDs.contains($0))
            }) else { return nil }
            if let exercise = presentation?.exercise, feedback == nil, exercise.mode != .card || !revealed {
                let visible = exercise.questionID.optionIDs.union([exercise.entry.id])
                if !correction.affectedSenseIDs.isDisjoint(with: visible) ||
                    correction.withdrawnQuestions.contains(where: { !$0.optionIDs.isDisjoint(with: visible) }) {
                    return nil
                }
            }
            return correction.explanation
        }
    }
    private var lastOpened: [String: Date] = [:]
    let policy: PracticePolicy
    private(set) var plan: DailyPlan
    private let followsSystemCalendar: Bool
    let now: () -> Date
    @ObservationIgnored private var optionCandidates: Exercise.Candidates?
    func practicePlanner(at date: Date) -> LearningPlanner {
        if let cached = optionCandidates, date < cached.expires {
            return LearningPlanner(candidates: cached)
        }
        optionCandidates = Exercise.Candidates(catalog: catalog, enrolled: enrolled, exams: exams, memory: memory, at: date)
        newWordCosts = nil
        return LearningPlanner(candidates: optionCandidates)
    }
    private(set) var generation = 0
    var memory = MemoryModel()
    var durations = DurationModel()
    private(set) var delayExperiment = ChoiceDelayExperiment()
    var exams: [StudyExam] = []
    private var savedExamScopes: [UUID: [ExamItem]] = [:]
    private var activeExams: (from: Date, until: Date, deadlines: [String: Date], missing: Int)?
    var insights = StudyInsights()
    private var plannedDay: Date?
    private var comparisonDay: StudyDay?
    private var needsPlan = false
    private var reasons: [String: String] = [:]
    private var awaitingOrder = false
    private var reviewLoad: Double?
    private var activityStart: Date?
    private(set) var elapsed: [Date: TimeInterval] = [:]
    private(set) var extraElapsed: [Date: TimeInterval] = [:]
    private(set) var completed: [Date: Int] = [:]
    private var extraCompleted: [Date: Int] = [:]
    private var extraDay: Date?
    private struct ExtraRound: Codable, Equatable {
        let day: StudyDay
        var remaining: [String]
        let elapsed: TimeInterval
        var total: Int?
    }
    private static let extraRoundSeconds: TimeInterval = 5 * 60
    private var extraRound: ExtraRound?
    private var nextExtra = false
    private var recentWords: [String] = []
    private var stoppedForToday = false
    private(set) var normalMinutes = 15
    private var override: (day: Date, minutes: Int)?
    private var target: (day: Date, count: Int)?
    private var today: Date { plan.day(containing: now()) }
    var todayMinutes: Int? { override?.day == today ? override?.minutes : nil }
    var dailyMinutes: Int { todayMinutes ?? normalMinutes }
    private(set) var phase: StudyPhase?
    private var lastInteraction: Date?
    private(set) var slices: [TimeSlice] = []
    var waitedSeconds: Double { slices.reduce(0) { $0 + ($1.phase == .waiting ? $1.seconds : 0) } }

    private func activeSeconds(on day: Date, until end: Date) -> TimeInterval {
        guard let activityStart else { return 0 }
        // Without another interaction, only the first minute is evidence of activity.
        let activeEnd = min(end, activityStart.addingTimeInterval(60))
        return max(0, activeEnd.timeIntervalSince(max(day, activityStart)))
    }

    private var practicingExtra: Bool { presentation?.extra ?? nextExtra }

    private func addSeconds(_ seconds: Double, on day: Date, extra: Bool) {
        if extra { extraElapsed[day, default: 0] += seconds }
        else { elapsed[day, default: 0] += seconds }
    }

    var spentSeconds: TimeInterval {
        let date = now()
        let day = plan.day(containing: date)
        return elapsed[day, default: 0] + (practicingExtra ? 0 : activeSeconds(on: day, until: date))
    }

    private var remainingSeconds: Double { Double(dailyMinutes) * 60 - spentSeconds }
    var todayMinutesLeft: Int {
        guard remainingSeconds > 0 else { return 0 }
        return min(dailyMinutes, Int((remainingSeconds / 60).rounded(.up)))
    }
    var todayTimeLeftText: String {
        "剩 \(max(todayMinutesLeft, 1)) 分鐘"
    }
    var todayTimeLeftSpokenText: String {
        "剩下約 \(max(todayMinutesLeft, 1)) 分鐘"
    }
    var todayProgressFraction: Double {
        let target = todayTarget
        let questionShare = target > 0
            ? Double(min(completed[today, default: 0], target)) / Double(target) : 0
        let totalSeconds = Double(dailyMinutes) * 60
        let timeShare = totalSeconds > 0 ? spentSeconds / totalSeconds : 0
        return min(max(max(questionShare, timeShare), 0), 1)
    }
    var extraProgressFraction: Double {
        guard let round = extraRound, plan.localStart(round.day) == today else { return 0 }
        let spent = extraElapsed[today, default: 0] - round.elapsed
            + (practicingExtra ? activeSeconds(on: today, until: now()) : 0)
        let timeShare = spent / Self.extraRoundSeconds
        // The word on screen was removed from `remaining` when it appeared, but
        // it is not done until answered, so it does not count as progress yet.
        let current = usesSeparateExtraQueue(presentation) ? 1 : 0
        let wordShare: Double
        if let total = round.total, total > 0 {
            wordShare = Double(max(0, total - round.remaining.count - current)) / Double(total)
        } else {
            wordShare = round.remaining.isEmpty && current == 0 ? 1 : 0
        }
        return min(max(max(wordShare, timeShare), 0), 1)
    }
    var todayTarget: Int {
        if let target, target.day == today { return target.count }
        return plannedCount(minutes: dailyMinutes, words: enrolledWords, at: now())
    }
    var todayCompleted: Int { completed[today, default: 0] + todayExtraCompleted }
    var todayExtraCompleted: Int { extraCompleted[today, default: 0] }
    private var remainingCount: Int { todayTarget - completed[today, default: 0] }
    private var submissionDay: Date? { feedback.map { plan.localStart($0.evidence.day) } }
    var todayFinished: Bool {
        if remainingCount <= 0 || extraDay == today || remainingSeconds <= 0 { return true }
        let next = presentation == nil ? index : index + 1
        guard queue.indices.contains(next) else { return false }
        let entry = queue[next]
        let date = now()
        let question = exercise(entry, step: step, at: date, diagnostics: diagnosticIDs)
        let estimate = presentationEstimate(question, at: date, extra: false)
        return !plan.canBegin(remainingSeconds: remainingSeconds, estimatedSeconds: estimate.duration.seconds)
    }
    private(set) var step = 0
    private(set) var lastRegularStep: [String: Int] = [:]
    private(set) var presentation: Presentation?
    // Reserve one draw for the next question across budget checks, retries and relaunches.
    private var nextPresentationID = UUID()
    private var lastSnapshot: MemorySnapshot?
    private var lastCompaction = 0
    private var packingHistory = true
    private var revealInfo: Reveal?
    var revealed: Bool { revealInfo != nil }
    private var firstPresentation = false
    private var familiarSince: [String: Int] = [:]
    struct Mistake: Codable, Equatable, Sendable {
        var last: Int
        var consecutive: Int
    }
    private var mistakes: [String: Mistake] = [:]

    var cardDetail: CardDetail {
        guard revealed, let exercise = presentation?.exercise, exercise.mode == .card else { return .standard }
        return cardHistory.detail(exercise.entry, first: firstPresentation)
    }

    struct CardHistory: Sendable {
        let familiarSince: [String: Int]
        let mistakes: [String: Mistake]

        func detail(_ word: StudyWord, first: Bool) -> CardDetail {
            if first { return word.firstUsage == nil ? .standard : word.usageDetail() }
            // Answer indices preserve event order even when ratings and choices share a timestamp.
            let errors = mistakes[word.id]
            if let start = familiarSince[word.id], (errors?.last ?? -1) < start { return .answerOnly }
            return (errors?.consecutive ?? 0) >= 2 ? word.usageDetail() : .standard
        }
    }

    private var cardHistory: CardHistory { CardHistory(familiarSince: familiarSince, mistakes: mistakes) }
    var current: StudyWord? {
        if let presentation { return presentation.exercise.entry }
        if nextExtra, let extraRound { return extraCandidate(in: extraRound) }
        return !stoppedForToday && queue.indices.contains(index) ? queue[index] : nil
    }
    var isRetry: Bool {
        guard !usesSeparateExtraQueue(presentation) else { return false }
        return current.map { retries[$0.id] != nil } ?? false
    }
    var correctFeedbackMilliseconds: Int { policy.correctFeedbackMilliseconds }

    enum AnswerHistory { case full, recent }
    enum BackupHistory { case legacy, packed }
    struct HistoryRewriteMismatch: Error {}

    static func database(at url: URL) -> SQLiteFile {
        SQLiteFile(fileURL: url, schema: "CREATE TABLE events (id INTEGER PRIMARY KEY, data BLOB NOT NULL, expires REAL, boundary INTEGER)",
                   pageSize: 2048)
    }

    init(catalog: Catalog, url: URL, policy: PracticePolicy = PracticePolicy(choiceCount: 4, choiceDelaySeconds: 3),
         calendar: Calendar? = nil, history: AnswerHistory = .full, populate: ((OpaquePointer) throws -> Void)? = nil,
         validateReplay: ((StudySession, StudyEvent, Bool) throws -> Void)? = nil, backupHistory: BackupHistory? = nil,
         build: String = StudyEdition.currentBuild, now: @escaping () -> Date = Date.init) throws {
        followsSystemCalendar = calendar == nil
        let calendar = calendar ?? .current
        self.catalog = catalog
        self.build = build
        self.entries = Dictionary(uniqueKeysWithValues: catalog.words.map { ($0.id, $0) })
        self.policy = policy
        self.plan = DailyPlan(calendar: calendar)
        self.now = now
        file = Self.database(at: url)
        for correction in catalog.corrections {
            paused.formUnion(correction.withdrawnQuestions)
        }
        var checkpoint: (id: Int64, state: Checkpoint)?
        var needsVacuum = false
        let edition = try StudyEdition(catalog, build: build)
        let initialPresentationID = nextPresentationID
        let restoringBackup = backupHistory != nil
        try file.withDatabase { db in
            // Never turn an unsupported or interrupted installation into an empty history.
            let obsolete = try withStatement(db, sql: "SELECT count(*) FROM pragma_table_info('events') WHERE name = 'boundary'") { statement in
                try check(sqlite3_step(statement), expected: SQLITE_ROW, database: db)
                return sqlite3_column_int(statement, 0) == 0
            }
            if obsolete { throw SQLiteFile.Failure.unsupportedSchema(1) }
            let (legacyStorage, oldRoundIndex) = try withStatement(db, sql: """
                SELECT EXISTS(SELECT 1 FROM events) AND NOT EXISTS(SELECT 1 FROM sqlite_master WHERE name = 'study_senses'),
                       EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = 'study_extra_rounds')
                """) { row in
                try check(sqlite3_step(row), expected: SQLITE_ROW, database: db)
                return (sqlite3_column_int(row, 0) != 0, sqlite3_column_int(row, 1) != 0)
            }
            if legacyStorage {
                try check(sqlite3_exec(db, """
                    DROP TRIGGER IF EXISTS changed_study_event;
                    DROP TRIGGER IF EXISTS removed_study_event;
                    """, nil, nil, nil), expected: SQLITE_OK, database: db)
            }
            try check(sqlite3_exec(db, """
                CREATE TABLE IF NOT EXISTS study_senses (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS compacting_history (through INTEGER PRIMARY KEY);
                CREATE TABLE IF NOT EXISTS study_vacuum_pending (id INTEGER PRIMARY KEY CHECK (id = 1));
                CREATE TABLE IF NOT EXISTS study_compaction (id INTEGER PRIMARY KEY CHECK (id = 1), event INTEGER, step INTEGER);
                CREATE TABLE IF NOT EXISTS study_deferred_attempts (first INTEGER PRIMARY KEY, last INTEGER);
                CREATE INDEX IF NOT EXISTS extra_round_events ON events(id) WHERE boundary = 2;
                CREATE INDEX IF NOT EXISTS editions ON events(id) WHERE boundary = 1;
                CREATE TABLE IF NOT EXISTS repeat_exposure (word TEXT PRIMARY KEY, latest REAL NOT NULL);
                CREATE TABLE IF NOT EXISTS current_plan (id INTEGER PRIMARY KEY, event INTEGER NOT NULL, ranking BLOB NOT NULL);
                CREATE INDEX IF NOT EXISTS expiring_events ON events(expires) WHERE expires IS NOT NULL;
                CREATE TABLE IF NOT EXISTS study_checkpoint (
                    id INTEGER PRIMARY KEY, event INTEGER NOT NULL, state BLOB NOT NULL, digest BLOB
                );
                CREATE TRIGGER IF NOT EXISTS changed_study_event AFTER UPDATE ON events
                WHEN NOT EXISTS (SELECT 1 FROM compacting_history) BEGIN
                    DELETE FROM study_checkpoint WHERE event >= min(OLD.id, NEW.id);
                END;
                CREATE TRIGGER IF NOT EXISTS removed_study_event AFTER DELETE ON events
                WHEN NOT EXISTS (SELECT 1 FROM compacting_history) BEGIN
                    DELETE FROM study_checkpoint WHERE event >= OLD.id;
                END;
                CREATE TRIGGER IF NOT EXISTS inserted_study_event AFTER INSERT ON events BEGIN
                    DELETE FROM study_checkpoint WHERE event >= NEW.id;
                END;
                """, nil, nil, nil), expected: SQLITE_OK, database: db)
            lastCompaction = try StudyHistory.compactionPosition(db).step
            // A negative step records that a prior conversion kept the raw rows.
            let converting = legacyStorage || backupHistory == .legacy || lastCompaction < 0
            try populate?(db)
            try check(sqlite3_exec(db, "DELETE FROM repeat_exposure WHERE latest <= unixepoch() - 90 * 86400",
                                   nil, nil, nil), expected: SQLITE_OK, database: db)
            try withStatement(db, sql: "DELETE FROM events WHERE expires <= unixepoch()") { statement in
                try check(sqlite3_step(statement), expected: SQLITE_DONE, database: db)
            }
            let previous = try Self.latestEdition(db)
            // A storage-only upgrade must not discard the current cursor or
            // an unfinished prompt merely because the app build changed.
            if converting { try invalidateCheckpoint(db) }
            let keepingEdition = converting && previous?.edition.version == edition.version
                && previous?.edition.digest == edition.digest && previous?.edition.corrections == edition.corrections
            let boundary = previous.flatMap { keepingEdition || $0.edition == edition ? $0.id : nil }
            if boundary == nil {
                try invalidateCheckpoint(db)
                try check(sqlite3_exec(db, "DELETE FROM current_plan", nil, nil, nil), expected: SQLITE_OK, database: db)
            }
            let saved = if !restoringBackup, !converting, history == .recent, let boundary {
                try restoreCheckpoint(db, calendar: calendar, boundary: boundary)
            } else { Int64(0) }
            var latest = try readHistory(db, after: saved, boundary: boundary, validating: validateReplay)
            if boundary == nil {
                let date = now()
                // Persist the choices with the edition marker so future replay never reselects them.
                if let old = previous?.edition, old.version != edition.version || old.digest != edition.digest {
                    for exam in exams where exam.isActive(at: date) {
                        let connections = exam.connections(in: catalog)
                        if !connections.isEmpty {
                            let event = StudyEvent.connectExamTerms(exam.id, connections)
                            try Self.insert(event, into: db)
                            readFact(event)
                        }
                    }
                }
                let marker = StudyEvent.edition(edition, date)
                try Self.insert(marker, into: db)
                latest = sqlite3_last_insert_rowid(db)
                if !converting, !restoringBackup, let previous, !previous.edition.corrections.isEmpty {
                    try StudyHistory.retireEdition(db, id: previous.id, edition: previous.edition, date: previous.date)
                }
                readFact(marker)
                resolveEnrollment()
            }
            guard !awaitingOrder else { throw CocoaError(.fileReadCorruptFile) }
            replaying = false
            for event in self.history { learn(event) }
            // Repeated lookups replay after answers and expire separately. Never bake them into a checkpoint.
            if history == .recent, latest != saved {
                checkpoint = (latest, makeCheckpoint(calendar: calendar))
            }
            try readRepeatExposures(db)
            if converting || restoringBackup {
                try check(sqlite3_exec(db, "SAVEPOINT rewrite_history", nil, nil, nil), expected: SQLITE_OK, database: db)
                if converting {
                    if keepingEdition, let previous {
                        try StudyHistory.replace(db, id: previous.id, data: JSONEncoder().encode(StudyEvent.edition(edition, previous.date)))
                    }
                    try compact(db)
                    try StudyHistory.rewriteLegacyEvents(db, compactExams: true)
                    try StudyHistory.retireExtraRounds(db, keepingLatest: true)
                    try StudyHistory.retireEditions(db)
                } else if boundary == nil, let previous, !previous.edition.corrections.isEmpty {
                    try StudyHistory.retireEdition(db, id: previous.id, edition: previous.edition, date: previous.date)
                }
                do {
                    try verifyRewrittenHistory(db, edition: edition, boundary: boundary ?? latest,
                                               initialPresentationID: initialPresentationID)
                } catch {
                    if restoringBackup { throw HistoryRewriteMismatch() }
                    // Leave the source rows authoritative and retry conversion on a later open.
                    try check(sqlite3_exec(db, """
                        ROLLBACK TO rewrite_history;
                        INSERT OR REPLACE INTO study_compaction VALUES (1, 0, -1);
                        """, nil, nil, nil), expected: SQLITE_OK, database: db)
                    packingHistory = false
                    Logger(subsystem: "app.lexvane", category: "study").warning("Original study history retained: \(error)")
                }
                if converting && packingHistory {
                    lastCompaction = step
                    try check(sqlite3_exec(db, "INSERT OR IGNORE INTO study_vacuum_pending VALUES (1)",
                                           nil, nil, nil), expected: SQLITE_OK, database: db)
                }
                try check(sqlite3_exec(db, "RELEASE rewrite_history", nil, nil, nil), expected: SQLITE_OK, database: db)
            } else if history == .recent && step - lastCompaction >= 32 {
                try compact(db)
                lastCompaction = step
            }
            // Databases written by earlier builds of this branch used a byte-prefix index.
            if oldRoundIndex {
                if !converting {
                    try StudyHistory.preservingCheckpoint(db) { _ in
                        try StudyHistory.rewriteLegacyEvents(db, compactExams: false)
                    }
                }
                try check(sqlite3_exec(db, "DROP INDEX study_extra_rounds", nil, nil, nil), expected: SQLITE_OK, database: db)
            }
            needsVacuum = try withStatement(db, sql: "SELECT EXISTS(SELECT 1 FROM study_vacuum_pending)") { row in
                try check(sqlite3_step(row), expected: SQLITE_ROW, database: db)
                return sqlite3_column_int(row, 0) != 0
            }
        }
        if let checkpoint { saveCheckpoint(checkpoint.state, through: checkpoint.id) }
        if needsVacuum {
            // Only clear the durable work marker after SQLite has reclaimed
            // the old pages. A kill or lock between commits leaves it set.
            do {
                try file.vacuum()
                try file.withDatabase { db in
                    try check(sqlite3_exec(db, "DELETE FROM study_vacuum_pending", nil, nil, nil),
                              expected: SQLITE_OK, database: db)
                }
            }
            catch { Logger(subsystem: "app.lexvane", category: "study").warning("Unused pages retained: \(error)") }
        }
    }

    // The session is already restored. Only the optional acceleration of the next launch can fail here.
    private func saveCheckpoint(_ state: Checkpoint, through event: Int64) {
        do {
            let (core, memory, durations) = try Self.checkpointWork(
                { try Self.checkpointSegment(state.core) },
                { try state.memory.checkpoint() },
                { try state.durations.checkpoint() }
            )
            // One write and one digest keep the independently encoded rows tied to the same event.
            let digest = Self.checkpointDigest(event: event, segments: [core, memory, durations])
            try file.withDatabase { db in
                try withStatement(db, sql: """
                    INSERT OR REPLACE INTO study_checkpoint (id, event, state, digest)
                    SELECT 1, ?1, ?2, ?5 WHERE (SELECT max(id) FROM events) = ?1
                    UNION ALL SELECT 2, ?1, ?3, NULL WHERE (SELECT max(id) FROM events) = ?1
                    UNION ALL SELECT 3, ?1, ?4, NULL WHERE (SELECT max(id) FROM events) = ?1
                    """) { statement in
                    try check(sqlite3_bind_int64(statement, 1, event), expected: SQLITE_OK, database: db)
                    for (index, segment) in [core, memory, durations, Data(digest)].enumerated() {
                        try segment.withUnsafeBytes { bytes in
                            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                            try check(sqlite3_bind_blob64(statement, Int32(index + 2), bytes.baseAddress, UInt64(bytes.count), transient),
                                      expected: SQLITE_OK, database: db)
                        }
                    }
                    try check(sqlite3_step(statement), expected: SQLITE_DONE, database: db)
                }
            }
        } catch {
            Logger(subsystem: "app.lexvane", category: "study").warning("Checkpoint unavailable: \(error)")
        }
    }

    private static func latestEdition(_ db: OpaquePointer) throws -> (id: Int64, edition: StudyEdition, date: Date)? {
        try withStatement(db, sql: "SELECT id, data FROM events WHERE boundary = 1 ORDER BY id DESC LIMIT 1") { row in
            let result = sqlite3_step(row)
            if result == SQLITE_DONE { return nil }
            try check(result, expected: SQLITE_ROW, database: db)
            guard let bytes = sqlite3_column_blob(row, 1),
                  case .edition(let written, let date) = try JSONDecoder().decode(StudyEvent.self, from:
                    Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 1)))) else { throw CocoaError(.fileReadCorruptFile) }
            return (sqlite3_column_int64(row, 0), written, date)
        }
    }

    @discardableResult
    private func readHistory(_ db: OpaquePointer, after saved: Int64 = 0, boundary: Int64?,
                             validating validate: ((StudySession, StudyEvent, Bool) throws -> Void)? = nil) throws -> Int64 {
        var latest = saved
        var senses: [String]?
        try withStatement(db, sql: """
            SELECT e.id, e.data, p.ranking FROM events e LEFT JOIN current_plan p ON p.event = e.id
            WHERE e.id > ? ORDER BY e.id
            """) { statement in
            try check(sqlite3_bind_int64(statement, 1, saved), expected: SQLITE_OK, database: db)
            var rows: [Data] = []
            var size = 0
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { break }
                try check(code, expected: SQLITE_ROW, database: db)
                latest = sqlite3_column_int64(statement, 0)
                guard let bytes = sqlite3_column_blob(statement, 1) else { throw CocoaError(.fileReadCorruptFile) }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
                if senses == nil && StudyHistory.packed(data) { senses = try StudyHistory.readSenses(db) }
                rows.append(data)
                size += data.count
                // A single daily plan can be much larger than a typical answer.
                let ranking = sqlite3_column_blob(statement, 2).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, 2))) }
                if latest == boundary || rows.count == 1024 || size >= 262_144 || ranking != nil {
                    try replay(rows, factsOnly: boundary.map { latest <= $0 } ?? true,
                               validating: validate, senses: senses ?? [], lastOrder: ranking)
                    if latest == boundary { resolveEnrollment() }
                    rows.removeAll(keepingCapacity: true)
                    size = 0
                }
            }
            if !rows.isEmpty { try replay(rows, factsOnly: boundary == nil, validating: validate, senses: senses ?? []) }
        }
        return latest
    }

    private func readRepeatExposures(_ db: OpaquePointer) throws {
        var latestLookup = lastOpened
        try withStatement(db, sql: "SELECT word, latest FROM repeat_exposure ORDER BY latest, rowid") { statement in
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { break }
                try check(code, expected: SQLITE_ROW, database: db)
                let id = catalog.currentID(String(cString: sqlite3_column_text(statement, 0)))
                let date = Date(timeIntervalSince1970: sqlite3_column_double(statement, 1))
                hasLookupHistory = true
                rememberExposure(id, at: date)
                if date > latestLookup[id, default: .distantPast] {
                    if latestLookup[id] == nil, let word = entries[id] { recent.append(word) }
                    latestLookup[id] = date
                }
            }
        }
        // Repeated views affect navigation but never extend the 60-second prompt window.
        recent.sort { latestLookup[$0.id, default: .distantPast] > latestLookup[$1.id, default: .distantPast] }
    }

    private func verifyRewrittenHistory(_ db: OpaquePointer, edition: StudyEdition, boundary: Int64,
                                        initialPresentationID: UUID) throws {
        // Read through the writer's connection, so this sees uncommitted rows
        // and cannot accidentally reuse the original session or its checkpoint.
        guard let marker = try Self.latestEdition(db), marker.id == boundary, marker.edition == edition else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let copy = StudySession(catalog: catalog, entries: entries, file: file, policy: policy, build: build,
                                plan: plan, date: now())
        copy.nextPresentationID = initialPresentationID
        for correction in catalog.corrections { copy.paused.formUnion(correction.withdrawnQuestions) }
        try copy.readHistory(db, boundary: boundary)
        copy.replaying = false
        for event in copy.history { copy.learn(event) }
        try copy.readRepeatExposures(db)

        let expected = makeCheckpoint(calendar: plan.calendar, comparingReplay: true)
        let rewritten = copy.makeCheckpoint(calendar: plan.calendar, comparingReplay: true)
        guard !copy.awaitingOrder, copy.stoppedForToday == stoppedForToday, copy.nextExtra == nextExtra,
              expected.core == rewritten.core, expected.memory == rewritten.memory,
              expected.durations == rewritten.durations, excludedAnswers == copy.excludedAnswers,
              answers.elementsEqual(copy.answers, by: { $0.sameHistory(as: $1) })
        else { throw CocoaError(.fileReadCorruptFile) }
    }

    private func replay(_ rows: [Data], factsOnly: Bool,
                        validating validate: ((StudySession, StudyEvent, Bool) throws -> Void)?,
                        senses: [String], lastOrder: Data? = nil) throws {
        // Only decode independent copies in parallel. SQLite and all session
        // mutations stay on the caller, in event ID order, including errors.
        let chunkSize = max(1, (rows.count + 3) / 4)
        let count = (rows.count + chunkSize - 1) / chunkSize
        let results = Mutex([(index: Int, events: Result<[StudyEvent], Error>)]())
        DispatchQueue.concurrentPerform(iterations: count) { index in
            let decoder = JSONDecoder()
            let chunk = rows[(index * chunkSize)...].prefix(chunkSize)
            let result = Result { try chunk.flatMap { try StudyHistory.decode($0, senses: senses, decoder: decoder) } }
            results.withLock { $0.append((index, result)) }
        }
        let ordered = results.withLock { $0.sorted { $0.index < $1.index } }
        for chunk in ordered {
            let events = try chunk.events.get()
            for (offset, decoded) in events.enumerated() {
                var event = decoded
                if !factsOnly, let lastOrder, chunk.index == count - 1, offset == events.count - 1 {
                    event = try decoded.includingOrder(lastOrder)
                }
                if case .examRevision(let revision) = event {
                    event = try .exam(revision.resolving(in: savedExamScopes))
                }
                try validate?(self, event, factsOnly)
                if factsOnly {
                    readFact(event)
                    switch event {
                    case .planned(let day, _, let count?, _, _, _, _, _), .added(_, let day, let count?, _),
                         .budget(_, let day?, let count?), .todayBudget(_, let day, let count?):
                        // A stored count already reflects the practice available in that edition.
                        recordOffer(count, on: plan.localStart(day), available: count > 0)
                    default: break
                    }
                } else {
                    apply(event)
                }
            }
        }
    }

    // Derived data only. The event log remains authoritative across calendar, catalog and model changes.
    private struct SavedBatch: Codable, Equatable {
        let id: AdditionBatchID
        let sequences: [String: Int]
    }

    private struct Checkpoint {
        let core: CheckpointState
        let memory: MemoryModel
        let durations: DurationModel
    }

    private struct CheckpointState: Codable, Equatable, Sendable {
        let revision: Int
        let zone: String
        let retryGap: Int
        let queue: [String]
        let index: Int
        let activeEnrollment: [String]
        let additions: [SavedBatch]
        let additionSequence: Int
        let examEnrollmentIDs: Set<String>
        let excludedAnswers: Set<UUID>
        let seenCorrections: Set<Int>
        let pendingCorrections: Set<String>
        let hasLookupHistory: Bool
        let retries: [String: Retry]
        let priority, nextPriority: [String: Exercise.Direction]
        let recent: [String]
        let lastOpened: [String: Date]
        let answerCount: Int
        let answers: [PracticeAnswer]
        let feedback: Bool
        let paused: Set<Exercise.QuestionID>
        let exams: [StudyExam]
        let originalExamScopes: [UUID: [ExamItem]]
        let insights: StudyInsights
        let delayExperiment: ChoiceDelayExperiment
        let plannedDay: Date?
        let comparisonDay: StudyDay?
        let needsPlan: Bool
        let reasons: [String: String]
        let reviewLoad: Double?
        let elapsed, extraElapsed: [Date: Double]
        let completed, extraCompleted: [Date: Int]
        let extraDay: Date?
        let extraRound: ExtraRound?
        let recentWords: [String]
        let normalMinutes: Int
        let overrideDay: Date?
        let overrideMinutes: Int?
        let targetDay: Date?
        let targetCount: Int?
        let phase: StudyPhase?
        let lastInteraction: Date?
        let slices: [TimeSlice]
        let step: Int
        let lastRegularStep: [String: Int]
        let presentation: Presentation?
        let nextPresentationID: UUID
        let lastSnapshot: MemorySnapshot?
        let reveal: Reveal?
        let firstPresentation: Bool
        let familiarSince: [String: Int]
        let mistakes: [String: Mistake]
    }

    private var restoredCheckpoint = false

    private static func checkpointWork<A: Sendable, B: Sendable, C: Sendable>(
        _ first: @Sendable () throws -> A, _ second: @Sendable () throws -> B, _ third: @Sendable () throws -> C
    ) throws -> (A, B, C) {
        let a = Mutex<Result<A, Error>?>(nil)
        let b = Mutex<Result<B, Error>?>(nil)
        let c = Mutex<Result<C, Error>?>(nil)
        DispatchQueue.concurrentPerform(iterations: 3) { index in
            switch index {
            case 0:
                let result = Result(catching: first)
                a.withLock { $0 = result }
            case 1:
                let result = Result(catching: second)
                b.withLock { $0 = result }
            default:
                let result = Result(catching: third)
                c.withLock { $0 = result }
            }
        }
        return try (a.withLock { try $0!.get() }, b.withLock { try $0!.get() }, c.withLock { try $0!.get() })
    }

    private static func checkpointDigest(event: Int64, segments: [Data]) -> SHA256.Digest {
        var hash = SHA256()
        withUnsafeBytes(of: event.bigEndian) { hash.update(bufferPointer: $0) }
        for segment in segments {
            withUnsafeBytes(of: UInt64(segment.count).bigEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: segment)
        }
        return hash.finalize()
    }

    // Small sessions don't save even one SQLite page. The digest covers the
    // stored bytes and is checked before decompressing this local-only cache.
    private static func checkpointSegment<T: Encodable>(_ value: T) throws -> Data {
        let data = try JSONEncoder().encode(value)
        guard data.count >= 32_768 else { return data }
        return try (data as NSData).compressed(using: .lz4) as Data
    }

    private static func readCheckpoint<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let json = try data.first == 123 ? data : (data as NSData).decompressed(using: .lz4) as Data
        return try JSONDecoder().decode(type, from: json)
    }

    private func invalidateCheckpoint(_ db: OpaquePointer) throws {
        try check(sqlite3_exec(db, "DELETE FROM study_checkpoint", nil, nil, nil), expected: SQLITE_OK, database: db)
    }

    private func makeCheckpoint(calendar: Calendar, comparingReplay: Bool = false) -> Checkpoint {
        var batches = [AdditionBatchID: [String: Int]]()
        for (id, membership) in additions {
            batches[membership.batch, default: [:]][id] = membership.sequence
        }
        let resolvedScopes = Dictionary(uniqueKeysWithValues: exams.map { ($0.id, $0.items) })
        let originalScopes = savedExamScopes.filter { resolvedScopes[$0.key] != $0.value }
        var savedBatches = batches.map { SavedBatch(id: $0.key, sequences: $0.value) }
        var savedPresentation = presentation
        if comparingReplay {
            savedBatches.sort { ($0.sequences.values.min() ?? 0) < ($1.sequences.values.min() ?? 0) }
            // Replay has already resolved the inherited snapshot on the prompt.
            if savedPresentation?.inheritsSnapshot == true { savedPresentation?.inheritsSnapshot = nil }
        }
        let state = CheckpointState(revision: 11, zone: calendar.timeZone.identifier, retryGap: policy.retryGapWords,
                   queue: queue.map(\.id), index: index,
                   activeEnrollment: enrolledWords.map(\.id), additions: savedBatches,
                   additionSequence: additionSequence,
                   examEnrollmentIDs: examEnrollmentIDs,
                   excludedAnswers: Set(answers.suffix(2).map(\.presentationID).filter(excludedAnswers.contains)),
                   seenCorrections: seenCorrections,
                   pendingCorrections: pendingCorrections, hasLookupHistory: hasLookupHistory,
                   retries: retries, priority: priority, nextPriority: nextPriority,
                   recent: recent.map(\.id), lastOpened: lastOpened, answerCount: answerCount,
                   answers: Array(answers.suffix(2)), feedback: feedback != nil, paused: paused,
                   exams: exams, originalExamScopes: originalScopes, insights: insights, delayExperiment: delayExperiment,
                   plannedDay: plannedDay, comparisonDay: comparisonDay, needsPlan: needsPlan,
                   reasons: reasons, reviewLoad: reviewLoad, elapsed: elapsed, extraElapsed: extraElapsed,
                   completed: completed, extraCompleted: extraCompleted, extraDay: extraDay, extraRound: extraRound,
                   recentWords: recentWords,
                   normalMinutes: normalMinutes, overrideDay: override?.day, overrideMinutes: override?.minutes,
                   targetDay: target?.day, targetCount: target?.count, phase: phase, lastInteraction: lastInteraction,
                   slices: slices, step: step, lastRegularStep: lastRegularStep, presentation: savedPresentation,
                   nextPresentationID: nextPresentationID,
                   lastSnapshot: lastSnapshot, reveal: revealInfo, firstPresentation: firstPresentation,
                   familiarSince: familiarSince, mistakes: mistakes)
        return Checkpoint(core: state, memory: memory, durations: durations)
    }

    private func restoreCheckpoint(_ db: OpaquePointer, calendar: Calendar, boundary: Int64) throws -> Int64 {
        try withStatement(db, sql: """
            SELECT c.event, c.state, m.state, d.state, c.digest FROM study_checkpoint c
            LEFT JOIN study_checkpoint m ON m.id = 2 AND m.event = c.event
            LEFT JOIN study_checkpoint d ON d.id = 3 AND d.event = c.event
            WHERE c.id = 1
            """) { statement in
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return 0 }
            try check(code, expected: SQLITE_ROW, database: db)
            let event = sqlite3_column_int64(statement, 0)
            func data(_ index: Int32) -> Data? {
                sqlite3_column_blob(statement, index).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, index))) }
            }
            guard event >= boundary, let core = data(1), let digest = data(4) else { return 0 }
            guard let memoryData = data(2), let durationData = data(3),
               Self.checkpointDigest(event: event, segments: [core, memoryData, durationData]) == digest,
               let (saved, memory, durations) = try? Self.checkpointWork(
                { try Self.readCheckpoint(CheckpointState.self, from: core) },
                { try MemoryModel.restored(from: memoryData) },
                { try DurationModel.restored(from: durationData) }
               ),
                saved.revision == 11, saved.zone == calendar.timeZone.identifier,
                saved.retryGap == policy.retryGapWords else { return 0 }
            enroll(saved.activeEnrollment)
            for batch in saved.additions {
                for (id, sequence) in batch.sequences {
                    additions[id] = AdditionMembership(batch: batch.id, sequence: sequence)
                }
            }
            additionSequence = saved.additionSequence
            examEnrollmentIDs = saved.examEnrollmentIDs
            excludedAnswers = saved.excludedAnswers
            seenCorrections = saved.seenCorrections
            pendingCorrections = saved.pendingCorrections
            hasLookupHistory = saved.hasLookupHistory
            queue = saved.queue.compactMap { entries[$0] }
            index = saved.index
            retries = saved.retries
            priority = saved.priority
            nextPriority = saved.nextPriority
            recent = saved.recent.compactMap { entries[$0] }
            lastOpened = saved.lastOpened
            answers = saved.answers
            archivedAnswers = saved.answerCount - answers.count
            feedback = saved.feedback ? answers.last : nil
            paused = saved.paused
            self.memory = memory
            self.durations = durations
            delayExperiment = saved.delayExperiment
            exams = saved.exams
            savedExamScopes = Dictionary(uniqueKeysWithValues: exams.map { ($0.id, $0.items) })
            savedExamScopes.merge(saved.originalExamScopes) { _, original in original }
            insights = saved.insights
            plannedDay = saved.plannedDay
            comparisonDay = saved.comparisonDay
            needsPlan = saved.needsPlan
            reasons = saved.reasons
            reviewLoad = saved.reviewLoad
            elapsed = saved.elapsed
            extraElapsed = saved.extraElapsed
            completed = saved.completed
            extraCompleted = saved.extraCompleted
            extraDay = saved.extraDay
            extraRound = saved.extraRound
            recentWords = saved.recentWords
            normalMinutes = saved.normalMinutes
            if let day = saved.overrideDay, let minutes = saved.overrideMinutes { override = (day, minutes) }
            if let day = saved.targetDay, let count = saved.targetCount { target = (day, count) }
            phase = saved.phase
            lastInteraction = saved.lastInteraction
            slices = saved.slices
            step = saved.step
            lastRegularStep = saved.lastRegularStep
            presentation = saved.presentation
            nextPresentationID = saved.nextPresentationID
            lastSnapshot = saved.lastSnapshot
            revealInfo = saved.reveal
            firstPresentation = saved.firstPresentation
            familiarSince = saved.familiarSince
            mistakes = saved.mistakes
            restoredCheckpoint = true
            return event
        }
    }

    enum BudgetEdit: Sendable {
        case normal(Int), today(Int?)
    }

    private init(catalog: Catalog, entries: [String: StudyWord], file: SQLiteFile, policy: PracticePolicy, build: String,
                 plan: DailyPlan, date: Date) {
        self.catalog = catalog
        self.entries = entries
        self.build = build
        self.file = file
        self.policy = policy
        self.plan = plan
        followsSystemCalendar = false
        now = { date }
    }

    // Copy-on-write collections make taking a consistent planning snapshot independent of catalog size.
    private func planningSnapshot(at date: Date) -> sending StudySession {
        let copy = StudySession(catalog: catalog, entries: entries, file: Self.database(at: file.fileURL), policy: policy, build: build,
                                plan: plan, date: date)
        copy.optionCandidates = optionCandidates
        copy.enrolled = enrolled
        copy.enrolledWords = enrolledWords
        copy.queue = queue
        copy.index = index
        copy.retries = retries
        copy.priority = priority
        copy.nextPriority = nextPriority
        copy.paused = paused
        copy.memory = memory
        copy.durations = durations
        copy.delayExperiment = delayExperiment
        copy.exams = exams
        copy.insights = insights
        copy.plannedDay = plannedDay
        copy.comparisonDay = comparisonDay
        copy.normalMinutes = normalMinutes
        copy.override = override
        copy.target = target
        copy.activityStart = activityStart
        copy.elapsed = elapsed
        copy.nextExtra = nextExtra
        copy.step = step
        copy.lastRegularStep = lastRegularStep
        copy.newWordCosts = newWordCosts
        copy.presentation = presentation
        copy.nextPresentationID = nextPresentationID
        copy.extraRound = extraRound
        copy.feedback = feedback
        copy.familiarSince = familiarSince
        copy.mistakes = mistakes
        return copy
    }

    private typealias BudgetRevision = (event: StudyEvent, schedule: Schedule?)

    private func budgetRevision(_ edit: BudgetEdit) throws -> BudgetRevision? {
        let date = now()
        let day = plan.day(containing: date)
        let saved = plan.savedDay(day)
        let minutes: Int
        let event: (Int?) -> StudyEvent
        switch edit {
        case .normal(let value):
            guard value > 0, value != normalMinutes else { return nil }
            minutes = todayMinutes ?? value
            event = { .budget(minutes: value, day: saved, target: $0) }
        case .today(let value):
            guard value != todayMinutes, value.map({ $0 > 0 }) ?? true else { return nil }
            minutes = value ?? normalMinutes
            event = { .todayBudget(minutes: value, day: saved, target: $0) }
        }
        if minutes == dailyMinutes {
            return (event(todayTarget), nil)
        } else if plannedDay == day, !enrolledWords.isEmpty {
            return (event(nil), try schedule(at: date, minutes: minutes))
        } else {
            return (event(plannedCount(minutes: minutes, words: queue, starting: index, at: date)), nil)
        }
    }

    func setDailyMinutes(_ value: Int) throws { try commit(budgetRevision(.normal(value))) }
    func setTodayMinutes(_ value: Int?) throws { try commit(budgetRevision(.today(value))) }

    private func commit(_ change: BudgetRevision?) throws {
        if let change { try record(change.event, revision: change.schedule) }
    }

    @concurrent
    private static func compute(_ edit: BudgetEdit, on snapshot: sending StudySession) async throws -> BudgetRevision? {
        try snapshot.budgetRevision(edit)
    }

    @MainActor
    func updateBudget(_ edit: BudgetEdit) async throws {
        while true {
            let version = generation
            let date = now()
            let change = try await Self.compute(edit, on: planningSnapshot(at: date))
            // A lookup, exam edit or change of day during calculation invalidates that ranking.
            guard generation == version, plan.day(containing: date) == today else { continue }
            try commit(change)
            return
        }
    }

    func planningPolicy(at date: Date) -> PracticePolicy {
        policy.choiceDelaySeconds == 3 ? policy.withDelay(delayExperiment.preferred(at: date)) : policy
    }

    func estimate(_ exercise: Exercise, first: Bool, delay: Int? = nil) -> DurationEstimate {
        durations.predict(exercise, first: first, detail: exercise.mode == .card ? cardHistory.detail(exercise.entry, first: first) : .standard,
                          delay: delay ?? planningPolicy(at: now()).choiceDelaySeconds, feedbackMS: policy.correctFeedbackMilliseconds)
    }

    struct ForecastQueue: Sendable {
        let remaining: ArraySlice<StudyWord>?
        let needsReorder: Bool
        let load: Double?
        let remainingCount: Int
        let shown: Presentation?
        let submittedOrExtra: String?
        let unrevealedExtraCard: Bool
        let elapsed: Double
        let revealed: Bool
        let retries: [String: Exercise.Direction]
        let priority: [String: Exercise.Direction]
        let nextPriority: [String: Exercise.Direction]
        let cardHistory: CardHistory
        let recentWords: [String]
    }

    func forecastQueue(at date: Date) -> ForecastQueue {
        let day = plan.day(containing: date)
        let skip = feedback != nil || presentation?.extra == true
        // Submission updates memory immediately; advance records the completion later.
        let submitted = submissionDay == day && presentation?.extra != true
        let count = extraDay == day ? 0 : todayTarget - completed[day, default: 0] - (submitted ? 1 : 0)
        let currentPlan = plannedDay == day || (plannedDay == nil && !needsPlan && (index > 0 || presentation != nil))
        let separateExtra = usesSeparateExtraQueue(presentation)
        let elapsed = separateExtra ? 0 : slices.reduce(0) { $0 + $1.seconds } + activeSeconds(on: day, until: date)
        var shown = skip ? nil : presentation
        if let pending = shown, pending.exercise.mode != .card {
            shown?.reviewGap = reviewGap(for: pending)
        }
        return ForecastQueue(remaining: currentPlan ? queue.dropFirst(index + (skip && !separateExtra ? 1 : 0)) : nil,
                             needsReorder: needsPlan && plannedDay == day,
                             load: reviewLoad, remainingCount: count, shown: shown,
                              submittedOrExtra: skip && !separateExtra ? presentation?.exercise.entry.id : nil,
                             unrevealedExtraCard: !separateExtra && presentation?.extra == true &&
                                 presentation?.exercise.mode == .card && !revealed,
                             elapsed: elapsed, revealed: revealed, retries: retries.mapValues(\.direction), priority: priority,
                             nextPriority: nextPriority, cardHistory: cardHistory, recentWords: recentWords)
    }

    private func exercise(_ entry: StudyWord, step: Int, at date: Date, diagnostics: Set<String>,
                          pending: Bool = true, planner: LearningPlanner? = nil) -> Exercise {
        if pending, let direction = retries[entry.id]?.direction ?? priority[entry.id] ?? nextPriority[entry.id] {
            return Exercise(entry: entry, mode: .card, direction: direction, options: [])
        }
        return (planner ?? practicePlanner(at: date)).exercise(entry: entry, catalog: catalog, step: step, policy: policy, paused: paused,
                                memory: memory, at: date, diagnostic: diagnostics.contains(entry.id))
    }

    // Freeze the projected mix for this budget. Short queues cycle with new steps,
    // but only the first encounter can incur the cost of first teaching.
    private func plannedCount(minutes: Int, words: [StudyWord], starting start: Int = 0, at date: Date,
                              planner: LearningPlanner? = nil) -> Int {
        guard !words.isEmpty else { return 0 }
        let diagnostics = diagnosticIDs
        let delay = planningPolicy(at: date).choiceDelaySeconds
        let regularPresentation = usesSeparateExtraQueue(presentation) ? nil : presentation
        let skipCurrent = regularPresentation?.extra == true ||
            (regularPresentation != nil && submissionDay.map { $0 != plan.day(containing: date) } == true)
        var remaining = Double(minutes) * 60
        var count = 0
        var seen = Set<String>()
        while remaining > 0 {
            let offset = count + (skipCurrent ? 1 : 0)
            let word = words[(start + offset) % words.count]
            let unique = seen.insert(word.id).inserted
            let cost: Double
            if offset == 0, let shown = regularPresentation, let duration = shown.duration {
                cost = duration.seconds
            } else {
                let position = step + offset - (regularPresentation == nil ? 0 : 1)
                let question = exercise(word, step: position, at: date, diagnostics: diagnostics, pending: unique, planner: planner)
                cost = estimate(question, first: unique && lastRegularStep[word.id] == nil, delay: delay).seconds
            }
            guard plan.canBegin(remainingSeconds: remaining, estimatedSeconds: cost) else { break }
            remaining -= cost
            count += 1
        }
        return count
    }

    func startActivity() throws {
        guard activityStart == nil else { return }
        try prepareToday()
        if let presentation, phase == .reading || phase == .example || feedback != nil {
            try record(.resumedAnswer(presentation.id, now()))
        }
        try file.beginPractice()
        activityStart = now()
    }

    func stopActivity() throws {
        defer { file.endPractice() }
        guard activityStart != nil else { return }
        try record(nil)
        activityStart = nil
        if packingHistory && step - lastCompaction >= 32 {
            try file.withDatabase { try compact($0) }
            lastCompaction = step
        }
    }

    private func compact(_ db: OpaquePointer) throws {
        try StudyHistory.compact(db, keeping: Set(answers.suffix(2).map(\.presentationID)), snapshot: lastSnapshot, step: step)
    }

    func refreshTimeZone() {
        guard followsSystemCalendar else { return }
        let current = Calendar.current
        let old = plan
        guard current.timeZone != old.calendar.timeZone else { return }
        let updated = DailyPlan(calendar: current)
        // Re-key the same local dates. Exposure and activity timestamps are absolute instants.
        func local(_ date: Date) -> Date { updated.localStart(old.savedDay(date)) }
        func move<T: AdditiveArithmetic>(_ values: [Date: T]) -> [Date: T] {
            Dictionary(values.map { (local($0.key), $0.value) }, uniquingKeysWith: +)
        }
        completed = move(completed)
        extraCompleted = move(extraCompleted)
        elapsed = move(elapsed)
        extraElapsed = move(extraElapsed)
        plannedDay = plannedDay.map(local)
        extraDay = extraDay.map(local)
        override = override.map { (local($0.day), $0.minutes) }
        target = target.map { (local($0.day), $0.count) }
        insights.rebaseDays(local)
        plan = updated
        generation += 1
    }

    func prepareToday(extraPractice: Bool = false) throws {
        refreshTimeZone()
        let date = now()
        let day = plan.day(containing: date)
        if let presentation, feedback == nil,
           !enrolled.contains(presentation.exercise.entry.id) || date.timeIntervalSince(lastInteraction ?? presentation.date) > 72 * 3600 {
            try record(.expired(presentation.id, date))
        }
        guard day != plannedDay || needsPlan || target?.day != day else { return }
        if !needsPlan && (plannedDay == day || (plannedDay == nil && (index > 0 || presentation != nil))) {
            try record(.planned(day: plan.savedDay(day), order: nil, target: todayTarget))
        } else {
            try record(nil, revision: schedule(at: date, extraPractice: extraPractice))
        }
    }

    func prepareNext(extraPractice: Bool = false) throws {
        try prepareToday(extraPractice: extraPractice && extraRound == nil)
        guard presentation == nil else { return }
        nextExtra = extraPractice
        if extraPractice, extraRound != nil { return }
        if !queue.indices.contains(index), !enrolledWords.isEmpty, extraPractice || !todayFinished {
            try record(nil, revision: schedule(at: now(), continuing: true))
        }
        stoppedForToday = !extraPractice && todayFinished
    }

    var canStartExtraPractice: Bool { enrolledWords.contains { lastRegularStep[$0.id] != nil } }

    @discardableResult
    func startExtraPractice() throws -> Bool {
        try prepareToday()
        guard todayFinished, presentation == nil else { return false }
        let words = enrolledWords.filter { lastRegularStep[$0.id] != nil }
        guard !words.isEmpty else { return false }
        let date = now()
        let day = plan.day(containing: date)
        let diagnostics = diagnosticIDs
        let costs = PlanningCosts(words: words, minimum: durations.minimumSeconds) { [self] offset, word in
            estimate(exercise(word, step: step + offset, at: date, diagnostics: diagnostics), first: false).seconds
        }
        let decisions = practicePlanner(at: date).decisions(words: words, memory: memory, exams: exams, diagnostics: diagnostics,
                                          seen: lastRegularStep.mapValues { step - $0 }, at: date,
                                          budget: Self.extraRoundSeconds, estimates: costs)
        try record(.extraRound(plan.savedDay(day), remaining: decisions.map(\.id), elapsed: extraElapsed[day, default: 0]))
        return true
    }

    private func usesSeparateExtraQueue(_ shown: Presentation?) -> Bool {
        guard let shown, shown.extra == true, let saved = shown.day, let extraRound else { return false }
        return saved == extraRound.day
    }

    private func extraCandidate(in round: ExtraRound) -> StudyWord? {
        let date = now()
        let day = plan.day(containing: date)
        guard day == plan.localStart(round.day),
              let id = round.remaining.first(where: enrolled.contains), let word = entries[id] else { return nil }
        let question = exercise(word, step: step, at: date, diagnostics: diagnosticIDs)
        let spent = extraElapsed[day, default: 0] - round.elapsed + activeSeconds(on: day, until: date)
        return plan.canBegin(remainingSeconds: Self.extraRoundSeconds - spent,
                             estimatedSeconds: estimate(question, first: false).seconds) ? word : nil
    }

    // The preferred delay can expire between consecutive budget edits.
    private typealias NewWordCosts = (delay: Int, seconds: [String: Double])
    @ObservationIgnored private var newWordCosts: NewWordCosts?

    private struct Schedule {
        let event: StudyEvent
        let queue: [StudyWord]
        let reasons: [String: String]
        let ranking: Data
        let hasLookup: Bool
        let newWordCosts: NewWordCosts
    }

    private func schedule(at date: Date, continuing: Bool = false, extraPractice: Bool = false,
                          minutes: Int? = nil) throws -> Schedule {
        let day = plan.day(containing: date)
        let keepProgress = minutes != nil || (needsPlan && plannedDay == day)
        let diagnostics = diagnosticIDs
        let seen = lastRegularStep.mapValues { step - $0 }
        let budget = max(0, Double(minutes ?? dailyMinutes) * 60 - spentSeconds)
        let history = cardHistory
        let policy = planningPolicy(at: date)
        let planner = practicePlanner(at: date)
        var reusable = newWordCosts.flatMap { $0.delay == policy.choiceDelaySeconds ? $0.seconds : nil } ?? [:]
        let costs = PlanningCosts(words: enrolledWords, minimum: durations.minimumSeconds) {
            [step, lastRegularStep, planner, catalog, policy, paused, memory, durations, retries, priority, nextPriority] offset, word in
            let first = lastRegularStep[word.id] == nil
            if let value = reusable[word.id] { return value }
            if let direction = retries[word.id]?.direction ?? priority[word.id] ?? nextPriority[word.id] {
                let card = Exercise(entry: word, mode: .card, direction: direction, options: [])
                return durations.predict(card, first: first, detail: history.detail(word, first: first),
                    delay: policy.choiceDelaySeconds, feedbackMS: policy.correctFeedbackMilliseconds).seconds
            }
            let seconds = planner.estimatedSeconds(entry: word, catalog: catalog, step: step + offset,
                policy: policy, paused: paused, memory: memory, at: date, diagnostic: diagnostics.contains(word.id),
                durations: durations, first: first, cardDetail: history.detail(word, first: first))
            if first && memory.lastExposure(word.id) == nil && !diagnostics.contains(word.id) {
                reusable[word.id] = seconds
            }
            return seconds
        }
        let decisions = planner.decisions(words: enrolledWords, memory: memory, exams: exams, diagnostics: diagnostics,
                                          seen: seen, at: date, budget: budget, estimates: costs)
        let comparison: RetentionPlan?
        if !continuing, !extraPractice, comparisonDay.map(plan.localStart) != day, !enrolledWords.isEmpty {
            comparison = RetentionPlan.make(words: enrolledWords, memory: memory, exams: exams, diagnostics: diagnostics,
                                            seen: seen, at: date, budget: budget, estimates: costs)
        } else {
            comparison = nil
        }
        var order: [String]
        let open = presentation.flatMap { shown -> String? in
            let id = shown.exercise.entry.id
            return enrolled.contains(id) && !usesSeparateExtraQueue(shown) ? id : nil
        }
        if keepProgress {
            order = queue.map(\.id)
            plan.reorder(&order, startingAt: pendingStart,
                         fixed: Set(retries.keys).union(priority.keys), decisions: decisions)
        } else {
            let pending = Set(priority.keys).union(nextPriority.keys).union(retries.keys)
            order = plan.scheduledOrder(words: enrolledWords, decisions: decisions, pending: pending,
                                        presented: open,
                                        continuing: continuing,
                                        recentWords: recentWords)
        }
        let ranked = order.compactMap { entries[$0] }
        let count = minutes == nil && plannedDay == day && target?.day == day ? todayTarget :
            plannedCount(minutes: minutes ?? dailyMinutes, words: ranked,
                         starting: keepProgress ? index : 0, at: date)
        let reasons = Dictionary(uniqueKeysWithValues: decisions.map { ($0.id, $0.reason) })
        let ranking = PlanOrder(ids: order, reasons: reasons)
        let event = StudyEvent.planned(day: plan.savedDay(day), order: nil, target: count, load: decisions.first?.load,
                                       comparison: comparison, keepProgress: keepProgress, open: keepProgress ? nil : open)
        return Schedule(event: event, queue: ranked, reasons: reasons, ranking: try ranking.encoded(),
                        hasLookup: reasons.values.contains { $0.contains("查詢") },
                        newWordCosts: (policy.choiceDelaySeconds, reusable))
    }

    private(set) var hasLookupHistory = false

    func clearingLookupHistory() throws -> StudySession {
        guard !file.retired else { throw CocoaError(.fileNoSuchFile) }
        // Deletion and replay share the same transaction. Only retire the live
        // session once the replacement is ready and SQLite has committed.
        let replacement = try StudySession(catalog: catalog, url: file.fileURL, policy: policy,
                                           calendar: followsSystemCalendar ? nil : plan.calendar, populate: removeLookups, build: build, now: now)
        file.retired = true
        return replacement
    }

    private func removeLookups(_ db: OpaquePointer) throws {
        try check(sqlite3_exec(db, """
            PRAGMA secure_delete = ON;
            DELETE FROM study_checkpoint;
            DELETE FROM repeat_exposure;
            """, nil, nil, nil), expected: SQLITE_OK, database: db)
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        var changes: [(Int64, Data)] = []
        var rankings = [(Int64, Data)]()
        try withStatement(db, sql: "SELECT id, ranking FROM current_plan") { statement in
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { break }
                try check(result, expected: SQLITE_ROW, database: db)
                guard let bytes = sqlite3_column_blob(statement, 1) else { throw CocoaError(.fileReadCorruptFile) }
                var order = try PlanOrder.decode(Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1))))
                order.reasons = order.reasons.mapValues { $0.contains("查詢") ? "一般複習" : $0 }
                rankings.append((sqlite3_column_int64(statement, 0), try order.encoded()))
            }
        }
        // Preserve a break in an unfinished trial without keeping the lookup or its date.
        var interrupted = Set<String>()
        var history = try StudyHistory(senses: StudyHistory.readSenses(db))
        try withStatement(db, sql: "SELECT id, data FROM events ORDER BY id DESC") { statement in
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { break }
                try check(code, expected: SQLITE_ROW, database: db)
                guard let bytes = sqlite3_column_blob(statement, 1) else { throw CocoaError(.fileReadCorruptFile) }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
                var events = try StudyHistory.decode(data, senses: history.senses, decoder: decoder)
                var changed = false
                for i in events.indices.reversed() {
                    if let updated = removingLookupDetails(from: events[i], interrupted: &interrupted) {
                        events[i] = updated
                        changed = true
                    }
                }
                if changed {
                    let updated = try StudyHistory.packed(data) ? history.encode(events) : encoder.encode(events[0])
                    changes.append((sqlite3_column_int64(statement, 0), updated))
                }
            }
        }
        try check(sqlite3_exec(db, "DELETE FROM events WHERE expires IS NOT NULL", nil, nil, nil),
                  expected: SQLITE_OK, database: db)
        for (sql, rows) in [("UPDATE current_plan SET ranking = ? WHERE id = ?", rankings),
                            ("UPDATE events SET data = ? WHERE id = ?", changes)] {
            try withStatement(db, sql: sql) { statement in
                for (id, data) in rows {
                    try data.withUnsafeBytes { bytes in
                        defer { sqlite3_clear_bindings(statement) }
                        try check(sqlite3_bind_blob(statement, 1, bytes.baseAddress, Int32(bytes.count), nil),
                                  expected: SQLITE_OK, database: db)
                        try check(sqlite3_bind_int64(statement, 2, id), expected: SQLITE_OK, database: db)
                        try check(sqlite3_step(statement), expected: SQLITE_DONE, database: db)
                        try check(sqlite3_reset(statement), expected: SQLITE_OK, database: db)
                    }
                }
            }
        }
    }

    private func removingLookupDetails(from event: StudyEvent, interrupted: inout Set<String>) -> StudyEvent? {
        switch event {
        case .opened(let id, _, let displaying, _):
            interrupted.insert(catalog.currentID(id))
            interrupted.formUnion(displaying.map(catalog.currentID))
            return nil
        case .exposed(let ids, _):
            interrupted.formUnion(ids.map(catalog.currentID))
            return nil
        case .shown(var shown):
            let closed = interrupted.remove(catalog.currentID(shown.exercise.entry.id)) != nil && shown.delayExperimentVersion != nil
            let pending = shown.id == presentation?.id && feedback == nil && shown.exercise.mode != .card
            guard closed || pending || shown.reason?.contains("查詢") == true else { return nil }
            if closed { shown.delayObservationClosed = true }
            if shown.reason?.contains("查詢") == true {
                shown.reason = "一般複習" + (shown.choiceUnavailable ? Presentation.fallbackReason : "")
            }
            if pending, let presentation { shown.reviewGap = reviewGap(for: presentation) }
            return .shown(shown)
        case .planned(let day, let order, let target, let reasons, let load, let comparison, let keep, let open):
            let retained = reasons?.filter { !$0.value.contains("查詢") }
            guard retained?.count != reasons?.count else { return nil }
            return .planned(day: day, order: order, target: target, reasons: retained,
                             load: load, comparison: comparison, keepProgress: keep, open: open)
        default: return nil
        }
    }

    private func reviewGap(for shown: Presentation) -> ReviewGap? {
        let exercise = shown.exercise
        let exposure = memory.lastExposure(exercise.entry.id)
        if let exposure, exposure >= shown.date { return .revealed }
        return shown.reviewGap ?? exposure.map { ReviewGap(shown: shown.date, exposure: $0) }
    }

    private func moveToRecent(_ id: String) {
        guard let word = entries[id] else { return }
        recent.removeAll { $0.id == id }
        recent.insert(word, at: 0)
    }

    func open(_ entry: StudyWord, at time: Date? = nil) throws {
        let date = time ?? now()
        // The page shows all its senses, but the navigation target alone counts as a lookup.
        let otherSenses = catalog.dictionary[entry.id]?.senses.map(\.id).filter { $0 != entry.id } ?? []
        if let last = lastOpened[entry.id], (0..<60).contains(date.timeIntervalSince(last)) {
            try file.withDatabase { db in
                try withStatement(db, sql: """
                    INSERT INTO repeat_exposure (word, latest) VALUES (?, ?)
                    ON CONFLICT(word) DO UPDATE SET latest = max(latest, excluded.latest)
                    """) { statement in
                    try entry.id.withCString { word in
                        defer { sqlite3_clear_bindings(statement) }
                        try check(sqlite3_bind_text(statement, 1, word, -1, nil), expected: SQLITE_OK, database: db)
                        try check(sqlite3_bind_double(statement, 2, date.timeIntervalSince1970), expected: SQLITE_OK, database: db)
                        try check(sqlite3_step(statement), expected: SQLITE_DONE, database: db)
                    }
                }
                if !otherSenses.isEmpty { try Self.insert(.exposed(otherSenses, date), into: db) }
            }
            for id in otherSenses { rememberExposure(id, at: date) }
            rememberExposure(entry.id, at: date)
            moveToRecent(entry.id)
            newWordCosts = nil
            generation += 1
            return
        }
        try record(.opened(entry.id, date, displaying: otherSenses, enrolled: enrolled.contains(entry.id)))
    }

    var additionIDs: Set<String> { Set(additions.keys) }

    func isPersonallyAdded(_ id: String) -> Bool { additions[id] != nil }

    var additionBatches: [AdditionBatch] {
        let members = additions.compactMap { id, membership in
            entries[id].map { (word: $0, membership: membership) }
        }
        let groups = Dictionary(grouping: members) { $0.membership.batch }
        return groups.map { batch, members in
            let ordered = members.sorted { $0.membership.sequence < $1.membership.sequence }
            return (AdditionBatch(id: batch, words: ordered.map(\.word)), ordered.last?.membership.sequence ?? 0)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    private func calendarDayLabel(_ date: Date) -> Date {
        let midnight = plan.calendar.startOfDay(for: date)
        return midnight.addingTimeInterval(Double(plan.calendar.timeZone.secondsFromGMT(for: midnight)))
    }

    func addFromDictionary(_ word: StudyWord) throws {
        refreshTimeZone()
        try add([word], batch: .dictionary(calendarDayLabel(now())))
    }

    func add(_ words: [StudyWord]) throws {
        refreshTimeZone()
        try add(words, batch: .submission(UUID(), day: calendarDayLabel(now())))
    }

    private func add(_ words: [StudyWord], batch: AdditionBatchID) throws {
        var seen = Set<String>()
        let ids = words.map(\.id).filter { !isPersonallyAdded($0) && seen.insert($0).inserted }
        guard !ids.isEmpty else { return }
        let date = now()
        let initial = enrolledWords.isEmpty ? Exercise.Candidates(catalog: catalog, enrolled: Set(ids), exams: exams,
                                                                 memory: memory, at: date) : nil
        let count = initial.map { plannedCount(minutes: dailyMinutes, words: ids.compactMap { entries[$0] }, at: date,
                                              planner: LearningPlanner(candidates: $0)) }
        try record(.added(ids, day: plan.savedDay(today), target: count, batch: batch))
        optionCandidates = initial
    }

    func removeAdditions(batch: AdditionBatchID) throws {
        try removeAdditions(additions.compactMap { $0.value.batch == batch ? $0.key : nil })
    }

    func removeAdditions(_ ids: [String]) throws {
        let selected = Set(ids).intersection(additions.keys)
        guard !selected.isEmpty else { return }
        try record(.removedAdditions(sourceIDs(selected)))
    }

    // A removal made after a merge also cancels additions logged under the original IDs.
    private func sourceIDs(_ ids: Set<String>) -> [String] {
        ids.sorted().flatMap { [$0] + catalog.predecessors(of: $0) }
    }

    // Resolve only the surviving memberships. Removing A before A+B merged must leave B.
    private func resolveEnrollment() {
        additions = Dictionary(additions.map { (catalog.currentID($0.key), $0.value) },
                               uniquingKeysWith: { $0.sequence < $1.sequence ? $0 : $1 })
        enroll(additions.sorted { $0.value.sequence < $1.value.sequence }.map(\.key))
        examEnrollmentIDs.removeAll()
        for i in exams.indices {
            var seen = Set<String>()
            exams[i].items = exams[i].items.compactMap { item in
                guard let raw = item.wordID else { return item }
                let id = catalog.currentID(raw)
                guard seen.insert(id).inserted else { return nil }
                return id == raw ? item : ExamItem(term: entries[id]?.word ?? item.term, wordID: id,
                                                  connectedByUpdate: item.connectedByUpdate)
            }
            let ids = exams[i].items.compactMap(\.wordID)
            examEnrollmentIDs.formUnion(ids)
            enroll(ids)
        }
        needsPlan = !enrolled.isEmpty
    }

    private func unenroll(_ removed: Set<String>) {
        enrolled.subtract(removed)
        enrolledWords.removeAll { removed.contains($0.id) }
        index -= queue.prefix(index).filter { removed.contains($0.id) }.count
        queue.removeAll { removed.contains($0.id) }
        for id in removed {
            retries.removeValue(forKey: id)
            priority.removeValue(forKey: id)
            nextPriority.removeValue(forKey: id)
        }
        respacePendingRetries()
        activeExams = nil
        if enrolledWords.isEmpty { target = nil }
    }

    func enroll(_ ids: [String]) {
        for id in ids {
            guard let word = entries[id], enrolled.insert(id).inserted else { continue }
            enrolledWords.append(word)
            queue.append(word)
        }
    }

    private func scope(for id: String, at date: Date) -> (count: Int, daysLeft: Int?) {
        if let activeExams, activeExams.from <= date, date < activeExams.until {
            let days = activeExams.deadlines[id].map { Int(ceil($0.timeIntervalSince(date) / 86400)) }
            return (enrolled.count + activeExams.missing, days)
        }
        var deadlines: [String: Date] = [:]
        var missing = Set<String>()
        let active = exams.filter { $0.isActive(at: date) }
        for exam in active {
            for item in exam.items {
                if let id = item.wordID, enrolled.contains(id) {
                    deadlines[id] = min(deadlines[id] ?? exam.deadline, exam.deadline)
                } else {
                    missing.insert(item.term.trimmingCharacters(in: .whitespacesAndNewlines)
                        .precomposedStringWithCanonicalMapping.lowercased())
                }
            }
        }
        activeExams = (date, active.first?.deadline ?? .distantFuture, deadlines, missing.count)
        let days = deadlines[id].map { Int(ceil($0.timeIntervalSince(date) / 86400)) }
        return (enrolled.count + missing.count, days)
    }

    private func presentationEstimate(_ exercise: Exercise, at date: Date, extra: Bool)
        -> (duration: DurationEstimate, version: Int?) {
        let experimental = policy.choiceDelaySeconds == 3 && exercise.mode == .delayed && !extra
        let delay = experimental ? delayExperiment.assigned(at: date, id: nextPresentationID)
            : planningPolicy(at: date).choiceDelaySeconds
        let duration = estimate(exercise, first: lastRegularStep[exercise.entry.id] == nil, delay: delay)
        return (duration, experimental ? ChoiceDelayExperiment.version : nil)
    }

    func present(_ entry: StudyWord, id: UUID? = nil) throws {
        guard current == entry, feedback == nil, presentation == nil else { return }
        if let id { nextPresentationID = id }
        let date = now()
        let exercise = exercise(entry, step: step, at: date, diagnostics: diagnosticIDs)
        let (duration, version) = presentationEstimate(exercise, at: date, extra: nextExtra)
        if version != nil, !plan.canBegin(remainingSeconds: remainingSeconds, estimatedSeconds: duration.seconds) {
            stoppedForToday = true
            try stopActivity()
            return
        }
        let probability = memory.status(entry.id, direction: exercise.direction, at: date).probability
        let scope = scope(for: entry.id, at: date)
        var reason = nextExtra && extraRound != nil ? "額外複習" : reasons[entry.id] ?? "加入學習"
        if pendingCorrections.contains(entry.id) {
            reason = "詞庫更正後重新確認"
        } else if retries[entry.id] != nil || priority[entry.id] != nil {
            reason = "不熟，優先補練同方向"
        }
        if exercise.mode == .card {
            let options = practicePlanner(at: date).candidates?.snapshot(memory: memory, at: date)
            let choice = Exercise.make(entry: entry, words: catalog.words, step: step, choiceCount: policy.choiceCount,
                                       paused: paused, mode: .choice, direction: exercise.direction,
                                       cache: catalog.optionCache, scope: options)
            if choice.mode == .card { reason += Presentation.fallbackReason }
        }
        let snapshot = memory.snapshot(at: date)
        let reuse = snapshot == lastSnapshot
        try record(.shown(Presentation(id: nextPresentationID, exercise: exercise, version: catalog.version, date: date,
                                       delaySeconds: duration.delay, delayExperimentVersion: version, nextPresentationID: UUID(),
                                       day: plan.savedDay(containing: date),
                                       duration: duration, probability: probability, snapshot: reuse ? nil : snapshot,
                                       inheritsSnapshot: reuse ? true : nil,
                                       reason: reason, extra: nextExtra, scopeCount: scope.count,
                                       daysLeft: scope.daysLeft, budget: Double(dailyMinutes) * 60,
                                        spacedAtPresentation: memory.hasSpacing(entry.id), load: reviewLoad, retry: isRetry)))
    }

    func reveal(_ manual: Bool, for id: UUID) throws {
        guard let presentation, presentation.id == id, !revealed,
              manual || presentation.exercise.mode == .delayed else { return }
        try record(.revealed(id, Reveal(date: now(), manual: manual)))
    }

    func cardPhase(_ phase: StudyPhase, for id: UUID) throws {
        guard let presentation, presentation.id == id, presentation.exercise.mode == .card,
              revealed, phase != self.phase, [.recall, .reading, .example].contains(phase) else { return }
        try record(.phase(id, phase, now()))
    }

    func rate(_ familiar: Bool, for id: UUID, extraPractice: Bool = false) throws {
        guard let presentation, presentation.id == id, revealed, presentation.exercise.mode == .card else { return }
        let date = now()
        let gap = policy.retryGapWords
        let fits = !usesSeparateExtraQueue(presentation) && !familiar && !isRetry && retryPosition(gap: gap) != nil
            && (extraPractice || presentation.extra == true || canRetry(presentation.exercise, gap: gap, at: date))
        try record(.rated(id, familiar: familiar, gap: fits ? gap : nil, date, day: plan.savedDay(containing: date)))
    }

    private func canRetry(_ card: Exercise, gap: Int, at date: Date) -> Bool {
        let diagnostics = diagnosticIDs
        var total = estimate(card, first: false).seconds
        var seen = Set<String>()
        for position in queue.indices.dropFirst(index + 1) {
            let word = queue[position]
            let offset = position - index
            let question = exercise(word, step: step + offset - 1, at: date, diagnostics: diagnostics)
            total += estimate(question, first: lastRegularStep[word.id] == nil).seconds
            seen.insert(word.id)
            if seen.count == gap {
                return remainingCount >= offset + 2 && plan.canBegin(remainingSeconds: remainingSeconds, estimatedSeconds: total)
            }
        }
        return false
    }

    func selectOption(_ optionID: String, for id: UUID, visibleFor: Duration) throws {
        guard visibleFor >= .milliseconds(100) else { return }
        try answer(optionID, for: id)
    }

    func answer(_ optionID: String, for id: UUID) throws {
        guard let presentation, presentation.id == id, revealed, feedback == nil,
              let option = presentation.exercise.options.first(where: { $0.id == optionID }) else { return }
        let date = now()
        let day = plan.day(containing: date)
        let question = presentation.exercise
        let gap = reviewGap(for: presentation)
        let eligible = presentation.version == catalog.version && presentation.day.map(plan.localStart) == day && date >= presentation.date
            && gap != .revealed
        // Lookup events expire separately. Only a day or more after the last unassisted
        // review in this direction can the answer measure recall of that review.
        let independent: Bool
        if case .days = gap {
            let status = memory.status(question.entry.id, direction: question.direction, at: date)
            independent = status.lastReview != nil && status.lastReview == status.lastExposure
        } else {
            independent = false
        }
        let evidence = ReviewEvidence(version: 2, day: plan.savedDay(day), presentedAt: presentation.date, scopeCount: presentation.scopeCount,
                                      eligible: eligible, reviewGap: gap, daysLeft: presentation.daysLeft,
                                      budget: presentation.budget ?? Double(dailyMinutes) * 60,
                                      spacedAtPresentation: presentation.spacedAtPresentation, load: presentation.load,
                                      independentDelayProbe: independent ? true : nil)
        try record(.recognized(id, optionID: option.id, choice: question.label(for: option), date, evidence: evidence))
    }

    func pause(_ id: UUID) throws {
        guard !excludedAnswers.contains(id), answers.last(where: { $0.presentationID == id }) != nil else { return }
        if restoredCheckpoint {
            // Suspension is retroactive. Recover every answer and exposure before filtering by question ID.
            let full = try StudySession(catalog: catalog, url: file.fileURL, policy: policy, calendar: plan.calendar, build: build, now: now)
            answers = full.answers
            excludedAnswers = full.excludedAnswers
            archivedAnswers = 0
            history = full.history
            restoredCheckpoint = false
        }
        try record(.suspended(id, now()))
    }

    func next(_ id: UUID) throws {
        guard presentation?.id == id, feedback != nil else { return }
        let date = now()
        try record(.advanced(id, date, day: plan.savedDay(containing: date)))
    }

    func restart() throws {
        if current == nil && !queue.isEmpty { try record(nil, revision: schedule(at: now())) }
    }

    private func invalidatesComparison(_ event: StudyEvent) -> Bool {
        switch event {
        case .added, .removedAdditions, .exam, .removeExam: return true
        case .budget(let minutes, _, _): return todayMinutes == nil && minutes != normalMinutes
        case .todayBudget(let minutes, _, _): return (minutes ?? normalMinutes) != dailyMinutes
        default: return false
        }
    }

    func record(_ event: StudyEvent?) throws {
        try record(event, revision: nil)
    }

    private func record(_ event: StudyEvent?, revision: Schedule?) throws {
        let end = now()
        var events: [StudyEvent] = []
        if let activityStart, end > activityStart {
            let firstDay = plan.day(containing: activityStart)
            let lastDay = plan.day(containing: min(end, activityStart.addingTimeInterval(60)))
            func append(on day: Date, until date: Date) {
                let seconds = activeSeconds(on: day, until: date)
                guard seconds > 0 else { return }
                if let presentation, let phase {
                    events.append(.slice(TimeSlice(id: presentation.id, day: plan.savedDay(day), phase: phase, seconds: seconds,
                                                   uncertain: end.timeIntervalSince(activityStart) > 60)))
                } else {
                    events.append(.activity(day: plan.savedDay(day), seconds: seconds, extra: practicingExtra))
                }
            }
            if firstDay != lastDay { append(on: firstDay, until: lastDay) }
            append(on: lastDay, until: end)
        }
        // Commit time before the transition that consumes a phase or completes the question.
        if let event {
            if let comparisonDay, invalidatesComparison(event), plan.localStart(comparisonDay) == plan.day(containing: end) {
                events.append(.cancelComparison(comparisonDay.start))
            }
            events.append(event)
            let leaving: Set<String>
            var addsScope = false
            switch event {
            case .exam(let exam):
                leaving = retiredScope(replacing: exam.id, with: exam.items)
                addsScope = exam.items.compactMap(\.wordID).contains { entries[$0] != nil }
            case .removeExam(let id):
                leaving = retiredScope(replacing: id, with: [])
            case .removedAdditions(let ids):
                leaving = enrolled.intersection(ids).subtracting(examEnrollmentIDs)
            default: leaving = []
            }
            if !leaving.isEmpty {
                events.append(.unenrolled(leaving.sorted(), end, clearsPlans: !addsScope && enrolled.isSubset(of: leaving)))
            }
        }
        if let revision { events.append(revision.event) }
        guard !events.isEmpty else { return }
        // Even an uninterrupted practice session keeps only a short raw tail.
        let pack = if case .shown = event { packingHistory && step - lastCompaction >= 128 } else { false }
        try file.withDatabase { db in
            if pack { try compact(db) }
            try file.withEventInsert(db) { statement in
                for event in events {
                    if case .suspended = event { try invalidateCheckpoint(db) }
                    let full = try eventEncoder.encode(event)
                    let delta = if case .exam(let exam) = event {
                        try StudyExamRevision.smallerEncoding(of: exam, previous: savedExamScopes[exam.id], than: full, encoder: eventEncoder)
                    } else { nil as Data? }
                    try Self.bindAndInsert(event, original: delta ?? full, statement: statement, db: db)
                }
            }
            if packingHistory, case .extraRound = event {
                try StudyHistory.preservingCheckpoint(db) { _ in
                    try StudyHistory.retireExtraRounds(db, keepingLatest: true)
                }
            } else if packingHistory, extraRound?.remaining.isEmpty == true, usesSeparateExtraQueue(presentation) {
                switch event {
                case .rated, .advanced:
                    try StudyHistory.preservingCheckpoint(db) { _ in
                        try StudyHistory.retireExtraRounds(db, keepingLatest: false)
                    }
                default: break
                }
            }
            if let revision {
                // The rank and the plan that owns it commit together; the previous tail is obsolete.
                try withStatement(db, sql: "INSERT OR REPLACE INTO current_plan VALUES (1, last_insert_rowid(), ?)") { statement in
                    try revision.ranking.withUnsafeBytes { bytes in
                        defer { sqlite3_clear_bindings(statement) }
                        try check(sqlite3_bind_blob(statement, 1, bytes.baseAddress, Int32(bytes.count), nil),
                                  expected: SQLITE_OK, database: db)
                        try check(sqlite3_step(statement), expected: SQLITE_DONE, database: db)
                    }
                }
            }
        }
        if pack { lastCompaction = step }
        events.forEach(apply)
        newWordCosts = revision?.newWordCosts
        generation += 1
        if let revision {
            queue = revision.queue
            reasons = revision.reasons
            if revision.hasLookup { hasLookupHistory = true }
            awaitingOrder = false
        }
        if activityStart != nil { activityStart = end }
    }

    static func insert(_ event: StudyEvent, original: Data? = nil, into db: OpaquePointer) throws {
        try withStatement(db, sql: SQLiteFile.insertSQL) { statement in
            try bindAndInsert(event, original: original, statement: statement, db: db)
        }
    }

    private static func bindAndInsert(_ event: StudyEvent, original: Data?, statement: OpaquePointer,
                                      db: OpaquePointer) throws {
        let data = try original ?? JSONEncoder().encode(event)
        let expiry: Double?
        switch event {
        case .edition:
            try check(sqlite3_bind_int(statement, 3, 1), expected: SQLITE_OK, database: db)
            expiry = nil
        case .extraRound:
            try check(sqlite3_bind_int(statement, 3, 2), expected: SQLITE_OK, database: db)
            expiry = nil
        case .opened(_, let date, _, _), .exposed(_, let date): expiry = date.timeIntervalSince1970 + 90 * 86400
        case .insight(let insight): expiry = insight.expires?.timeIntervalSince1970
        default: expiry = nil
        }
        if let expiry {
            try check(sqlite3_bind_double(statement, 2, expiry), expected: SQLITE_OK, database: db)
        }
        try data.withUnsafeBytes { bytes in
            defer {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
            try check(sqlite3_bind_blob(statement, 1, bytes.baseAddress, Int32(bytes.count), nil),
                      expected: SQLITE_OK, database: db)
            try check(sqlite3_step(statement), expected: SQLITE_DONE, database: db)
        }
    }

    private func retiredScope(replacing id: UUID, with items: [ExamItem]) -> Set<String> {
        let retained = exams.filter { $0.id != id }.flatMap(\.items) + items
        return examEnrollmentIDs.subtracting(retained.compactMap(\.wordID)).subtracting(additions.keys)
    }

    private func finishActivity(_ shown: Presentation, at date: Date, day: Date) {
        let submitted = submissionDay ?? day
        if shown.extra == true {
            extraCompleted[submitted, default: 0] += 1
        } else {
            completed[submitted, default: 0] += 1
            if shown.day.map(plan.localStart) == day, submitted == day, !slices.isEmpty,
               slices.allSatisfy({ !$0.uncertain && plan.localStart($0.day) == day }) {
                let seconds = slices.reduce(0) { $0 + $1.seconds }
                let comparisonStart = comparisonDay.flatMap { plan.localStart($0) == day ? $0.start : nil }
                remember(.finished(shown.exercise.entry.id, shown.exercise.direction, date, comparisonStart ?? day, seconds))
            }
        }
        if let duration = shown.duration {
            remember(.duration(duration, slices, manual: revealInfo?.manual == true, answer: feedback))
        }
        let id = catalog.currentID(shown.exercise.entry.id)
        if let feedback {
            let experimental = shown.exercise.mode == .delayed && shown.delayExperimentVersion == ChoiceDelayExperiment.version
            if shown.extra != true, experimental || shown.exercise.mode == .choice,
               feedback.evidence.eligible, shown.day.map(plan.localStart) == day, submitted == day {
                remember(.delayObservation(feedback, assigned: experimental ? shown.delaySeconds : nil,
                                           seconds: choiceSeconds(on: day)))
                if shown.delayObservationClosed == true { remember(.endDelayObservation(id)) }
            } else {
                remember(.endDelayObservation(id))
            }
        }
        policy.recordRecent(id, in: &recentWords)
    }

    private func choiceSeconds(on day: Date) -> Double? {
        var seconds = 0.0
        var chose = false
        for slice in slices where slice.phase != .feedback {
            guard !slice.uncertain, slice.seconds > 0, plan.localStart(slice.day) == day else { return nil }
            if slice.phase == .choosing { chose = true }
            seconds += slice.seconds
        }
        return chose ? seconds : nil
    }

    private func clearPresentation() {
        feedback = nil
        presentation = nil
        revealInfo = nil
        phase = nil
        slices.removeAll()
        nextExtra = false
    }

    private func retryPosition(gap: Int) -> Int? {
        var seen = Set<String>()
        for position in queue.indices.dropFirst(index + 1) {
            seen.insert(queue[position].id)
            if seen.count == gap { return position + 1 }
        }
        return nil
    }

    private func applyRating(_ exercise: Exercise, familiar: Bool, gap: Int?) {
        let word = exercise.entry
        if usesSeparateExtraQueue(presentation) {
            if !familiar && enrolled.contains(word.id) && retries[word.id] == nil && priority[word.id] == nil {
                nextPriority[word.id] = exercise.direction
            }
            return
        }
        priority.removeValue(forKey: word.id)
        let wasRetry = retries.removeValue(forKey: word.id) != nil
        guard !familiar, enrolled.contains(word.id) else { return }
        if !wasRetry, let gap {
            placeRetry(word.id, retry: Retry(direction: exercise.direction, gap: gap), after: index)
        } else {
            nextPriority[word.id] = exercise.direction
        }
    }

    private var pendingStart: Int {
        guard let presentation, !usesSeparateExtraQueue(presentation),
              enrolled.contains(presentation.exercise.entry.id) else { return index }
        return index + 1
    }

    private func placeRetry(_ id: String, retry: Retry, after original: Int) {
        // The live queue needs a displayable word even when its original
        // rating was replayed from a page containing only sense IDs.
        guard let word = entries[id] else { return }
        var seen = Set<String>()
        for position in queue.indices.dropFirst(original + 1) {
            seen.insert(queue[position].id)
            if seen.count == retry.gap {
                queue.insert(word, at: max(pendingStart, position + 1))
                retries[word.id] = retry
                return
            }
        }
        retries.removeValue(forKey: word.id)
        nextPriority[word.id] = retry.direction
    }

    private func respacePendingRetries() {
        guard !retries.isEmpty else { return }
        let start = pendingStart
        let pending = queue.dropFirst(start).filter { retries[$0.id] != nil }
        guard !pending.isEmpty else { return }
        queue[start...].removeAll { retries[$0.id] != nil }
        for word in pending {
            guard let retry = retries[word.id],
                  let original = queue.prefix(index).lastIndex(where: { $0.id == word.id }) else { continue }
            placeRetry(word.id, retry: retry, after: original)
        }
    }

    private func alignShownWord(_ id: String) {
        // Only the current plan retains its order. Earlier shows own their recorded slots.
        guard let word = entries[id], queue.dropFirst(index).first?.id != id else { return }
        if let position = queue.dropFirst(index).firstIndex(where: { $0.id == id }) {
            queue.remove(at: position)
        } else if let direction = nextPriority.removeValue(forKey: id) {
            retries[id] = Retry(direction: direction, gap: policy.retryGapWords)
        }
        queue.insert(word, at: index)
    }

    private func applyCorrections(to shown: Presentation) {
        for (index, correction) in catalog.corrections.enumerated() where correction.matches(shown) {
            seenCorrections.insert(index)
            if shown.exercise.mode != .card { excludedAnswers.insert(shown.id) }
            if correction.affectedSenseIDs.contains(shown.exercise.entry.id) {
                remember(.correction(shown.exercise.entry.id))
            }
        }
    }

    private enum Evidence {
        case correction(String)
        case exposure(String, Date, practice: Bool, afterSubmission: Bool)
        case answer(PracticeAnswer, number: Int)
        case delayObservation(PracticeAnswer, assigned: Int?, seconds: Double?)
        case endDelayObservation(String)
        indirect case duration(DurationEstimate, [TimeSlice], manual: Bool, answer: PracticeAnswer?)
        indirect case comparison(RetentionPlan, Date)
        case cancelComparison(Date)
        case finished(String, Exercise.Direction, Date, Date, Double)
    }
    private var history: [Evidence] = []
    private var replaying = true

    private func remember(_ evidence: Evidence) {
        history.append(evidence)
        if !replaying { learn(evidence) }
    }

    private func rememberExposure(_ id: String, at date: Date, practice: Bool = false) {
        // Feedback can be resumed before advance records the already submitted probe.
        remember(.exposure(id, date, practice: practice, afterSubmission: feedback?.exercise.entry.id == id))
    }

    private func rememberCorrection(_ answer: PracticeAnswer, at date: Date) {
        if !answer.correct { rememberExposure(answer.option.id, at: date, practice: true) }
    }

    private func rebuildMemory() {
        memory = MemoryModel()
        durations = DurationModel()
        delayExperiment = ChoiceDelayExperiment()
        mistakes.removeAll()
        pendingCorrections.removeAll()
        for event in history { learn(event) }
    }

    private func learn(_ event: Evidence) {
        switch event {
        case .correction(let id):
            pendingCorrections.insert(catalog.currentID(id))
        case .exposure(let original, let date, let practice, let afterSubmission):
            let id = catalog.currentID(original)
            // Repeat lookups replay after the event log, sometimes before the latest trial in wall time.
            if !afterSubmission, date >= (memory.lastExposure(id) ?? .distantPast) { delayExperiment.expose(id) }
            if practice { memory.practice(id, at: date) } else { memory.expose(id, at: date) }
        case .endDelayObservation(let id):
            delayExperiment.expose(catalog.currentID(id))
        case .delayObservation(let answer, let assigned, let seconds):
            let id = catalog.currentID(answer.exercise.entry.id)
            guard !excludedAnswers.contains(answer.presentationID) else {
                delayExperiment.expose(id)
                return
            }
            delayExperiment.observe(id: id, direction: answer.exercise.direction, at: answer.evidence.presentedAt, assigned: assigned,
                                    correct: answer.correct, choices: answer.exercise.options.count, seconds: seconds,
                                    early: answer.reveal.manual, eligible: answer.evidence.independentDelayProbe == true)
            if let exposure = memory.lastExposure(id), exposure > answer.date { delayExperiment.expose(id) }
        case .comparison(var comparison, let day):
            if !catalog.replacements.isEmpty { comparison.resolveSenses(catalog.replacements) }
            memory.beginComparison(comparison, day: day)
        case .cancelComparison(let day):
            memory.cancelComparison(on: day)
        case .finished(let id, let direction, let at, let day, let seconds):
            memory.finishActivity(catalog.currentID(id), direction: direction, at: at, day: day, seconds: seconds)
        case .duration(var estimate, let slices, let manual, let answer):
            estimate.entryID = catalog.currentID(estimate.entryID)
            let correct = answer.flatMap { answer -> Bool? in
                guard answer.evidence.eligible, !excludedAnswers.contains(answer.presentationID) else { return nil }
                return answer.correct
            }
            durations.observe(estimate, slices: slices, manual: manual, correct: correct)
        case .answer(let answer, let number):
            let id = catalog.currentID(answer.exercise.entry.id)
            let direction = answer.exercise.direction
            let active = !excludedAnswers.contains(answer.presentationID)
            if active {
                if answer.correct {
                    mistakes[id]?.consecutive = 0
                } else {
                    mistakes[id] = Mistake(last: number, consecutive: (mistakes[id]?.consecutive ?? 0) + 1)
                }
            }
            let evidence = answer.evidence
            let prior = pendingCorrections.contains(id)
                ? memory.status(id, direction: direction, at: answer.date).delayedSuccesses : nil
            var gap = evidence.reviewGap
            var spaced = evidence.spacedAtPresentation
            // The recorded gap includes lookups that may have expired, but
            // could not include practice of another predecessor.
            if id != answer.exercise.entry.id, catalog.predecessors(of: id).count > 1, let exposure = memory.lastExposure(id) {
                let shared = ReviewGap(shown: evidence.presentedAt, exposure: exposure)
                gap = min(gap ?? shared, shared)
                spaced = spaced != false && memory.hasSpacing(id)
            }
            memory.review(id, direction: direction, correct: answer.correct, at: answer.date,
                          day: evidence.day.start, eligible: active && evidence.eligible,
                          daysLeft: evidence.daysLeft, budget: evidence.budget,
                          presentedAt: evidence.presentedAt, scopeCount: evidence.scopeCount,
                          spacedAtPresentation: spaced, load: evidence.load,
                          timing: .recorded(gap), choices: answer.exercise.options.count)
            if let prior, memory.status(id, direction: direction, at: answer.date).delayedSuccesses > prior {
                pendingCorrections.remove(id)
            }
        }
    }

    private func setTarget(_ count: Int?, on day: Date) {
        if let count { target = (day, count) }
        guard let target, target.day == day else { return }
        recordOffer(target.count, on: day, available: !enrolledWords.isEmpty)
    }

    private func recordOffer(_ count: Int, on day: Date, available: Bool) {
        let minutes = override?.day == day ? override?.minutes ?? normalMinutes : normalMinutes
        insights.planned(on: day, minutes: minutes, target: count, available: available)
    }

    // Before the latest edition only observations and settings survive. One presentation
    // can be in flight; its UUID joins the response and timing without any queue position.
    private func readFact(_ event: StudyEvent) {
        switch event {
        case .edition(_, let date):
            if let shown = presentation {
                if feedback != nil { finishActivity(shown, at: date, day: plan.day(containing: date)) }
                else { remember(.endDelayObservation(shown.exercise.entry.id)) }
                clearPresentation()
            }
            lastSnapshot = nil
        case .planned(let day, _, _, _, _, let comparison, _, _):
            if let comparison {
                comparisonDay = day
                remember(.comparison(comparison, day.start))
            }
        case .cancelComparison(let day):
            remember(.cancelComparison(day))
        case .extraRound, .retiredExtraRound, .examRevision: break
        case .exam(let exam):
            savedExamScopes[exam.id] = exam.items
            applyExam(exam)
            examEnrollmentIDs = Set(exams.flatMap { $0.items.compactMap(\.wordID) })
        case .connectExamTerms(let id, let connections):
            if let index = exams.firstIndex(where: { $0.id == id }) {
                exams[index].applyConnections(connections)
                examEnrollmentIDs = Set(exams.flatMap { $0.items.compactMap(\.wordID) })
            }
        case .removeExam(let id):
            savedExamScopes.removeValue(forKey: id)
            applyExamRemoval(id)
            examEnrollmentIDs = Set(exams.flatMap { $0.items.compactMap(\.wordID) })
        case .added(let ids, _, _, let group):
            for id in ids where additions[id] == nil {
                additionSequence += 1
                additions[id] = AdditionMembership(batch: group, sequence: additionSequence)
            }
        case .removedAdditions(let ids):
            for id in ids { additions.removeValue(forKey: id) }
        case .unenrolled(let ids, let date, let clearsPlans):
            if clearsPlans ?? (additions.isEmpty && examEnrollmentIDs.isEmpty) { insights.undoPlans() }
            if let shown = presentation, ids.contains(shown.exercise.entry.id) {
                if feedback != nil { finishActivity(shown, at: date, day: plan.day(containing: date)) }
                clearPresentation()
            }
            for id in ids { remember(.endDelayObservation(id)) }
        case .insight(.dismissLookup(let id, let date)):
            hasLookupHistory = true
            applyInsight(.dismissLookup(catalog.currentID(id), date))
        case .insight(let insight): applyInsight(insight)
        case .budget(let minutes, let saved, _):
            normalMinutes = minutes
            if let saved {
                let day = plan.localStart(saved)
                if override?.day != day { extraDay = nil }
                insights.changedBudget(on: day)
            }
        case .todayBudget(let minutes, let saved, _):
            override = minutes.map { (plan.localStart(saved), $0) }
            extraDay = nil
        case .activity(let day, let seconds, let extra):
            addSeconds(seconds, on: plan.localStart(day), extra: extra)
        case .slice(let slice):
            guard presentation?.id == slice.id else { return }
            slices.append(slice)
            addSeconds(slice.seconds, on: plan.localStart(slice.day), extra: presentation?.extra == true)
        case .opened(let source, let date, let displaying, let wasEnrolled):
            let id = catalog.currentID(source)
            hasLookupHistory = true
            lastOpened[id] = date
            insights.open(id, at: date, day: plan.day(containing: date), enrolled: wasEnrolled)
            for other in displaying { rememberExposure(other, at: date) }
            rememberExposure(source, at: date)
            moveToRecent(id)
        case .exposed(let ids, let date):
            hasLookupHistory = true
            for id in ids { rememberExposure(id, at: date) }
        case .shown(let shown):
            let id = catalog.currentID(shown.exercise.entry.id)
            step += 1
            firstPresentation = lastRegularStep[id] == nil
            if !shown.retry { lastRegularStep[id] = step }
            presentation = shown
            if shown.extra == true { extraDay = shown.day.map(plan.localStart) }
            switch shown.exercise.mode {
            case .card: phase = .recall
            case .choice: phase = .choosing
            case .delayed: phase = .waiting
            }
            revealInfo = shown.exercise.mode == .choice ? Reveal(date: shown.date, manual: false) : nil
        case .resumedAnswer(let id, let date):
            guard let presentation, presentation.id == id else { return }
            rememberExposure(presentation.exercise.entry.id, at: date, practice: true)
            if let feedback { rememberCorrection(feedback, at: date) }
        case .revealed(let id, let reveal):
            guard let presentation, presentation.id == id else { return }
            revealInfo = reveal
            if reveal.manual { lastInteraction = reveal.date }
            if presentation.exercise.mode == .card {
                phase = .reading
                applyCorrections(to: presentation)
                rememberExposure(presentation.exercise.entry.id, at: reveal.date, practice: true)
            } else { phase = .choosing }
        case .phase(let id, let newPhase, let date):
            guard let presentation, presentation.id == id else { return }
            if phase == .recall && newPhase == .reading {
                rememberExposure(presentation.exercise.entry.id, at: date, practice: true)
            }
            phase = newPhase
            lastInteraction = date
        case .recognized(let id, let optionID, let choice, let date, let evidence):
            guard let presentation, presentation.id == id, let revealInfo, feedback == nil,
                  let option = presentation.exercise.options.first(where: { $0.id == optionID }) else { return }
            let answer = PracticeAnswer(presentation, reveal: revealInfo, option: option, choice: choice, date: date, evidence: evidence)
            answers.append(answer)
            applyCorrections(to: presentation)
            remember(.answer(answer, number: answerCount - 1))
            rememberCorrection(answer, at: date)
            feedback = answer
            phase = answer.correct ? .feedback : .correction
        case .suspended(let id, _):
            guard let question = answers.last(where: { $0.presentationID == id })?.exercise.questionID else { return }
            excludedAnswers.insert(id)
            paused.insert(.init(entryID: catalog.currentID(question.entryID), direction: question.direction,
                                optionIDs: Set(question.optionIDs.map(catalog.currentID))))
            if !replaying { rebuildMemory() }
        case .expired(let id, _):
            if let presentation, presentation.id == id, feedback == nil {
                remember(.endDelayObservation(presentation.exercise.entry.id))
                clearPresentation()
            }
        case .rated(let id, _, _, let date, let day), .advanced(let id, let date, let day):
            guard let presentation, presentation.id == id else { return }
            if case .rated(_, let familiar, _, _, _) = event {
                familiarSince[catalog.currentID(presentation.exercise.entry.id)] = familiar ? answerCount : nil
            }
            finishActivity(presentation, at: date, day: plan.localStart(day))
            clearPresentation()
        }
    }

    // Only actions from this edition can move the live cursor.
    private func apply(_ event: StudyEvent) {
        switch event {
        case .added, .removedAdditions, .exam, .removeExam, .opened, .exposed:
            optionCandidates = nil
        case .shown(var shown):
            if let nextID = shown.nextPresentationID { nextPresentationID = nextID }
            if shown.reason?.contains("查詢") == true { hasLookupHistory = true }
            if shown.inheritsSnapshot == true { shown.snapshot = lastSnapshot }
            lastSnapshot = shown.snapshot
            let id = shown.exercise.entry.id
            if usesSeparateExtraQueue(shown) { extraRound?.remaining.removeAll { $0 == id } }
            else { alignShownWord(id) }
            lastInteraction = shown.date
            readFact(.shown(shown))
            return
        case .rated(let id, _, _, _, _), .advanced(let id, _, _):
            guard let presentation, presentation.id == id else { return }
            if case .rated(_, let familiar, let gap, _, _) = event {
                applyRating(presentation.exercise, familiar: familiar, gap: gap)
            }
            if enrolled.contains(presentation.exercise.entry.id) && !usesSeparateExtraQueue(presentation) { index += 1 }
        default: break
        }
        readFact(event)
        switch event {
        case .exam(let exam):
            if enrolledWords.isEmpty { target = nil }
            enroll(exam.items.compactMap(\.wordID))
            activeExams = nil
            needsPlan = true
        case .removeExam:
            activeExams = nil
            needsPlan = true
        case .extraRound(let day, let remaining, let elapsed):
            extraRound = ExtraRound(day: day, remaining: remaining, elapsed: elapsed, total: remaining.count)
        case .retiredExtraRound(let day, let elapsed):
            extraRound = ExtraRound(day: day, remaining: [], elapsed: elapsed, total: nil)
        case .budget(_, let saved?, let count?), .todayBudget(_, let saved, let count?):
            setTarget(count, on: plan.localStart(saved))
        case .added(let ids, let day, let count, _):
            if enrolledWords.isEmpty, plannedDay != nil { needsPlan = true }
            enroll(ids)
            setTarget(count, on: plan.localStart(day))
        case .removedAdditions: needsPlan = true
        case .unenrolled(let ids, _, _): unenroll(Set(ids))
        case .planned(let saved, let order, let count, let reasons, let load, _, let keep, let open):
            let day = plan.localStart(saved)
            if reasons?.values.contains(where: { $0.contains("查詢") }) == true { hasLookupHistory = true }
            plannedDay = day
            needsPlan = false
            stoppedForToday = false
            setTarget(count, on: day)
            if let order {
                self.reasons = reasons ?? [:]
                queue = order.compactMap { entries[$0] }
                awaitingOrder = false
            } else if keep != nil {
                awaitingOrder = true
                if keep == false { queue = enrolledWords }
            } else { return }
            reviewLoad = load
            if keep == true { return }
            priority.merge(nextPriority) { _, new in new }
            priority.merge(retries.mapValues(\.direction)) { _, new in new }
            nextPriority.removeAll()
            retries.removeAll()
            index = 0
            if awaitingOrder, let open { alignShownWord(open) }
        case .recognized(let id, let option, _, _, _):
            guard feedback?.presentationID == id, feedback?.correct == false else { return }
            if usesSeparateExtraQueue(presentation) {
                plan.deferCorrection(option, in: &extraRound!.remaining, next: 0, key: \.self, fixed: { _ in false })
            } else {
                plan.deferCorrection(option, in: &queue, next: index + 1, key: \.id) {
                    retries[$0] != nil || priority[$0] != nil || nextPriority[$0] != nil
                }
            }
        default: break
        }
    }
}
