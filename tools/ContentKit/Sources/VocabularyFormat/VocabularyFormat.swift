import CryptoKit
import Foundation

#if !SWIFT_PACKAGE
// The build validates the full canonical pack once. The signed Info.plist
// pins the exact pair of pack and runtime index; imports still use decode().
struct VocabularyIndex: Codable {
    struct Row: Codable {
        let id, entryID, word, partOfSpeech, meaning: String
        let aliases, excludedSenseIDs: [String]
        let primaryExample, primaryTranslation: String
        let firstUsage: VocabularyPack.FirstUsage?
        let examples, collocations: [VocabularyPack.Usage.Pair]

        // Positional rows avoid parsing the same field names for every sense.
        func encode(to encoder: Encoder) throws {
            var fields = encoder.unkeyedContainer()
            try fields.encode(id)
            try fields.encode(entryID)
            try fields.encode(word)
            try fields.encode(partOfSpeech)
            try fields.encode(meaning)
            try fields.encode(primaryExample)
            try fields.encode(primaryTranslation)
            try fields.encode(aliases)
            switch firstUsage {
            case nil: try fields.encodeNil()
            case .example: try fields.encode(true)
            case .phrase:
                try fields.encode(false)
                try fields.encode(firstUsage)
            }
            if !excludedSenseIDs.isEmpty || !examples.isEmpty || !collocations.isEmpty {
                try fields.encode(excludedSenseIDs)
                try fields.encode(examples)
                for pair in collocations {
                    try fields.encode(pair.english)
                    try fields.encode(pair.translation)
                }
            }
        }

        init(from decoder: Decoder) throws {
            var fields = try decoder.unkeyedContainer()
            id = try fields.decode(String.self)
            entryID = try fields.decode(String.self)
            word = try fields.decode(String.self)
            partOfSpeech = try fields.decode(String.self)
            meaning = try fields.decode(String.self)
            primaryExample = try fields.decode(String.self)
            primaryTranslation = try fields.decode(String.self)
            aliases = try fields.decode([String].self)
            if let example = try fields.decodeIfPresent(Bool.self) {
                firstUsage = example ? .example : try fields.decode(VocabularyPack.FirstUsage.self)
            } else { firstUsage = nil }
            if fields.isAtEnd {
                excludedSenseIDs = []
                examples = []
                collocations = []
            } else {
                excludedSenseIDs = try fields.decode([String].self)
                examples = try fields.decode([VocabularyPack.Usage.Pair].self)
                var pairs: [VocabularyPack.Usage.Pair] = []
                while !fields.isAtEnd {
                    try pairs.append(.init(english: fields.decode(String.self), translation: fields.decode(String.self)))
                }
                collocations = pairs
            }
        }

        init(_ word: VocabularyPack.Word) {
            id = word.id
            entryID = word.entryID
            self.word = word.word
            partOfSpeech = word.partOfSpeech
            meaning = word.meaning
            aliases = word.aliases
            excludedSenseIDs = word.excludedSenseIDs
            primaryExample = word.primaryExample
            primaryTranslation = word.primaryTranslation
            firstUsage = word.firstUsage
            examples = Array(word.usage?.examples.dropFirst() ?? [])
            collocations = word.usage?.collocations ?? []
        }
    }
    let sources: [VocabularyPack.Source]
    let wordlist: VocabularyPack.Wordlist?
    let version: String
    let corrections: [VocabularyPack.Correction]
    let rows: [Row]

    init(_ pack: VocabularyPack) {
        sources = pack.sources
        wordlist = pack.wordlist
        version = pack.version
        corrections = pack.corrections
        rows = pack.words.map(Row.init)
    }

    static func digest(_ data: Data, _ index: Data) -> String {
        var hash = SHA256()
        hash.update(data: Data("\(data.count):".utf8))
        hash.update(data: data)
        hash.update(data: index)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
#endif

public enum ChineseGloss {
    // T is part of the Taiwanese name. In contrast, S 號 already has the equivalent 小號.
    private static let intrinsicLatin: Set<String> = ["T 恤"]
    private static let latin = try! NSRegularExpression(pattern: #"\p{Latin}"#)

    public static func containsLatin(_ text: String) -> Bool {
        latin.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    public static func hasEnglishAnnotation(_ text: String) -> Bool {
        !intrinsicLatin.contains(text) && containsLatin(text)
    }
}

/// The bundled resource is a canonical JSON document. The digest detects damage;
/// ContentKit verifies the document against the local rights and review records.
public struct VocabularyPack: Sendable {
    public enum Priority: String, Codable, Sendable {
        case foundational, supplementary, deferred

        public var rank: Int {
            switch self {
            case .foundational: 0
            case .supplementary: 1
            case .deferred: 2
            }
        }
    }
    public enum FirstUsage: Codable, Equatable, Sendable {
        case example
        case phrase(String, translation: String?)
    }

    public struct Usage: Codable, Sendable {
        public struct Pair: Codable, Sendable {
            public let english: String
            public let translation: String
        }
        public enum Card: String, Codable, Sendable { case example, collocation }
        public let examples: [Pair]
        public let collocations: [Pair]
        public let card: Card?
    }

    public struct Word: Codable, Sendable {
        public let id: String
        public let entryID: String
        public let word: String
        public let aliases: [String]
        public let partOfSpeech: String
        public let meaning: String
        public let usage: Usage?
        // Keep v1 fields separate so its original bytes can still be verified.
        fileprivate let example: String?
        fileprivate let translation: String?
        fileprivate let legacyCard: FirstUsage?
        private enum CodingKeys: String, CodingKey {
            case id, entryID, word, aliases, partOfSpeech, meaning, usage, example, translation
            case legacyCard = "firstUsage"
            case priority, priorityReason, excludedSenseIDs, sourceIDs, reviewSHA256
        }
        public var primaryExample: String { usage?.examples.first?.english ?? example ?? "" }
        public var primaryTranslation: String { usage?.examples.first?.translation ?? translation ?? "" }
        public var firstUsage: FirstUsage? {
            switch usage?.card {
            case .example: return .example
            case .collocation:
                return usage?.collocations.first.map { .phrase($0.english, translation: $0.translation) }
            case nil: return legacyCard
            }
        }
        public let priority: Priority
        public let priorityReason: String
        public let excludedSenseIDs: [String]
        public let sourceIDs: [String]
        public let reviewSHA256: String

        public init(id: String, entryID: String, word: String, aliases: [String], partOfSpeech: String,
                    meaning: String, usage: Usage,
                    priority: Priority, priorityReason: String, excludedSenseIDs: [String], sourceIDs: [String],
                    reviewSHA256: String) {
            self.id = id; self.entryID = entryID; self.word = word; self.aliases = aliases
            self.partOfSpeech = partOfSpeech; self.meaning = meaning; self.usage = usage
            self.example = nil; self.translation = nil; self.legacyCard = nil; self.priority = priority
            self.priorityReason = priorityReason; self.excludedSenseIDs = excludedSenseIDs
            self.sourceIDs = sourceIDs; self.reviewSHA256 = reviewSHA256
        }
    }

    public struct Source: Codable, Sendable {
        public static let referenceNotice = "僅供參照，未收錄原文。"
        public let id: String
        public let version: String
        public let sourceVersion: String
        public let contentSHA256: String
        public let attribution: String
        public let license: String

        public init(id: String, version: String, sourceVersion: String, contentSHA256: String,
                    attribution: String, license: String) {
            self.id = id; self.version = version; self.sourceVersion = sourceVersion
            self.contentSHA256 = contentSHA256; self.attribution = attribution; self.license = license
        }
    }

    public struct Wordlist: Codable, Sendable, Equatable {
        public let id, title, publisher, locator: String

        public init(locator: String) {
            id = "S01"
            title = "高中英文參考詞彙表（111 學年度起適用）"
            publisher = "大考中心"
            self.locator = locator
        }
    }

    // Only v1/v2 decoding needs these fields to verify the original bytes.
    private struct LegacyMapping: Codable, Sendable {
        let originalID: String
        let term: String
        let senseIDs: [String]
    }

    public struct Correction: Codable, Sendable {
        public let fromVersion: String
        public let withdrawnQuestionIDs: [String]
        public let affectedSenseIDs: [String]
        public let explanation: String

        public init(fromVersion: String, withdrawnQuestionIDs: [String], affectedSenseIDs: [String], explanation: String) {
            self.fromVersion = fromVersion
            self.withdrawnQuestionIDs = withdrawnQuestionIDs
            self.affectedSenseIDs = affectedSenseIDs
            self.explanation = explanation
        }

        /// Historical identities may have retired after a split or merge.
        public func referencedSenseIDs() throws -> Set<String> {
            var ids = Set(affectedSenseIDs)
            for question in withdrawnQuestionIDs {
                let parts = question.components(separatedBy: "|")
                guard parts.count == 3, ["englishToChinese", "chineseToEnglish"].contains(parts[1]) else {
                    throw Invalid.correction
                }
                let options = parts[2].components(separatedBy: ",")
                guard (2...8).contains(options.count), Set(options).count == options.count,
                      options.contains(parts[0]), options == options.sorted() else { throw Invalid.correction }
                ids.formUnion(options)
            }
            guard !ids.isEmpty, ids.allSatisfy({ identity($0, kind: "sense") }) else { throw Invalid.correction }
            return ids
        }
    }

    public static func questionID(entryID: String, direction: String, optionIDs: [String]) -> String {
        "\(entryID)|\(direction)|\(optionIDs.sorted().joined(separator: ","))"
    }

    /// Applies to release metadata only: e.g. "test" is a valid English word.
    public static func isReleaseLabel(_ value: String) -> Bool {
        let parts = value.lowercased().split { !$0.isLetter && !$0.isNumber }
        return !parts.isEmpty && parts.allSatisfy {
            !["demo", "debug", "preview", "test", "fixture", "draft"].contains($0)
        }
    }

    public enum Invalid: Error, Equatable {
        case integrity, manifest, sources, index, coverage, correction, word(String), exclusion(String)
    }

    private struct Payload: Codable, Sendable {
        let schema: String
        let version: String
        let sources: [Source]
        let wordlist: Wordlist?
        let denominator: Int?
        let coverage: [LegacyMapping]?
        let words: [Word]
        let index: [String: [String]]
        let corrections: [Correction]
    }

    private struct File: Decodable {
        let payload: Payload
        let sha256: String
    }

    private let payload: Payload
    public var version: String { payload.version }
    public var sources: [Source] { payload.sources }
    public var wordlist: Wordlist? { payload.wordlist }
    public var words: [Word] { payload.words }
    public var index: [String: [String]] { payload.index }
    public var corrections: [Correction] { payload.corrections }

    public static func decode(_ data: Data) throws -> Self {
        let file = try JSONDecoder().decode(File.self, from: data)
        let pack = Self(payload: file.payload)
        guard try pack.bytes() == data else { throw Invalid.integrity }
        try pack.validate()
        return pack
    }

    #if SWIFT_PACKAGE
    package static func encode(version: String, sources: [Source], wordlist: Wordlist?,
                               words: [Word], index: [String: [String]], corrections: [Correction]) throws -> Data {
        let pack = Self(payload: Payload(schema: "lexvane.vocabulary.v3", version: version, sources: sources,
                                        wordlist: wordlist, denominator: nil, coverage: nil, words: words,
                                        index: index, corrections: corrections))
        try pack.validate()
        return try pack.bytes()
    }
    #endif

    // Use the same bytes for hashing and embedding. Comparing the full envelope
    // also rejects duplicate or unmodeled keys, including appended private data.
    private func bytes() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(payload)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return Data("{\"payload\":".utf8) + data + Data(",\"sha256\":\"\(digest)\"}".utf8)
    }

    private static func identity(_ id: String, kind: String) -> Bool {
        let prefix = "lx:\(kind):"
        return id.hasPrefix(prefix) && UUID(uuidString: String(id.dropFirst(prefix.count))) != nil
    }

    private static func key(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.lowercased(with: Locale(identifier: "en"))
    }

    private func validate() throws {
        func present(_ s: String) -> Bool { !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        func english(_ s: String) -> Bool {
            s == s.trimmingCharacters(in: .whitespacesAndNewlines) && s.contains { $0.isASCII && $0.isLetter }
        }
        func chinese(_ s: String) -> Bool { s.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) } }
        func digest(_ s: String) -> Bool { s.utf8.count == 64 && s.allSatisfy { "0123456789abcdef".contains($0) } }
        func identifier(_ s: String) -> Bool {
            Self.isReleaseLabel(s) && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._:+-".contains($0)) }
        }
        let legacy = payload.schema == "lexvane.vocabulary.v1"
        let current = payload.schema == "lexvane.vocabulary.v3"
        guard current || legacy || payload.schema == "lexvane.vocabulary.v2", identifier(version), !words.isEmpty else {
            throw Invalid.manifest
        }
        let sourceIDs = Set(sources.map(\.id))
        let citations = Set(sources.filter { $0.license == Source.referenceNotice }.map(\.id))
        if current {
            guard payload.denominator == nil, payload.coverage == nil, !sourceIDs.contains("S01") else {
                throw Invalid.manifest
            }
            if let wordlist {
                guard wordlist == Wordlist(locator: wordlist.locator),
                      let url = URL(string: wordlist.locator), url.scheme == "https", url.host != nil
                else { throw Invalid.sources }
            }
        } else if wordlist != nil || !sourceIDs.contains("S01") { throw Invalid.sources }
        guard sourceIDs.count == sources.count, sources.allSatisfy({
            identifier($0.id) && Self.isReleaseLabel($0.version) && present($0.attribution) && present($0.license)
                && digest($0.sourceVersion) && (citations.contains($0.id)
                    ? $0.id != "S01" && $0.contentSHA256.isEmpty : digest($0.contentSHA256))
        }) else { throw Invalid.sources }
        var byID: [String: Word] = [:]
        var expected: [String: [String]] = [:]
        var entries = [String: String]()
        var usedSources = Set<String>()
        var rank = 0
        for word in words {
            let forms = [word.word] + word.aliases
            let keys = Set(forms.map(Self.key))
            guard Self.identity(word.id, kind: "sense"), byID.updateValue(word, forKey: word.id) == nil,
                  Self.identity(word.entryID, kind: "word") || Self.identity(word.entryID, kind: "phrase"),
                  forms.allSatisfy(english), keys.count == forms.count, chinese(word.meaning),
                  ["名詞", "動詞", "形容詞", "副詞", "代名詞", "介系詞", "連接詞", "限定詞", "感嘆詞"].contains(word.partOfSpeech),
                  word.priority.rank >= rank, present(word.priorityReason), digest(word.reviewSHA256),
                  current || word.sourceIDs.contains("S01"), word.sourceIDs.contains(where: { $0 != "S01" && !citations.contains($0) }),
                  Set(word.sourceIDs).count == word.sourceIDs.count, sourceIDs.isSuperset(of: word.sourceIDs),
                  entries[word.entryID, default: word.word] == word.word
            else { throw Invalid.word(word.id) }
            func validText(_ text: String) -> Bool { english(text) && !keys.contains(Self.key(text)) }
            if legacy {
                guard word.usage == nil, let example = word.example, let translation = word.translation,
                      (example.isEmpty && translation.isEmpty) || (validText(example) && chinese(translation))
                else { throw Invalid.word(word.id) }
                switch word.legacyCard {
                case .example: guard !example.isEmpty else { throw Invalid.word(word.id) }
                case let .phrase(text, note):
                    guard validText(text), note.map(chinese) != false else { throw Invalid.word(word.id) }
                case nil: break
                }
            } else {
                guard word.example == nil, word.translation == nil, word.legacyCard == nil,
                      let usage = word.usage, !usage.examples.isEmpty,
                      usage.card != .collocation || !usage.collocations.isEmpty else { throw Invalid.word(word.id) }
                for pairs in [usage.examples, usage.collocations] {
                    var seen = Set<String>()
                    for pair in pairs {
                        guard validText(pair.english), chinese(pair.translation), seen.insert(Self.key(pair.english)).inserted
                        else { throw Invalid.word(word.id) }
                    }
                }
            }
            rank = word.priority.rank
            entries[word.entryID] = word.word
            usedSources.formUnion(word.sourceIDs)
            for key in keys { expected[key, default: []].append(word.id) }
        }
        guard usedSources == sourceIDs else { throw Invalid.sources }
        guard expected == index else { throw Invalid.index }
        for word in words {
            guard Set(word.excludedSenseIDs).count == word.excludedSenseIDs.count,
                  word.excludedSenseIDs.allSatisfy({ $0 != word.id && byID[$0]?.excludedSenseIDs.contains(word.id) == true })
            else { throw Invalid.exclusion(word.id) }
        }
        if !current { try validateLegacyCoverage(byID: byID, entries: entries) }
        for correction in corrections {
            guard identifier(correction.fromVersion), correction.fromVersion != version, chinese(correction.explanation),
                  Set(correction.withdrawnQuestionIDs).count == correction.withdrawnQuestionIDs.count,
                  Set(correction.affectedSenseIDs).count == correction.affectedSenseIDs.count else { throw Invalid.correction }
            _ = try correction.referencedSenseIDs()
        }
    }

    private func validateLegacyCoverage(byID: [String: Word], entries: [String: String]) throws {
        guard let denominator = payload.denominator, let coverage = payload.coverage,
              denominator > 0, coverage.count == denominator,
              Set(coverage.map(\.originalID)).count == denominator else { throw Invalid.coverage }
        var covered = Set<String>()
        for row in coverage {
            guard !row.originalID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let candidates = index[Self.key(row.term)],
                  !row.senseIDs.isEmpty, Set(row.senseIDs).count == row.senseIDs.count,
                  let entry = row.senseIDs.first.flatMap({ byID[$0]?.entryID }),
                  row.senseIDs.allSatisfy({ candidates.contains($0) && byID[$0]?.entryID == entry
                      && byID[$0]?.priority == .foundational }) else { throw Invalid.coverage }
            covered.insert(entry)
        }
        guard covered == Set(entries.keys) else { throw Invalid.coverage }
    }
}
