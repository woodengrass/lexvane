#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

#if !SWIFT_PACKAGE
// Only the build host needs the editorial evidence. The signed fingerprint
// covers both the canonical pack's hash and the complete runtime projection.
struct VocabularyIndex {
    struct Row {
        let id, entryID, word, partOfSpeech, meaning: String
        let isFoundational: Bool
        let aliases, excludedSenseIDs, replaces: [String]
        let primaryPart: String?
        let primaryExample, primaryTranslation: String
        let firstUsage: VocabularyPack.FirstUsage?
        let examples, collocations: [VocabularyPack.Usage.Pair]

        fileprivate func write(to fields: inout Writer) {
            for text in [id, entryID, word, partOfSpeech, meaning, primaryExample, primaryTranslation] {
                fields.string(text)
            }
            fields.list(aliases)
            fields.number(isFoundational ? 1 : 0)
            switch firstUsage {
            case nil: fields.number(0)
            case .example: fields.number(1)
            case let .phrase(text, translation):
                fields.number(translation == nil ? 2 : 3)
                fields.string(text)
                if let translation { fields.string(translation) }
            }
            fields.list(excludedSenseIDs)
            fields.list(replaces)
            fields.string(primaryPart ?? "")
            for pairs in [examples, collocations] {
                fields.number(pairs.count)
                for pair in pairs {
                    fields.string(pair.english)
                    fields.string(pair.translation)
                    fields.string(pair.pos ?? "")
                }
            }
        }

        fileprivate init(_ fields: inout Reader, previous: inout Previous) throws {
            id = try fields.string()
            entryID = try fields.reuse(&previous.entryID, decode: { try $0.string() })
            word = try fields.string()
            partOfSpeech = try fields.string()
            meaning = try fields.string()
            primaryExample = try fields.string()
            primaryTranslation = try fields.string()
            aliases = try fields.reuse(&previous.aliases, decode: { try $0.list() })
            let foundational = try fields.number()
            guard foundational <= 1 else { throw VocabularyPack.Invalid.integrity }
            isFoundational = foundational == 1
            switch try fields.number() {
            case 0: firstUsage = nil
            case 1: firstUsage = .example
            case 2: firstUsage = .phrase(try fields.string(), translation: nil)
            case 3: firstUsage = .phrase(try fields.string(), translation: try fields.string())
            default: throw VocabularyPack.Invalid.integrity
            }
            excludedSenseIDs = try fields.list()
            replaces = try fields.list()
            primaryPart = try fields.optionalString()
            examples = try fields.pairs()
            collocations = try fields.pairs()
        }

        init(_ word: VocabularyPack.Word) {
            id = word.id
            // A derived noun has its own dictionary heading within the source article.
            entryID = word.nounForm == word.word ? "\(word.entryID)/\(word.word)" : word.entryID
            self.word = word.word
            func label(_ part: String) -> String {
                if part == "名詞", let noun = word.nounForm, word.parts.count > 1 { return "名詞（\(noun)）" }
                return part
            }
            func pair(_ value: VocabularyPack.Usage.Pair) -> VocabularyPack.Usage.Pair {
                .init(english: value.english, translation: value.translation, pos: value.pos.map(label))
            }
            partOfSpeech = word.parts.map(label).joined(separator: "・")
            replaces = word.replaces ?? []
            primaryPart = word.usage?.examples.first?.pos.map(label)
            meaning = word.meaning
            isFoundational = word.priority == .foundational
            aliases = word.aliases
            excludedSenseIDs = word.excludedSenseIDs
            primaryExample = word.primaryExample
            primaryTranslation = word.primaryTranslation
            firstUsage = word.firstUsage
            examples = word.usage?.examples.dropFirst().map(pair) ?? []
            collocations = word.usage?.collocations.map(pair) ?? []
        }
    }
    let sources: [VocabularyPack.Source]
    let wordlist: VocabularyPack.Wordlist?
    let version: String
    let corrections: [VocabularyPack.Correction]
    let preferredSenses: [String: String]?
    let rows: [Row]

    init(_ pack: VocabularyPack) {
        sources = pack.sources
        wordlist = pack.wordlist
        version = pack.version
        corrections = pack.corrections
        preferredSenses = pack.preferredSenses
        rows = pack.words.map(Row.init)
    }

    fileprivate struct Writer {
        var data = Data()
        mutating func number(_ n: Int) {
            withUnsafeBytes(of: UInt32(n).littleEndian) { data.append(contentsOf: $0) }
        }
        mutating func string(_ text: String) {
            number(text.utf8.count)
            data.append(contentsOf: text.utf8)
        }
        mutating func list(_ values: [String]) {
            number(values.count)
            for value in values { string(value) }
        }
    }

    fileprivate struct Previous {
        var entryID: Field<String>?
        var aliases: Field<[String]>?
    }

    fileprivate struct Field<Value> {
        let offset: Int
        let count: Int
        let value: Value
    }

    fileprivate struct Reader {
        let bytes: UnsafeBufferPointer<UInt8>
        var offset = 0

        mutating func reuse<Value>(_ previous: inout Field<Value>?,
                                   decode: (inout Self) throws -> Value) rethrows -> Value {
            // Adjacent senses can share fields if their complete wire bytes match an already validated field.
            if let previous, previous.count <= bytes.count - offset,
               memcmp(bytes.baseAddress!.advanced(by: previous.offset),
                      bytes.baseAddress!.advanced(by: offset), previous.count) == 0 {
                offset += previous.count
                return previous.value
            }
            let start = offset
            let value = try decode(&self)
            previous = Field(offset: start, count: offset - start, value: value)
            return value
        }

        mutating func number() throws -> Int {
            guard bytes.count - offset >= 4 else { throw VocabularyPack.Invalid.integrity }
            defer { offset += 4 }
            let value = UnsafeRawPointer(bytes.baseAddress!).loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            return Int(UInt32(littleEndian: value))
        }
        mutating func string() throws -> String {
            let n = try number()
            guard n <= bytes.count - offset else { throw VocabularyPack.Invalid.integrity }
            let field = UnsafeBufferPointer(rebasing: bytes[offset..<(offset + n)])
            guard let text = String(validating: field, as: UTF8.self) else { throw VocabularyPack.Invalid.integrity }
            offset += n
            return text
        }
        mutating func list() throws -> [String] {
            let count = try number()
            guard count <= (bytes.count - offset) / 4 else { throw VocabularyPack.Invalid.integrity }
            var result = [String]()
            result.reserveCapacity(count)
            for _ in 0..<count { result.append(try string()) }
            return result
        }
        mutating func optionalString() throws -> String? {
            let value = try string()
            return value.isEmpty ? nil : value
        }
        mutating func pairs() throws -> [VocabularyPack.Usage.Pair] {
            let count = try number()
            guard count <= (bytes.count - offset) / 8 else { throw VocabularyPack.Invalid.integrity }
            var result = [VocabularyPack.Usage.Pair]()
            result.reserveCapacity(count)
            for _ in 0..<count {
                result.append(try .init(english: string(), translation: string(), pos: optionalString()))
            }
            return result
        }
    }

    struct Header: Codable {
        let sources: [VocabularyPack.Source]
        let wordlist: VocabularyPack.Wordlist?
        let version: String
        let corrections: [VocabularyPack.Correction]
        let preferredSenses: [String: String]?
    }

    func encoded(source: Data) throws -> Data {
        var fields = Writer()
        fields.number(3)
        fields.data.append(contentsOf: SHA256.hash(data: source))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let header = try encoder.encode(Header(sources: sources, wordlist: wordlist, version: version,
                                               corrections: corrections, preferredSenses: preferredSenses))
        fields.number(header.count)
        fields.data.append(header)
        for row in rows { row.write(to: &fields) }
        return fields.data
    }

    static func digest(_ index: Data) -> String {
        SHA256.hash(data: index).map { String(format: "%02x", $0) }.joined()
    }

    static func decode<Value>(index: Data, digest: String, source: Data? = nil,
                              mapRow: (Row) -> Value) throws -> (header: Header, rows: [Value]) {
        guard Self.digest(index) == digest else { throw VocabularyPack.Invalid.integrity }
        return try index.withUnsafeBytes { bytes in
            var fields = Reader(bytes: bytes.bindMemory(to: UInt8.self))
            guard try fields.number() == 3, bytes.count >= 36 else { throw VocabularyPack.Invalid.integrity }
            if let source, !bytes[4..<36].elementsEqual(SHA256.hash(data: source)) { throw VocabularyPack.Invalid.integrity }
            fields.offset = 36
            let n = try fields.number()
            guard n <= bytes.count - fields.offset else { throw VocabularyPack.Invalid.integrity }
            let header = try JSONDecoder().decode(Header.self, from: Data(bytes[fields.offset..<(fields.offset + n)]))
            fields.offset += n
            var rows = [Value]()
            var previous = Previous()
            while fields.offset < bytes.count { rows.append(mapRow(try Row(&fields, previous: &previous))) }
            guard !rows.isEmpty else { throw VocabularyPack.Invalid.integrity }
            return (header, rows)
        }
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
            public var pos: String?
        }
        public enum Card: String, Codable, Sendable { case example, collocation }
        public let examples: [Pair]
        public let collocations: [Pair]
        public let card: Card?

        public func labeled(_ transform: (String) throws -> String) rethrows -> Self {
            func label(_ pair: Pair) throws -> Pair {
                Pair(english: pair.english, translation: pair.translation, pos: try pair.pos.map(transform))
            }
            return try Self(examples: examples.map(label), collocations: collocations.map(label), card: card)
        }
    }

    public struct Word: Codable, Sendable {
        public let id: String
        public let entryID: String
        public let word: String
        public let aliases: [String]
        public let partOfSpeech: String
        public var parts: [String] { partOfSpeech.components(separatedBy: "・") }
        public let replaces: [String]?
        public let nounForm: String?
        public let meaning: String
        public let usage: Usage?
        // Keep v1 fields separate so its original bytes can still be verified.
        fileprivate let example: String?
        fileprivate let translation: String?
        fileprivate let legacyCard: FirstUsage?
        private enum CodingKeys: String, CodingKey {
            case id, entryID, word, aliases, partOfSpeech, replaces, nounForm, meaning, usage, example, translation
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
                    reviewSHA256: String, replaces: [String]? = nil, nounForm: String? = nil) {
            self.id = id; self.entryID = entryID; self.word = word; self.aliases = aliases
            self.partOfSpeech = partOfSpeech; self.meaning = meaning; self.usage = usage
            self.example = nil; self.translation = nil; self.legacyCard = nil; self.priority = priority
            self.priorityReason = priorityReason; self.excludedSenseIDs = excludedSenseIDs
            self.sourceIDs = sourceIDs; self.reviewSHA256 = reviewSHA256
            self.replaces = replaces; self.nounForm = nounForm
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
        let preferredSenses: [String: String]?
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
    public var preferredSenses: [String: String]? { payload.preferredSenses }

    public static func decode(_ data: Data) throws -> Self {
        let file = try JSONDecoder().decode(File.self, from: data)
        let pack = Self(payload: file.payload)
        guard try pack.bytes() == data else { throw Invalid.integrity }
        try pack.validate()
        return pack
    }

    #if SWIFT_PACKAGE
    package static func encode(version: String, sources: [Source], wordlist: Wordlist?,
                               words: [Word], index: [String: [String]], corrections: [Correction],
                               preferredSenses: [String: String] = [:]) throws -> Data {
        func payload(version: String) -> Payload {
            Payload(schema: "lexvane.vocabulary.v4", version: version, sources: sources, wordlist: wordlist,
                    denominator: nil, coverage: nil, words: words, index: index, corrections: corrections,
                    preferredSenses: preferredSenses.isEmpty ? nil : preferredSenses)
        }
        // Corrections name the reviewed edition; the suffix identifies the exact
        // pack, including editorial ordering and changes to the runtime data.
        guard !corrections.contains(where: { $0.fromVersion == version }) else { throw Invalid.correction }
        let fingerprint = Self.digest(try Self.payloadBytes(payload(version: version)))
        let pack = Self(payload: payload(version: "\(version):\(fingerprint.prefix(16))"))
        try pack.validate()
        return try pack.bytes()
    }
    #endif

    // Use the same bytes for hashing and embedding. Comparing the full envelope
    // also rejects duplicate or unmodeled keys, including appended private data.
    private func bytes() throws -> Data {
        let data = try Self.payloadBytes(payload)
        return Data("{\"payload\":".utf8) + data + Data(",\"sha256\":\"\(Self.digest(data))\"}".utf8)
    }

    private static func payloadBytes(_ payload: Payload) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(payload)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
        let merged = payload.schema == "lexvane.vocabulary.v4"
        let current = merged || payload.schema == "lexvane.vocabulary.v3"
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
        var retired = Set<String>()
        let allowed: Set<String> = ["名詞", "動詞", "形容詞", "副詞", "代名詞", "介系詞", "連接詞", "限定詞", "感嘆詞"]
        var rank = 0
        for word in words {
            let forms = [word.word] + word.aliases
            let keys = Set(forms.map(Self.key))
            let parts = Set(word.parts)
            if let ids = word.replaces {
                guard merged, !ids.isEmpty, ids.allSatisfy({ Self.identity($0, kind: "sense") && retired.insert($0).inserted })
                else { throw Invalid.word(word.id) }
            }
            if let noun = word.nounForm {
                guard merged, parts.contains("名詞"), forms.contains(noun), parts.count > 1 || word.word == noun
                else { throw Invalid.word(word.id) }
            }
            guard Self.identity(word.id, kind: "sense"), byID.updateValue(word, forKey: word.id) == nil,
                  Self.identity(word.entryID, kind: "word") || Self.identity(word.entryID, kind: "phrase"),
                  forms.allSatisfy(english), keys.count == forms.count, chinese(word.meaning),
                  parts.count == word.parts.count, parts.isSubset(of: allowed), merged || parts.count == 1,
                  merged || word.priority.rank >= rank, present(word.priorityReason), digest(word.reviewSHA256),
                  current || word.sourceIDs.contains("S01"), word.sourceIDs.contains(where: { $0 != "S01" && !citations.contains($0) }),
                  Set(word.sourceIDs).count == word.sourceIDs.count, sourceIDs.isSuperset(of: word.sourceIDs),
                  word.nounForm == word.word || entries[word.entryID, default: word.word] == word.word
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
                      parts.count == 1 || Set(usage.examples.compactMap(\.pos)) == parts,
                      usage.card != .collocation || !usage.collocations.isEmpty else { throw Invalid.word(word.id) }
                for pairs in [usage.examples, usage.collocations] {
                    var seen = Set<String>()
                    for pair in pairs {
                        guard pair.pos.map({ merged && parts.contains($0) }) ?? (parts.count == 1),
                              validText(pair.english), chinese(pair.translation), seen.insert(Self.key(pair.english)).inserted
                        else { throw Invalid.word(word.id) }
                    }
                }
            }
            rank = word.priority.rank
            if word.nounForm != word.word { entries[word.entryID] = word.word }
            usedSources.formUnion(word.sourceIDs)
            for key in keys { expected[key, default: []].append(word.id) }
        }
        guard retired.isDisjoint(with: byID.keys) else { throw Invalid.correction }
        guard usedSources == sourceIDs else { throw Invalid.sources }
        guard expected == index else { throw Invalid.index }
        guard (preferredSenses ?? [:]).allSatisfy({ spelling, id in
            index[Self.key(spelling)]?.contains(id) == true && byID[id]?.priority == .foundational
        }) else { throw Invalid.index }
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
