import Foundation

struct BundledVocabulary {
    let catalog: Catalog
    let sources: [VocabularyPack.Source]
    let wordlist: VocabularyPack.Wordlist?

    init(data: Data) throws {
        let index = try VocabularyIndex(VocabularyPack.decode(data))
        try self.init(sources: index.sources, wordlist: index.wordlist, senses: index.rows.map(Self.sense),
                      version: index.version, corrections: index.corrections, preferredSenses: index.preferredSenses,
                      digest: VocabularyIndex.digest(data))
    }

    private init(sources: [VocabularyPack.Source], wordlist: VocabularyPack.Wordlist?, senses: [DictionarySense],
                 version: String, corrections: [VocabularyPack.Correction], preferredSenses: [String: String]?, digest: String) throws {
        self.sources = sources
        self.wordlist = wordlist
        catalog = try Catalog(senses: senses, version: version, corrections: Self.corrections(corrections),
                              preferredSenses: preferredSenses ?? [:], digest: digest)
    }

    private static func sense(_ word: VocabularyIndex.Row) -> DictionarySense {
        func pair(_ value: VocabularyPack.Usage.Pair) -> DictionarySense.Pair {
            .init(english: value.english, translation: value.translation, part: value.pos)
        }
        let usage: StudyWord.FirstUsage? = switch word.firstUsage {
        case .example: .example
        case let .phrase(text, translation): .phrase(text, translation: translation)
        case nil: nil
        }
        let study = StudyWord(id: word.id, word: word.word, aliases: word.aliases,
                              partOfSpeech: word.partOfSpeech, meaning: word.meaning,
                              example: word.primaryExample, translation: word.primaryTranslation,
                              firstUsage: usage, excludedOptionIDs: word.excludedSenseIDs)
        return DictionarySense(study, entryID: word.entryID, isFoundational: word.isFoundational,
                               additionalExamples: word.examples.map(pair),
                               collocations: word.collocations.isEmpty ? nil : word.collocations.map(pair),
                               primaryPart: word.primaryPart, replaces: word.replaces)
    }

    private static func corrections(_ input: [VocabularyPack.Correction]) throws -> [CatalogCorrection] {
        try input.map { correction in
            let questions = try correction.withdrawnQuestionIDs.map { id in
                let parts = id.components(separatedBy: "|")
                guard parts.count == 3, let direction = Exercise.Direction(rawValue: parts[1]) else {
                    throw VocabularyPack.Invalid.correction
                }
                return Exercise.QuestionID(entryID: parts[0], direction: direction,
                                           optionIDs: Set(parts[2].components(separatedBy: ",")))
            }
            return CatalogCorrection(fromVersion: correction.fromVersion, withdrawnQuestions: Set(questions),
                                     affectedSenseIDs: Set(correction.affectedSenseIDs),
                                     explanation: correction.explanation)
        }
    }

    static func load(from bundle: Bundle = .main) throws -> BundledVocabulary? {
        guard let root = bundle.resourceURL else { return nil }
        if bundle === Bundle.main,
           let digest = bundle.object(forInfoDictionaryKey: "LexvaneIndexSHA256") as? String {
            let index = try Data(contentsOf: root.appending(path: "LexvaneVocabulary.index"), options: .mappedIfSafe)
            return try indexed(index: index, digest: digest)
        }
        guard !FileManager.default.fileExists(atPath: root.appending(path: "LexvaneVocabulary.index").path)
        else { throw VocabularyPack.Invalid.integrity }
        let data: Data
        do {
            data = try Data(contentsOf: root.appending(path: "LexvaneVocabulary.json"))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        return try BundledVocabulary(data: data)
    }

    static func indexed(data: Data? = nil, index: Data, digest: String) throws -> BundledVocabulary {
        let (header, senses) = try VocabularyIndex.decode(index: index, digest: digest, source: data, mapRow: Self.sense)
        return try BundledVocabulary(sources: header.sources, wordlist: header.wordlist, senses: senses,
                                     version: header.version, corrections: header.corrections,
                                      preferredSenses: header.preferredSenses, digest: digest)
    }
}
