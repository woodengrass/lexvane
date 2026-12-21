import Foundation

private struct Policy: Decodable {
    struct Product: Decodable { let practice: PracticePolicy }
    let product: Product
    let policyVersion: String
}

private struct Totals: Encodable {
    var choices = 0
    var cards = [String: Int]()
    var latinLabels = 0
}

private struct Result: Encodable {
    let id: String
    let word: String
    let partOfSpeech: String
    let meaning: String
    let searchable: Bool
    let missingAliases: [String]
    let direction: Exercise.Direction
    let mode: Exercise.Mode
    let excludedSenseIDs: [String]
    let optionIDs: [String]
    let cardReason: String?
}

private struct Summary: Encodable {
    let scope = "QA42 結構檢查：每義項每方向以 step=0、seed=0 實測一次；普通與延遲共用組題。"
    let review = "未驗證官方來源、授權、語義唯一性及代理複核結果；可查或可組題不代表已通過發行驗收。"
    let version: String
    let policyVersion: String
    let choiceCount: Int
    let entries: Int
    let senses: Int
    let searchable: Int
    let sensesWithExclusions: Int
    let withdrawnQuestions: Int
    let directions: [String: Totals]
}

private func check(_ path: String) throws {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let policyURL = URL(fileURLWithPath: "planning/v1/contracts/policy-v1.json")
    let policy = try decoder.decode(Policy.self, from: Data(contentsOf: policyURL))
    let count = policy.product.practice.choiceCount
    guard (2...8).contains(count) else { throw CocoaError(.fileReadCorruptFile) }
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let pack: BundledVocabulary
    if CommandLine.arguments.count == 3 {
        let index = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        let canonical = try VocabularyIndex(VocabularyPack.decode(data))
        guard try canonical.encoded(source: data) == index else { throw VocabularyPack.Invalid.integrity }
        pack = try BundledVocabulary.indexed(data: data, index: index, digest: VocabularyIndex.digest(index))
    } else {
        pack = try BundledVocabulary(data: data)
    }
    let catalog = pack.catalog
    let paused = Set(catalog.corrections.flatMap(\.withdrawnQuestions))
    let cache = Exercise.OptionCache()
    let partCounts = Dictionary(grouping: catalog.words, by: \.partOfSpeech).mapValues(\.count)
    var searchable = 0
    var withExclusions = 0
    var totals = [String: Totals]()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    func emit(_ row: some Encodable) throws {
        var data = try encoder.encode(row)
        data.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    for word in catalog.words {
        // Exact headwords shadow aliases in batch import; dictionary search includes both.
        func found(_ form: String) -> Bool {
            catalog.candidates[Catalog.key(form)]?.contains { $0.id == word.id } == true
                || catalog.search(form).contains { $0.id == word.id }
        }
        let visible = found(word.word)
        let missing = word.aliases.filter { !found($0) }
        guard visible, missing.isEmpty else {
            let forms = (visible ? [] : [word.word]) + missing
            throw LookupFailure(id: word.id, forms: forms)
        }
        searchable += 1
        let excluded = word.excludedOptionIDs ?? []
        if !excluded.isEmpty { withExclusions += 1 }
        for direction in [Exercise.Direction.englishToChinese, .chineseToEnglish] {
            func make(paused: Set<Exercise.QuestionID>) -> Exercise {
                Exercise.make(entry: word, words: catalog.words, step: 0, choiceCount: count,
                              paused: paused, mode: .choice, direction: direction, cache: cache)
            }
            let question = make(paused: paused)
            let chineseLabels = switch question.direction {
            case .chineseToEnglish: [question.prompt]
            case .englishToChinese:
                question.mode == .card ? [question.label(for: word)] : question.options.map(question.label(for:))
            }
            if let label = chineseLabels.first(where: ChineseGloss.hasEnglishAnnotation) {
                throw GlossFailure(id: word.id, direction: direction, label: label)
            }
            totals[direction.rawValue, default: Totals()].latinLabels += chineseLabels.filter(ChineseGloss.containsLatin).count
            let ids = question.options.map(\.id)
            var reason: String?
            if question.mode == .card {
                let cause: String
                if partCounts[word.partOfSpeech, default: 0] < count {
                    cause = "同詞性義項不足"
                } else if !paused.isEmpty, paused.contains(make(paused: []).questionID) {
                    cause = "本方向組合已撤題"
                } else {
                    cause = "本次排除衝突後干擾項不足"
                }
                reason = cause
                totals[direction.rawValue, default: Totals()].cards[cause, default: 0] += 1
            } else {
                let options = Set(ids)
                guard options.count == count, ids.count == count, options.contains(word.id),
                      !paused.contains(question.questionID),
                      question.options.allSatisfy({ options.isDisjoint(with: $0.excludedOptionIDs ?? []) })
                else { throw VocabularyPack.Invalid.exclusion(word.id) }
                totals[direction.rawValue, default: Totals()].choices += 1
            }
            try emit(Result(id: word.id, word: word.word, partOfSpeech: word.partOfSpeech, meaning: word.meaning,
                            searchable: visible, missingAliases: missing, direction: direction, mode: question.mode,
                            excludedSenseIDs: excluded, optionIDs: ids, cardReason: reason))
        }
    }
    try emit(Summary(version: catalog.version, policyVersion: policy.policyVersion, choiceCount: count,
                     entries: Set(catalog.dictionary.values.map(\.id)).count, senses: catalog.words.count, searchable: searchable,
                     sensesWithExclusions: withExclusions, withdrawnQuestions: paused.count, directions: totals))
}

private struct LookupFailure: Error, CustomStringConvertible {
    let id: String
    let forms: [String]
    var description: String { "\(id) 查不到詞形：\(forms.joined(separator: "、"))" }
}

private struct GlossFailure: Error, CustomStringConvertible {
    let id: String
    let direction: Exercise.Direction
    let label: String
    var description: String {
        "\(id) \(direction.rawValue)：中文題面須去除英文註解：\(label)（content/meanings-without-english-notes.adr.md）"
    }
}

guard (2...3).contains(CommandLine.arguments.count) else {
    FileHandle.standardError.write(Data("用法（專案根目錄）：VocabularyCheck <LexvaneVocabulary.json> [LexvaneVocabulary.index]\n".utf8))
    exit(2)
}
do {
    try check(CommandLine.arguments[1])
} catch {
    FileHandle.standardError.write(Data("QA42 結構檢查失敗：\(error)\n".utf8))
    exit(1)
}
