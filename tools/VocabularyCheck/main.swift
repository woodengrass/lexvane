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

private enum SurfaceClue: String {
    case initial = "唯一首字母"
    case alphabeticalOutlier = "A–Z 排序異項"
    case alphabeticalFirst = "字典序最前"
    case alphabeticalLast = "字典序最後"
    case alphabeticalEnds = "字典序兩端"
    case shortest = "最短選項"
    case longest = "最長選項"
    case semicolonOutlier = "分號有無的少數選項"
    case listCommaOutlier = "頓號有無的少數選項"
    case uppercaseOutlier = "全大寫有無的少數選項"

    static func applicable(to direction: Exercise.Direction) -> [Self] {
        switch direction {
        case .englishToChinese: [.shortest, .longest, .semicolonOutlier, .listCommaOutlier]
        case .chineseToEnglish:
            [.initial, .alphabeticalOutlier, .alphabeticalFirst, .alphabeticalLast, .alphabeticalEnds,
             .shortest, .longest, .uppercaseOutlier]
        }
    }

    func guesses(from labels: [String]) -> [Int] {
        let indices = labels.indices
        switch self {
        case .initial:
            let initials = labels.map { $0.lowercased().first(where: \.isLetter) }
            let groups = Dictionary(grouping: indices, by: { initials[$0] })
            return indices.filter { index in
                guard let initial = initials[index] else { return false }
                return groups[initial]?.count == 1
            }
        case .alphabeticalOutlier:
            let words = labels.map { $0.lowercased() }
            func isSorted(_ words: [String]) -> Bool {
                zip(words, words.dropFirst()).allSatisfy { $0 <= $1 }
            }
            guard !isSorted(words) else { return [] }
            // Without the outlier, the other options stay in displayed A–Z order.
            return indices.filter { omitted in
                var remaining = words
                remaining.remove(at: omitted)
                return isSorted(remaining)
            }
        case .alphabeticalFirst, .alphabeticalLast, .alphabeticalEnds:
            let words = labels.map { $0.lowercased() }
            let first = self == .alphabeticalLast ? nil : words.min()
            let last = self == .alphabeticalFirst ? nil : words.max()
            return indices.filter { words[$0] == first || words[$0] == last }
        case .shortest, .longest:
            let lengths = labels.map(\.count)
            let extreme = self == .shortest ? lengths.min() : lengths.max()
            return indices.filter { lengths[$0] == extreme }
        case .semicolonOutlier, .listCommaOutlier, .uppercaseOutlier:
            let marked = indices.filter { index in
                switch self {
                case .semicolonOutlier: return labels[index].contains("；") || labels[index].contains(";")
                case .listCommaOutlier: return labels[index].contains("、")
                default:
                    let letters = labels[index].filter(\.isLetter)
                    return letters.count >= 2 && letters.allSatisfy(\.isUppercase)
                }
            }
            let unmarked = indices.filter { !marked.contains($0) }
            if marked.isEmpty || unmarked.isEmpty || marked.count == unmarked.count { return [] }
            return marked.count < unmarked.count ? marked : unmarked
        }
    }
}

private struct ClueScore {
    var expectedCorrect = 0.0
    var narrowed = 0

    mutating func record(_ guesses: [Int], answer: Int, optionCount: Int) {
        if guesses.isEmpty {
            expectedCorrect += 1.0 / Double(optionCount)
        } else {
            if guesses.count < optionCount { narrowed += 1 }
            if guesses.contains(answer) { expectedCorrect += 1.0 / Double(guesses.count) }
        }
    }
}

private struct SurfaceClueFailure: Error, CustomStringConvertible {
    let description = "選擇題表面線索洩題：請依上列超標方向與線索檢查干擾項抽樣或選項排列，修正後重跑 make check-vocabulary。"
}

private struct ChoiceSafetyFailure: Error, CustomStringConvertible {
    let description: String
}

private func checkChoices(_ question: Exercise, catalog: Catalog) throws {
    let ids = question.questionID.optionIDs
    guard question.unambiguous(in: catalog),
          question.options.allSatisfy({ ids.isDisjoint(with: $0.excludedOptionIDs ?? []) }) else {
        throw ChoiceSafetyFailure(description: "Conflicting choices for \(question.prompt): \(question.options.map(question.label(for:)))")
    }
}

private func checkEditorialOverlaps(_ catalog: Catalog) throws {
    let path = URL(fileURLWithPath: "content/vocabulary/choice-overlaps.json")
    let pairs = try JSONDecoder().decode([[String]].self, from: Data(contentsOf: path))
    let byGloss = Dictionary(grouping: catalog.words, by: \.meaning)
    for pair in pairs {
        guard pair.count == 2 else { throw ChoiceSafetyFailure(description: "Invalid choice overlap: \(pair)") }
        for left in byGloss[pair[0], default: []] {
            for right in byGloss[pair[1], default: []] where left.choicePart == right.choicePart {
                guard left.excludedOptionIDs?.contains(right.id) == true else {
                    throw ChoiceSafetyFailure(description: "Rebuild with the choice overlap: \(left.word) (\(pair[0])) / \(right.word) (\(pair[1]))")
                }
            }
        }
    }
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
    try checkEditorialOverlaps(catalog)
    let paused = Set(catalog.corrections.flatMap(\.withdrawnQuestions))
    let cache = Exercise.OptionCache()
    let poolCounts = Dictionary(grouping: catalog.words, by: \.choicePool).mapValues(\.count)
    var searchable = 0
    var checkedSpellings = Set<String>()
    var withExclusions = 0
    var totals = [String: Totals]()
    var clueScores = [Exercise.Direction: [SurfaceClue: ClueScore]]()
    let directions: [Exercise.Direction] = [.englishToChinese, .chineseToEnglish]
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    func emit(_ row: some Encodable) throws {
        var data = try encoder.encode(row)
        data.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    for word in catalog.words {
        func found(_ form: String) -> Bool {
            let row = catalog.importRow(form, selecting: nil)
            return (row.core + row.other).contains { $0.id == word.id }
                && catalog.search(form).contains { $0.id == word.id }
        }
        let visible = found(word.word)
        let missing = word.aliases.filter { !found($0) }
        guard visible, missing.isEmpty else {
            let forms = (visible ? [] : [word.word]) + missing
            throw LookupFailure(id: word.id, forms: forms)
        }
        for form in [word.word] + word.aliases where checkedSpellings.insert(Catalog.key(form)).inserted {
            guard catalog.importRow(form, selecting: nil).selectedWords.count == 1 else {
                throw ChoiceSafetyFailure(description: "Batch and exam need one default for \(form)")
            }
        }
        searchable += 1
        let excluded = word.excludedOptionIDs ?? []
        if !excluded.isEmpty { withExclusions += 1 }
        for direction in directions {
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
                if poolCounts[word.choicePool, default: 0] < count {
                    switch word.choicePool.spelling {
                    case .word: cause = "同詞性義項不足"
                    case .capitalizedWord: cause = "同詞性大寫開頭義項不足"
                    default: cause = "同詞性同大小寫縮寫義項不足"
                    }
                } else if !paused.isEmpty, paused.contains(make(paused: []).questionID) {
                    cause = "本方向組合已撤題"
                } else {
                    cause = "本次排除衝突後干擾項不足"
                }
                reason = cause
                totals[direction.rawValue, default: Totals()].cards[cause, default: 0] += 1
            } else {
                let options = Set(ids)
                guard options.count == count, ids.count == count, let answer = ids.firstIndex(of: word.id),
                      !paused.contains(question.questionID)
                else { throw VocabularyPack.Invalid.exclusion(word.id) }
                try checkChoices(question, catalog: catalog)
                totals[direction.rawValue, default: Totals()].choices += 1
                let labels = direction == .englishToChinese ? chineseLabels : question.options.map(question.label(for:))
                for clue in SurfaceClue.applicable(to: direction) {
                    clueScores[direction, default: [:]][clue, default: ClueScore()]
                        .record(clue.guesses(from: labels), answer: answer, optionCount: count)
                }
            }
            try emit(Result(id: word.id, word: word.word, partOfSpeech: word.partOfSpeech, meaning: word.meaning,
                            searchable: visible, missingAliases: missing, direction: direction, mode: question.mode,
                            excludedSenseIDs: excluded, optionIDs: ids, cardReason: reason))
        }
    }
    try emit(Summary(version: catalog.version, policyVersion: policy.policyVersion, choiceCount: count,
                      entries: Set(catalog.dictionary.values.map(\.id)).count, senses: catalog.words.count, searchable: searchable,
                      sensesWithExclusions: withExclusions, withdrawnQuestions: paused.count, directions: totals))
    try reportClues(directions: directions, totals: totals, scores: clueScores, choiceCount: count)
    if count == 4 { try checkFamiliarity(catalog, paused: paused) }
}

private struct SampleRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

private struct FamiliarScore {
    var attempts = 0, choices = 0, only = 0, violations = 0
    var familiar = ClueScore(), exam = ClueScore()
    var seen = ClueScore(), unseen = ClueScore()
    var onSeen = 0.0, onFresh = 0.0
    var practiced = 0, isolated = 0, unpracticed = 0, reversed = 0
    var practicedIDs = Set<String>(), freshIDs = Set<String>()
    var intersection = 0.0, singleInExam = 0

    mutating func record(_ question: Exercise, known: Set<String>, scope: Set<String>, practicedLabels: Set<String>,
                         examIDs: Set<String>, practicedSenses: Set<String>) {
        attempts += 1
        guard question.mode != .card else { return }
        choices += 1
        let labels = question.options.map { question.label(for: $0).lowercased() }
        let answer = question.options.firstIndex(of: question.entry)!
        let familiarRows = labels.indices.filter { known.contains(labels[$0]) }
        let examRows = labels.indices.filter { scope.contains(labels[$0]) }
        let exposed = labels.indices.filter { practicedLabels.contains(labels[$0]) }
        let fresh = labels.indices.filter { !practicedLabels.contains(labels[$0]) }
        let trained = practicedSenses.contains(question.entry.id)
        let inExam = question.options.filter { examIDs.isEmpty || examIDs.contains($0.id) }
        if inExam.count < 3 || !inExam.contains(where: {
            $0.id != question.entry.id && practicedSenses.contains($0.id) == trained
        }) { violations += 1 }
        if familiarRows.count == 1 { only += 1 }
        if exposed.contains(answer) {
            practicedIDs.insert(question.entry.id)
            practiced += 1
            onSeen += 1 / Double(exposed.count)
            if exposed.count == 1 { isolated += 1 }
        } else {
            freshIDs.insert(question.entry.id)
            unpracticed += 1
            onFresh += 1 / Double(fresh.count)
            if fresh.count == 1 { reversed += 1 }
        }
        familiar.record(familiarRows, answer: answer, optionCount: 4)
        exam.record(examRows, answer: answer, optionCount: 4)
        seen.record(exposed, answer: answer, optionCount: 4)
        unseen.record(fresh, answer: answer, optionCount: 4)
        if !scope.isEmpty {
            let same = exposed.contains(answer) ? exposed : fresh
            let matches = examRows.filter(same.contains).count
            if matches < 2 { singleInExam += 1 }
            intersection += 1 / Double(max(1, matches))
        }
        let initials = Set(labels.map { $0.first(where: \.isLetter) })
        var meanings = Set<String>()
        if familiarRows.count != 4 || (!scope.isEmpty && examRows.count < 3)
            || (question.direction == .chineseToEnglish && ![1, 4].contains(initials.count))
            || question.options.contains(where: { $0.choicePool != question.entry.choicePool }) {
            violations += 1
        }
        for option in question.options {
            let parts = option.choiceMeanings
            if !meanings.isDisjoint(with: parts) { violations += 1 }
            meanings.formUnion(parts)
        }
    }
}

private func checkFamiliarity(_ catalog: Catalog, paused: Set<Exercise.QuestionID>) throws {
    let heads = catalog.words.filter { catalog.dictionary[$0.id]?.senses.first?.id == $0.id }
        .sorted { $0.word.lowercased() < $1.word.lowercased() }
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    var failed = false
    for size in [10, 20, 50, 200, 1000] where size <= heads.count {
        for concentrated in [false, true] {
            for direction in [Exercise.Direction.chineseToEnglish, .englishToChinese] {
                var cases: [(practiced: Int, exam: Bool, lookup: Bool)] = []
                if size >= 20 {
                    cases.append((0, true, false))
                    cases += [10, 30, 100, 300].filter { $0 <= size }.map { ($0, false, false) }
                    cases.append((size - 1, true, false))
                    cases.append((size / 2, true, false))
                }
                if size <= 50, heads.count >= 50 { cases.append((size, false, true)) }
                for (practiced, hasExam, lookup) in cases {
                    var score = FamiliarScore()
                    for seed in 0..<(concentrated ? 1 : 8) {
                        var random = SampleRandom(state: UInt64(20261222 + seed))
                        let sample = concentrated ? heads : heads.shuffled(using: &random)
                        let entries = Array(sample.prefix(size))
                        let pool = hasExam ? Array(sample.prefix(1000)) : entries
                        var memory = MemoryModel()
                        memory.simulation = true
                        let lookedUp = lookup ? sample.prefix(50).flatMap { catalog.dictionary[$0.id]!.senses.map(\.study) } : []
                        for entry in lookedUp { memory.expose(entry.id, at: date) }
                        for entry in entries.prefix(practiced) {
                            memory.review(entry.id, direction: direction, correct: true, at: date, day: date, eligible: false)
                        }
                        func label(_ w: StudyWord) -> String {
                            (direction == .chineseToEnglish ? w.word : w.meaning).lowercased()
                        }
                        let known = Set((lookup ? lookedUp : pool).map(label))
                        let scope = hasExam ? Set(entries.map(label)) : []
                        let examIDs = hasExam ? Set(entries.map(\.id)) : []
                        let practicedSenses = Set(entries.prefix(practiced).map(\.id))
                        let exposed = Set(entries.prefix(practiced).map(label))
                        let exam = StudyExam(id: UUID(), name: "QA42", deadline: date.addingTimeInterval(86400),
                                             timeZoneID: "UTC", items: entries.map { ExamItem(term: $0.word, wordID: $0.id) })
                        let candidates = Exercise.Candidates(catalog: catalog, enrolled: Set(pool.map(\.id)),
                            exams: hasExam ? [exam] : [], memory: memory, at: date)
                        let snapshot = candidates.snapshot(memory: memory, at: date)
                        for entry in entries {
                            for step in 0..<8 {
                                let question = Exercise.make(entry: entry, words: catalog.words, step: step, paused: paused,
                                    mode: .choice, direction: direction, cache: catalog.optionCache, scope: snapshot)
                                if question.mode != .card { try checkChoices(question, catalog: catalog) }
                                score.record(question, known: known, scope: scope, practicedLabels: exposed,
                                             examIDs: examIDs, practicedSenses: practicedSenses)
                            }
                        }
                    }
                    let n = Double(max(1, score.choices))
                    func pct(_ value: Double) -> String { String(format: "%.2f%%", 100 * value / n) }
                    // Repeating a target for eight rotations does not make eight independent samples.
                    let enough = score.practicedIDs.count + score.freshIDs.count >= 200
                    let conditional = (score.practicedIDs.count >= 200 && score.onSeen > 0.28 * Double(score.practiced))
                        || (score.freshIDs.count >= 200 && score.onFresh > 0.28 * Double(score.unpracticed))
                    let exceeds = score.violations > 0 || score.only > 0 || score.isolated > 0 || score.reversed > 0
                        || score.singleInExam > 0 || conditional || (size >= 200 && score.choices == 0)
                        || score.familiar.expectedCorrect > n * 0.25
                        || (score.choices >= 200 && score.exam.expectedCorrect > n * 0.28)
                        || (enough && max(score.seen.expectedCorrect, score.unseen.expectedCorrect, score.intersection) > n * 0.28)
                    failed = failed || exceeds
                    let line = "QA42 \(concentrated ? "集中" : "隨機") \(direction.rawValue) \(size) 字，已練 \(practiced)："
                        + "選擇 \(score.choices)/\(score.attempts)，眼熟 \(pct(score.familiar.expectedCorrect))，唯一 \(score.only)，"
                        + (hasExam ? "同考 \(pct(score.exam.expectedCorrect))，交集 \(pct(score.intersection))，交集唯一 \(score.singleInExam)，" : "")
                        + (lookup ? "查過 50 字，" : "")
                        + "選練過 \(pct(score.seen.expectedCorrect))，選沒練過 \(pct(score.unseen.expectedCorrect))，"
                        + String(format: "限各自為正解 %.2f%%/%.2f%%，", 100 * score.onSeen / Double(max(1, score.practiced)),
                                 100 * score.onFresh / Double(max(1, score.unpracticed)))
                        + "唯一練過 \(score.isolated)/\(score.practiced)，唯一沒練過 \(score.reversed)/\(score.unpracticed)，違規 \(score.violations)\(exceeds ? "，超標" : "")\n"
                    try FileHandle.standardError.write(contentsOf: Data(line.utf8))
                }
            }
        }
    }
    if failed { throw SurfaceClueFailure() }
}

private func reportClues(directions: [Exercise.Direction], totals: [String: Totals],
                         scores: [Exercise.Direction: [SurfaceClue: ClueScore]], choiceCount: Int) throws {
    let minimumQuestions = 200
    let chance = 1.0 / Double(choiceCount)
    let limit = chance + 0.10
    func percent(_ rate: Double) -> String { String(format: "%.2f%%", rate * 100) }
    func report(_ line: String) throws {
        try FileHandle.standardError.write(contentsOf: Data((line + "\n").utf8))
    }
    try report("QA42 選擇題表面線索：隨機基準 \(percent(chance))，每方向至少 \(minimumQuestions) 題且超過 \(percent(limit)) 才報錯。無線索均猜，平手在候選項中均猜。")
    var failed = false
    for direction in directions {
        let questions = totals[direction.rawValue]?.choices ?? 0
        let sampleNote = questions < minimumQuestions ? "（樣本不足，不判定）" : ""
        var results = [String]()
        for clue in SurfaceClue.applicable(to: direction) {
            guard let score = scores[direction]?[clue] else { continue }
            let rate = score.expectedCorrect / Double(questions)
            let exceeds = questions >= minimumQuestions && rate > limit
            failed = failed || exceeds
            let flag = exceeds ? "，超標" : ""
            results.append("\(clue.rawValue) \(percent(rate))（縮小範圍 \(score.narrowed) 題\(flag)）")
        }
        try report("\(direction.rawValue) \(questions) 題\(sampleNote)：\(results.isEmpty ? "無選擇題" : results.joined(separator: "、"))")
    }
    if failed { throw SurfaceClueFailure() }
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
