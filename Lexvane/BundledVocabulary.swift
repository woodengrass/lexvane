import Foundation

struct BundledVocabulary {
    let catalog: Catalog
    let sources: [VocabularyPack.Source]
    let wordlist: VocabularyPack.Wordlist?

    init(data: Data) throws {
        let pack = try VocabularyPack.decode(data)
        sources = pack.sources
        wordlist = pack.wordlist
        func pair(_ value: VocabularyPack.Usage.Pair) -> DictionarySense.Pair {
            .init(english: value.english, translation: value.translation)
        }
        let senses = pack.words.map { word in
            let usage: StudyWord.FirstUsage? = switch word.firstUsage {
            case .example: .example
            case let .phrase(text, translation): .phrase(text, translation: translation)
            case nil: nil
            }
            let study = StudyWord(id: word.id, word: word.word, aliases: word.aliases,
                                  partOfSpeech: word.partOfSpeech, meaning: word.meaning,
                                  example: word.primaryExample, translation: word.primaryTranslation,
                                  firstUsage: usage, excludedOptionIDs: word.excludedSenseIDs)
            return DictionarySense(study, entryID: word.entryID,
                                   additionalExamples: word.usage?.examples.dropFirst().map(pair) ?? [],
                                   collocations: word.usage?.collocations.map(pair))
        }
        let corrections = try pack.corrections.map { correction in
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
        catalog = Catalog(senses: senses, version: pack.version, corrections: corrections)
    }

    static func load(from bundle: Bundle = .main) throws -> BundledVocabulary? {
        guard let root = bundle.resourceURL else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: root.appending(path: "LexvaneVocabulary.json"))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        return try BundledVocabulary(data: data)
    }
}
