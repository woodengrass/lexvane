import Foundation
import Synchronization

enum ChoiceSpelling: Hashable {
    case word, capitalizedWord, abbreviation, capitalizedAbbreviation, uppercaseAbbreviation

    init(_ spelling: String) {
        // Unit symbols and time labels stay in lowercase even on their own.
        if Self.lowercaseAbbreviations.contains(spelling) {
            self = .abbreviation
            return
        }
        let capitalized = spelling.first(where: \.isLetter)?.isUppercase == true
        guard !spelling.contains(where: \.isWhitespace) else {
            self = capitalized ? .capitalizedWord : .word
            return
        }
        let letters = spelling.filter { $0.isASCII && $0.isLetter }
        let hasDigit = spelling.contains { $0.isASCII && $0.isNumber }
        if !letters.isEmpty && letters.allSatisfy(\.isUppercase) && (letters.count >= 2 || hasDigit) {
            self = .uppercaseAbbreviation
        } else if letters.filter(\.isUppercase).count >= 2 || (letters.count >= 2 && spelling.hasSuffix(".")) {
            self = capitalized ? .capitalizedAbbreviation : .abbreviation
        } else {
            self = capitalized ? .capitalizedWord : .word
        }
    }

    private static let lowercaseAbbreviations: Set<String> = ["am", "pm", "km", "kg", "cm", "mm", "mph"]

    var withoutInitialCase: Self {
        switch self {
        case .capitalizedWord: .word
        case .capitalizedAbbreviation: .abbreviation
        default: self
        }
    }

    var capitalizedPeer: Self? {
        switch self {
        case .word: .capitalizedWord
        case .abbreviation: .capitalizedAbbreviation
        default: nil
        }
    }
}

struct ChoicePool: Hashable {
    let part: String
    let spelling: ChoiceSpelling
}

extension StudyWord {
    // Use one shared grammatical role for the whole question. An annotated
    // noun belongs to a different spelling (adjust → adjustment).
    var choicePart: String {
        guard partOfSpeech.contains("・") else { return partOfSpeech }
        return partOfSpeech.split(separator: "・").first { !$0.contains("（") }.map(String.init) ?? partOfSpeech
    }

    var choicePool: ChoicePool { .init(part: choicePart, spelling: .init(word)) }

    var choiceMeanings: [String] {
        // Ignore usage notes wherever they occur, including their internal
        // punctuation. The remaining text is what two options can share.
        var depth = 0
        let text = meaning.unicodeScalars.filter { scalar in
            switch scalar {
            case "（", "(": depth += 1; return false
            case "）", ")":
                if depth > 0 { depth -= 1 }
                return false
            default: return depth == 0
            }
        }
        return text.split { ";；、，,／/\n".unicodeScalars.contains($0) }.compactMap {
            var gloss = String($0)
            if $0.contains(where: { "…⋯‥.．".unicodeScalars.contains($0) }) {
                gloss = gloss.replacingOccurrences(of: #"[…⋯‥]|[.．]{2,}"#, with: "", options: .regularExpression)
            }
            gloss = gloss.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if gloss.hasSuffix("的"), gloss.count > 1 { gloss.removeLast() }
            // 有傳染性 and 會傳染 describe the same property.
            if gloss.hasPrefix("有"), gloss.hasSuffix("性"), gloss.count >= 4 {
                gloss = "會" + gloss.dropFirst().dropLast()
            }
            return gloss.isEmpty ? nil : gloss
        }
    }
}

struct Exercise: Codable, Equatable {
    static let firstScorePracticeLimit = 4

    enum Mode: String, Codable { case card, choice, delayed }
    enum Direction: String, Codable { case englishToChinese, chineseToEnglish }

    let entry: StudyWord
    let mode: Mode
    let direction: Direction
    let options: [StudyWord]

    struct QuestionID: Hashable, Codable {
        let entryID: String
        let direction: Direction
        let optionIDs: Set<String>
    }

    var questionID: QuestionID {
        QuestionID(entryID: entry.id, direction: direction, optionIDs: Set(options.map(\.id)))
    }

    // A saved question may now have different labels on either side.
    func unambiguous(in catalog: Catalog) -> Bool {
        guard mode != .card else { return true }
        let index = catalog.optionCache.index(for: catalog.words)
        guard let target = index.positions[entry.id], !index.options[target].revealsAnswer,
              questionID.optionIDs.contains(entry.id), questionID.optionIDs.count == options.count else { return false }
        let rows = options.compactMap { index.positions[$0.id] }
        let english = direction == .chineseToEnglish
        return rows.count == options.count && rows.indices.allSatisfy { i in
            rows[..<i].allSatisfy { j in
                index.compatible(rows[i], j, english: english, distractors: rows[i] != target && j != target)
            }
        }
    }

    var prompt: String {
        direction == .englishToChinese ? entry.word : entry.meaning
    }

    func label(for option: StudyWord) -> String {
        direction == .englishToChinese ? option.meaning : option.word
    }

    static func initialMix(step: Int) -> (mode: Mode, direction: Direction) {
        // Rotate each block of three, including larger blocks divisible by three.
        var rotation = 0
        var block = step
        while block > 0 {
            rotation += block % 3
            block /= 3
        }
        let mode = [Mode.card, .choice, .delayed][rotation % 3]
        let reverse = (step % 2 + (step / 6).nonzeroBitCount) % 2 == 1
        return (mode, reverse ? .chineseToEnglish : .englishToChinese)
    }

    /// Count new presentations from zero, keeping the same step on resume.
    static func make(entry: StudyWord, words: [StudyWord], step: Int, seed: UInt64 = 0, choiceCount: Int = 4,
                     paused: Set<QuestionID> = [], mode: Mode? = nil, direction: Direction? = nil,
                     cache: OptionCache? = nil, scope: Scope? = nil) -> Exercise {
        let mode = mode ?? initialMix(step: step).mode
        let direction = direction ?? initialMix(step: step).direction
        let card = Exercise(entry: entry, mode: .card, direction: direction, options: [])
        guard mode != .card else { return card }
        return select(entry: entry, words: words, step: step, seed: seed,
            choiceCount: choiceCount, direction: direction, cache: cache, scope: scope, personalize: true) { _, _, indices, random in
            var options = [entry]
            options.reserveCapacity(choiceCount)
            for i in indices { options.append(words[i]) }
            options.shuffle(using: &random)
            let question = Exercise(entry: entry, mode: mode, direction: direction, options: options)
            return !paused.isEmpty && paused.contains(question.questionID) ? nil : question
        } ?? card
    }

    // A safe rotation suffices for the length estimate. If it fails, planning
    // and presentation use the same familiarity search and card fallback.
    static func choiceLength(entry: StudyWord, words: [StudyWord], step: Int, choiceCount: Int,
                             direction: Direction, cache: OptionCache, scope: Scope? = nil) -> Int? {
        select(entry: entry, words: words, step: step, seed: 0,
               choiceCount: choiceCount, direction: direction, cache: cache, scope: scope) { index, target, indices, _ in
            let english = direction == .chineseToEnglish
            var length = english ? target.englishLength : target.chineseLength
            for i in indices {
                length += english ? index.options[i].englishLength : index.options[i].chineseLength
            }
            return length
        }
    }

    // SplitMix64 keeps sampling and the final shuffle reproducible across launches.
    fileprivate struct Generator: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    private static func select<Result>(entry: StudyWord, words: [StudyWord], step: Int, seed: UInt64,
                                       choiceCount: Int, direction: Direction, cache: OptionCache?, scope: Scope?,
                                       personalize: Bool = false,
                                       _ result: (OptionIndex, Option, UnsafeBufferPointer<Int>, inout Generator) -> Result?)
        -> Result? {
        guard choiceCount >= 2, words.count >= choiceCount - 1 else { return nil }

        let exam = scope.flatMap { current in
            current.candidates.exams[entry.id]?.first { $0.deadline > current.date }?.index
        }
        let familiar = scope?.candidates.familiar ?? cache?.index(for: words) ?? OptionIndex(words)
        let index = exam ?? familiar
        let entryPool = entry.choicePool
        if let capitalized = entryPool.spelling.capitalizedPeer,
           familiar.byPool[ChoicePool(part: entryPool.part, spelling: capitalized)] != nil {
            // Preserve the original lowercase draw whenever it already has no case clue.
            let previousFamiliar = familiar.withoutInitialCase()
            let previousExam = exam?.withoutInitialCase()
            if let previous = draw(entry: entry, words: words, step: step, seed: seed, choiceCount: choiceCount,
                                   direction: direction, index: previousExam ?? previousFamiliar,
                                   familiar: previousFamiliar, exam: previousExam, scope: scope, personalize: personalize,
                                   { _, target, indices, random -> Result? in
                guard indices.allSatisfy({ index.options[$0].spelling == entryPool.spelling }) else { return nil }
                return result(index, target, indices, &random)
            }) {
                return previous
            }
        }
        return draw(entry: entry, words: words, step: step, seed: seed, choiceCount: choiceCount, direction: direction,
                    index: index, familiar: familiar, exam: exam, scope: scope, personalize: personalize, result)
    }

    private static func draw<Result>(entry: StudyWord, words: [StudyWord], step: Int, seed: UInt64,
                                     choiceCount: Int, direction: Direction, index: OptionIndex,
                                     familiar: OptionIndex, exam: OptionIndex?, scope: Scope?, personalize: Bool,
                                     _ result: (OptionIndex, Option, UnsafeBufferPointer<Int>, inout Generator) -> Result?)
        -> Result? {
        guard let pool = index.pool(for: entry), pool.count >= choiceCount - 1 else { return nil }
        let target: Option
        let related: ArraySlice<Int>
        let position = index.positions[entry.id]
        let catalogRow = position.flatMap { words[$0] == entry ? $0 : nil }
        if scope != nil && catalogRow == nil { return nil }
        if let i = catalogRow {
            target = index.options[i]
            related = index.neighbors[target.related]
        } else {
            let keys = Keys(entry)
            target = keys.option
            related = index.related(to: keys)[...]
        }
        guard target.valid, !target.revealsAnswer else { return nil }

        // Swift's hashValue changes between launches.
        var id = entry.id
        let hash = id.withUTF8 { buffer in
            var hash: UInt64 = 14695981039346656037
            for byte in buffer { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
            return hash
        }
        var random = Generator(state: hash &+ seed)
        random.state = random.next() ^ UInt64(step)
        let english = direction == .chineseToEnglish
        let length = english ? target.englishLength : target.chineseLength
        return withUnsafeTemporaryAllocation(of: Int.self, capacity: choiceCount - 1) { selected in
            func finish(_ count: Int) -> Result? {
                if let scope, let row = catalogRow {
                    let practice = scope.practiceState(row, english: english)
                    let complete = count == selected.count && selected.allSatisfy { scope.available($0, in: index) }
                    let safe = complete && selected.allSatisfy { scope.practiceState($0, english: english) == practice }
                        && scope.balanced(row, peers: selected)
                    if personalize || !safe,
                       let peers = scope.personalized(row, count: choiceCount, direction: direction, index: index, random: random),
                       let preferred = peers.withUnsafeBufferPointer({ result(index, target, $0, &random) }) {
                        return preferred
                    }
                    if !safe {
                        guard let group = scope.match(row, index: familiar, pool: pool, exam: exam, direction: direction,
                                                      practice: practice, count: selected.count, random: &random) else { return nil }
                        for slot in selected.indices { selected[slot] = group[slot] }
                    }
                } else if count != selected.count { return nil }
                return result(index, target, UnsafeBufferPointer(selected), &random)
            }
            if english, let row = catalogRow,
               let group = index.mixedGroup(row, choiceCount: choiceCount, step: step, seed: seed, hash: hash) {
                var slot = 0
                for i in group where i != row {
                    selected[slot] = i
                    slot += 1
                }
                return finish(slot)
            }
            var count = 0
            var matchLength = true
            func eligible(_ i: Int) -> Bool {
                if let row = catalogRow {
                    guard index.compatible(i, row, english: english) else { return false }
                } else {
                    let option = index.options[i]
                    guard option.valid, option.id != position,
                          target.excluded?.contains(words[i].id) != true,
                          option.excluded?.contains(entry.id) != true else { return false }
                    for neighbor in index.neighbors[option.related] where related.contains(neighbor) { return false }
                    if english {
                        for other in related where words[other].word.caseInsensitiveCompare(entry.word) == .orderedSame {
                            if index.spellingsOverlap(i, other) { return false }
                        }
                    }
                }
                for slot in 0..<count {
                    let other = selected[slot]
                    if !index.compatible(i, other, close: english && matchLength, english: english, distractors: true) { return false }
                }
                return true
            }
            let otherInitials = pool.english.count - (pool.english[target.initial] == nil ? 0 : 1)
            func sample(_ rows: [Int], distinctInitials: Bool = false, limit: Int? = nil) -> Bool {
                // Lazy Fisher-Yates: touch only the slots drawn, even for common lengths.
                var swaps = [Int: Int]()
                for last in rows.indices.reversed() {
                    let slot = Int.random(in: 0...last, using: &random)
                    let i = rows[swaps[slot] ?? slot]
                    swaps[slot] = swaps[last] ?? last
                    let option = index.options[i]
                    if let limit, abs(option.englishLength - length) > limit { continue }
                    if distinctInitials && (option.initial == target.initial ||
                        selected.prefix(count).contains(where: { index.options[$0].initial == option.initial })) {
                        continue
                    }
                    let candidate: Int
                    if english, scope == nil, let senses = option.spellingSenses {
                        let start = Int.random(in: senses.indices, using: &random)
                        guard let match = senses[start...].first(where: eligible) ?? senses[..<start].first(where: eligible)
                        else { continue }
                        candidate = match
                    } else {
                        guard eligible(i) else { continue }
                        candidate = i
                    }
                    selected[count] = candidate
                    count += 1
                    if count == selected.count || (distinctInitials && count == otherInitials) { return true }
                }
                return false
            }
            func fill(_ bands: [OptionIndex.Band], distinctInitials: Bool = false, limit: Int? = nil) {
                if let band = bands.first(where: { $0.range.contains(length) }) {
                    if let peers = band.bySenseCount[target.spellingSenses?.count ?? 1], sample(peers) { return }
                    if sample(band.rows, distinctInitials: distinctInitials) { return }
                }
                let others = bands.filter { !$0.range.contains(length) && $0.distance(to: length) <= (limit ?? .max) }
                // At equal distance, favor a band that can supply the remaining slots together.
                for band in others.sorted(by: { $0.priority(for: length) < $1.priority(for: length) }) {
                    if sample(band.rows, distinctInitials: distinctInitials, limit: limit) { return }
                }
            }
            if let matches = english ? pool.english[target.initial] : pool.chinese[target.hasSemicolon] {
                fill(matches, limit: english ? OptionIndex.lengthTolerance : nil)
            }
            if count < selected.count, english, let row = catalogRow,
               let same = index.sameInitial(row, pool: pool, choiceCount: choiceCount) {
                for slot in selected.indices { selected[slot] = same[slot + 1] }
                count = selected.count
            }
            if count < selected.count {
                matchLength = false
                // If the same-initial group is too small, use different initials throughout
                // so even a lone matching pair doesn't identify the answer pair.
                let mixed = english ? pool.allEnglish : pool.allChinese
                if english && (otherInitials >= selected.count || (count == 0 && otherInitials > 1)) {
                    count = 0
                    fill(mixed, distinctInitials: true)
                }
                if count < selected.count, english, scope != nil {
                    count = 0
                    if let bands = pool.english[target.initial] { fill(bands) }
                } else if count < selected.count { fill(mixed) }
            }
            return finish(count)
        }
    }

    // Membership changes much less often than practice. Keep the bands and
    // eight rotations, and read practice from the caller's frozen memory.
    struct Candidates: Sendable {
        fileprivate let familiar: OptionIndex
        fileprivate var exams = [String: [(deadline: Date, index: OptionIndex)]]()
        private let enrolled: Set<String>
        let expires: Date

        init(catalog: Catalog, enrolled: Set<String>, exams: [StudyExam], memory: borrowing MemoryModel, at date: Date) {
            self.enrolled = enrolled
            let full = catalog.optionCache.index(for: catalog.words)
            var ids = enrolled
            var expiry = exams.lazy.map(\.deadline).filter { $0 > date }.min() ?? Date.distantFuture
            for (id, exposure) in memory.exposures where !enrolled.contains(id) {
                let until = exposure.addingTimeInterval(90 * 86400)
                if until > date {
                    ids.insert(id)
                    expiry = min(expiry, until)
                }
            }
            expires = expiry
            familiar = catalog.optionCache.subset(full, ids: ids)
            for exam in exams.sorted(by: { ($0.deadline, $0.id.uuidString) < ($1.deadline, $1.id.uuidString) }) {
                let members = Set(exam.items.compactMap(\.wordID)).intersection(enrolled)
                let index = members == ids ? familiar : catalog.optionCache.subset(full, ids: members)
                for id in members { self.exams[id, default: []].append((exam.deadline, index)) }
            }
        }

        func snapshot(memory: borrowing MemoryModel, at date: Date) -> Scope {
            Scope(candidates: self, date: date, memory: copy memory)
        }

        fileprivate func available(_ row: Int, at date: Date, exposures: [String: Date]) -> Bool {
            if date < expires { return true }
            let id = familiar.words[row].id
            return enrolled.contains(id) || exposures[id].map { date.timeIntervalSince($0) < 90 * 86400 } == true
        }
    }

    struct Scope: Sendable {
        fileprivate let candidates: Candidates
        fileprivate let date: Date
        fileprivate let memory: MemoryModel

        fileprivate func available(_ row: Int, in index: OptionIndex) -> Bool {
            // Newly enrolled capitalized words enter the pool after the learner sees them.
            if index.options[row].spelling == .capitalizedWord && memory.exposures[index.words[row].id] == nil {
                return false
            }
            return candidates.available(row, at: date, exposures: memory.exposures)
        }

        // A different sense may display the same word or gloss. A matching
        // peer must agree both on the actual sense and on the visible label.
        fileprivate enum PracticeState { case practiced, otherSense, fresh }

        fileprivate func practiceState(_ row: Int, english: Bool) -> PracticeState {
            guard !memory.practiceCounts.isEmpty else { return .fresh }
            let index = candidates.familiar
            func seen(_ i: Int) -> Bool { memory.practiceCounts[index.words[i].id] != nil }
            if seen(row) { return .practiced }
            let option = index.options[row]
            let peers = english ? option.sameWord : option.sameMeaning
            return peers?.contains(where: seen) == true ? .otherSense : .fresh
        }

        private struct Experience {
            static let establishedPractice = 2
            static let separation = 4.0
            let count: Double
            let age: Double
            let established: Bool

            // A fourfold separation makes a single option stand apart. Treat
            // no practice like one practice for this comparison. The visible
            // effect of extra practice tapers once all the words are familiar.
            static func balanced(_ a: Self, _ b: Self, _ c: Self, _ d: Self) -> Bool {
                guard [a, b, c, d].count(where: { !$0.established }) != 1 else { return false }
                func paired(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Bool {
                    let low = min(a, b), high = max(a, b)
                    let otherLow = min(c, d), otherHigh = max(c, d)
                    let first = min(low, otherLow), second = min(max(low, otherLow), min(high, otherHigh))
                    let last = max(high, otherHigh), penultimate = max(min(high, otherHigh), max(low, otherLow))
                    return (first == second || second < separation * first)
                        && (last == penultimate || last < separation * penultimate)
                }
                // Missing exposure dates are not a recency rank. The practice
                // state rule already governs the first encounter.
                let allExposed = max(a.age, b.age, c.age, d.age).isFinite
                return paired(a.count, b.count, c.count, d.count) && (!allExposed || paired(a.age, b.age, c.age, d.age))
            }
        }

        private func experience(_ row: Int) -> Experience {
            let id = candidates.familiar.words[row].id
            let practices = memory.practiceCounts[id] ?? 0
            // Two rehearsals can lead to a first review even if all the
            // available peers have years of extra practice.
            let countCap = Int(Experience.separation) * Experience.establishedPractice - 1
            let count = Double(min(countCap, max(1, practices)))
            let age = memory.exposures[id].map { 1 + max(0, date.timeIntervalSince($0) / 86400) } ?? .infinity
            return Experience(count: count, age: age,
                              established: practices >= Experience.establishedPractice || memory.hasEstimatedRecall(id, at: date))
        }

        fileprivate func balanced(_ row: Int, peers: some Collection<Int>) -> Bool {
            guard peers.count == 3, !memory.practiceCounts.isEmpty else { return true }
            var i = peers.makeIterator()
            return Experience.balanced(experience(row), experience(i.next()!), experience(i.next()!), experience(i.next()!))
        }

        // Partition the sample including the answer. Taking the three nearest
        // neighbors of each answer separately makes a middle score a good guess.
        fileprivate func personalized(_ target: Int, count: Int, direction: Direction,
                                      index: OptionIndex, random: Generator) -> [Int]? {
            let reverse: Direction = direction == .englishToChinese ? .chineseToEnglish : .englishToChinese
            func familiarity(_ row: Int) -> (score: Double, scored: Bool, awaitingScore: Bool)? {
                let id = index.words[row].id
                guard let practices = memory.practiceCounts[id] else { return nil }
                let age = 1 + max(0, date.timeIntervalSince(memory.exposures[id] ?? date) / 86400)
                let rate = Double(practices) / age
                // Let practice and recency break close ties without outweighing
                // a ten-point recall gap. When one direction hasn't been tested,
                // the other direction still tells us how familiar it looks.
                let asked = memory.estimatedRecall(id, direction: direction, at: date)
                let reviewed = asked ?? memory.estimatedRecall(id, direction: reverse, at: date)
                // A word repeatedly shown as a card must be able to enter the
                // choice pool and get its first review. Use this prior only to
                // construct choices; it isn't evidence of recall.
                if let p = reviewed ?? (practices >= Experience.establishedPractice
                    ? FSRS6.baseline.probability(stability: Double(Experience.establishedPractice), days: age - 1) : nil) {
                    let awaitingScore = asked == nil && practices <= Exercise.firstScorePracticeLimit && age <= 4
                    return (p + 0.08 * rate / (1 + rate), true, awaitingScore)
                }
                return (0.05 * log2(rate), false, false)
            }
            guard let answer = familiarity(target) else { return nil }
            let pool = index.pool(for: index.words[target])!
            let english = direction == .chineseToEnglish
            func length(_ row: Int) -> Int {
                english ? index.options[row].englishLength : index.options[row].chineseLength
            }
            // Shift shared length boundaries, preserving the full spread limit.
            var draw = Generator(state: ~random.state)
            let width = OptionIndex.lengthTolerance + 1
            let offset = Int.random(in: 0..<width, using: &draw)
            let start = length(target) - (length(target) + offset) % width
            let range = start...(start + width - 1)
            let bands = english ? pool.englishSenses : pool.allChinese
            var rows = bands.filter { range.overlaps($0.range) }.flatMap(\.rows)
            var sample = [(row: target, score: answer.score, awaitingScore: answer.awaitingScore)]
            for last in rows.indices.reversed() {
                rows.swapAt(last, Int.random(in: 0...last, using: &draw))
                let i = rows[last]
                guard i != target, range.contains(length(i)),
                      available(i, in: index),
                      let peer = familiarity(i), peer.scored == answer.scored else { continue }
                sample.append((i, peer.score, peer.awaitingScore))
                // Bound sorting work even for the most common noun lengths.
                if sample.count == 128 { break }
            }
            guard sample.count > count else { return nil }
            sample.sort { $0.score < $1.score }
            if !answer.scored && sample.last!.score - sample.first!.score < 0.1 { return nil }
            // Leave spare members for rotation; split smaller groups only
            // across a substantial gap and only if both can supply a question.
            let size = min(Int.random(in: (2 * count)...(3 * count), using: &draw),
                           max(count + 1, sample.count / 2))
            var low = 0, high = sample.count
            for i in count..<sample.count {
                let left = i - low, right = sample.count - i
                let gap = sample[i].score - sample[i - 1].score
                guard min(left, right) >= count, gap >= 0.1 || gap > 0 && min(left, right) >= size else { continue }
                if sample[low..<i].contains(where: { $0.row == target }) {
                    high = i
                    break
                }
                low = i
            }
            let peers = sample[low..<high].map(\.row).shuffled(using: &draw)
            func includeWaitingPeer(_ rows: [Int]) -> [Int] {
                // Earlier first reviews also make young words appear as
                // answers more often. Occasionally include a compatible
                // young word in a regular question, keeping the same checks.
                guard count == 4,
                      memory.practiceCounts[index.words[target].id, default: 0] > Exercise.firstScorePracticeLimit else {
                    return rows
                }
                let waiting = sample.filter { $0.awaitingScore && abs($0.score - answer.score) <= 0.2 }.map(\.row)
                guard !waiting.isEmpty, !waiting.contains(where: rows.contains), draw.next() % 12 == 0 else { return rows }
                for i in waiting where index.compatible(i, target, english: english) {
                    for slot in rows.indices {
                        var choices = rows
                        choices[slot] = i
                        if english {
                            let initials = Set(([target] + choices).map { index.options[$0].initial })
                            if initials.count != 1 && initials.count != count { continue }
                        }
                        guard rows.indices.allSatisfy({ offset in
                            offset == slot || index.compatible(i, rows[offset], english: english, distractors: true)
                        }), balanced(target, peers: choices) else { continue }
                        return choices
                    }
                }
                return rows
            }
            var selected = [Int]()
            for same in [true, false] {
                selected.removeAll(keepingCapacity: true)
                for i in peers where i != target {
                    let initial = index.options[i].initial
                    if english && ((initial == index.options[target].initial) != same ||
                        !same && selected.contains(where: { index.options[$0].initial == initial })) { continue }
                    guard index.compatible(i, target, english: english),
                          selected.allSatisfy({ index.compatible(i, $0, english: english, distractors: true) }) else { continue }
                    selected.append(i)
                    if selected.count == count - 1 {
                        if balanced(target, peers: selected) { return includeWaitingPeer(selected) }
                        selected.removeLast()
                    }
                }
                if !english { break }
            }
            return nil
        }

        // Search only when the usual rotation cannot supply a matching set.
        // At most one slot may come from outside the exam. The answer
        // must have a practice peer inside the exam even then.
        fileprivate func match(_ row: Int, index: OptionIndex, pool: OptionIndex.Pool, exam: OptionIndex?, direction: Direction, practice: PracticeState,
                                count: Int, random: inout Generator) -> [Int]? {
            let options = index.options
            let target = options[row]
            let english = direction == .chineseToEnglish
            let length = english ? target.englishLength : target.chineseLength
            let all = index.pool(for: index.words[row])!
            let inside = exam == nil ? nil : Set(pool.rows)
            var matching = [Int](), other = [Int]()
            var initials = Set<Character?>()
            var experiences = [Int: Experience]()
            let answer = experience(row)
            var matchingInside = 0
            let bands = english ? all.englishSenses : all.allChinese
            for band in bands.sorted(by: { $0.priority(for: length) < $1.priority(for: length) }) {
                for i in band.rows.shuffled(using: &random) {
                    guard i != row, available(i, in: index),
                          index.compatible(i, row, english: english) else { continue }
                    if count == 3 { experiences[i] = experience(i) }
                    if practiceState(i, english: english) == practice {
                        matching.append(i)
                        if inside?.contains(i) != false { matchingInside += 1 }
                    } else { other.append(i) }
                    if english { initials.insert(options[i].initial) }
                }
            }
            guard matchingInside > 0 else { return nil }
            func canPair(_ peers: some Collection<Experience>) -> Bool {
                // If even the entire pool cannot pair the answer's extreme,
                // combinations of three rows cannot fix it.
                guard answer.established || peers.contains(where: { !$0.established }),
                      peers.contains(where: { $0.count < Experience.separation * answer.count }),
                      peers.contains(where: { answer.count < Experience.separation * $0.count }) else { return false }
                return !answer.age.isFinite || peers.contains(where: { !$0.age.isFinite })
                    || (peers.contains(where: { $0.age < Experience.separation * answer.age })
                        && peers.contains(where: { answer.age < Experience.separation * $0.age }))
            }
            if count == 3 && !canPair(experiences.values) { return nil }
            initials.remove(target.initial)
            var result = [Int]()
            func attempt(_ required: Int, _ supplement: Int, _ same: Bool, _ close: Bool) -> Bool {
                func eligible(_ i: Int) -> Bool {
                    if supplement == 0 && inside?.contains(i) == false { return false }
                    let candidate = options[i]
                    if english && (candidate.initial == target.initial) != same { return false }
                    let n = english ? candidate.englishLength : candidate.chineseLength
                    return !close || abs(n - length) <= OptionIndex.lengthTolerance
                }
                let matches = matching.filter(eligible)
                let rest = required < count ? other.filter(eligible) : []
                guard matches.count >= required, rest.count >= count - required else { return false }
                if count == 3 && !canPair((matches + rest).lazy.map { experiences[$0]! }) { return false }

                func paired(_ lhs: Double, _ rhs: Double) -> Bool {
                    lhs < Experience.separation * rhs && rhs < Experience.separation * lhs
                }
                func offsets(_ rows: [Int], where test: (Experience) -> Bool) -> [Int] {
                    rows.indices.filter { experiences[rows[$0]].map(test) == true }
                }
                let unestablishedMatching = offsets(matches) { !$0.established }
                let unestablishedOther = offsets(rest) { !$0.established }
                let countMatching = offsets(matches) { paired($0.count, answer.count) }
                let countOther = offsets(rest) { paired($0.count, answer.count) }
                let ageMatching = offsets(matches) { !$0.age.isFinite || paired($0.age, answer.age) }
                let ageOther = offsets(rest) { !$0.age.isFinite || paired($0.age, answer.age) }
                func search(_ needed: Int, _ outside: Int, _ start: Int = 0) -> Bool {
                    if result.count == count {
                        return count != 3 || Experience.balanced(answer, experiences[result[0]]!,
                                                                  experiences[result[1]]!, experiences[result[2]]!)
                    }
                    let rows = needed > 0 ? matches : rest
                    let left = needed > 0 ? needed : count - result.count
                    guard rows.count - start >= left else { return false }
                    let range = start...(rows.count - left)
                    func tryCandidate(_ j: Int) -> Bool {
                        let i = rows[j], candidate = options[i]
                        let cost = inside?.contains(i) == false ? 1 : 0
                        if cost > outside { return false }
                        // An out-of-exam option is easy to eliminate. Only use one
                        // when every remaining distractor matches the answer's practice state.
                        if cost == 1 && needed > 0 && needed + result.count < count { return false }
                        if english && !same && result.contains(where: { options[$0].initial == candidate.initial }) { return false }
                        if close {
                            let n = english ? candidate.englishLength : candidate.chineseLength
                            if result.contains(where: {
                                abs(n - (english ? options[$0].englishLength : options[$0].chineseLength)) > OptionIndex.lengthTolerance
                            }) { return false }
                        }
                        guard result.allSatisfy({ index.compatible(i, $0, english: english, distractors: true) }) else { return false }
                        result.append(i)
                        if search(max(0, needed - 1), outside - cost, needed == 1 ? 0 : j + 1) { return true }
                        result.removeLast()
                        return false
                    }
                    if count == 3 && result.count == 2 {
                        let a = experiences[result[0]]!, b = experiences[result[1]]!
                        // The last slot may have to pair with an otherwise
                        // isolated option. Skip rows that cannot do that.
                        if [answer, a, b].count(where: { !$0.established }) == 1 {
                            return (needed > 0 ? unestablishedMatching : unestablishedOther).contains {
                                range.contains($0) && tryCandidate($0)
                            }
                        }
                        if !paired(a.count, answer.count) && !paired(b.count, answer.count) {
                            return (needed > 0 ? countMatching : countOther).contains { range.contains($0) && tryCandidate($0) }
                        }
                        if answer.age.isFinite && a.age.isFinite && b.age.isFinite
                            && !paired(a.age, answer.age) && !paired(b.age, answer.age) {
                            return (needed > 0 ? ageMatching : ageOther).contains { range.contains($0) && tryCandidate($0) }
                        }
                    }
                    return range.contains(where: tryCandidate)
                }
                return search(required, supplement)
            }
            for needed in stride(from: min(matching.count, count), through: 1, by: -1) {
                let canSupplement = exam != nil && count > 1 && needed >= count - 1 && matchingInside >= count - 1
                for outside in 0...(canSupplement ? 1 : 0) where needed <= matchingInside + outside {
                    for close in [true, false] {
                        if attempt(needed, outside, true, close) { return result }
                        if english && initials.count >= count && attempt(needed, outside, false, close) { return result }
                    }
                }
            }
            return nil
        }
    }

    // Retain the immutable array so a shared buffer identifies the exact catalog,
    // even if a later import reuses its version string.
    final class OptionCache: Sendable {
        private let stored = Mutex<OptionIndex?>(nil)
        private let subsets = Mutex([(base: OptionIndex, ids: Set<String>, index: OptionIndex)]())

        // Keep the last enrollment and exam bands across replans. Exposure is
        // read separately, never part of this cache or its rotation plans.
        fileprivate func subset(_ base: OptionIndex, ids: Set<String>) -> OptionIndex {
            if ids.count == base.positions.count && ids.allSatisfy({ base.positions[$0] != nil }) { return base }
            return subsets.withLock { recent in
                if let hit = recent.first(where: { $0.base === base && $0.ids == ids }) { return hit.index }
                let index = OptionIndex(base, ids: ids)
                if recent.count == 2 { recent.removeFirst() }
                recent.append((base, ids, index))
                return index
            }
        }

        fileprivate func index(for words: [StudyWord]) -> OptionIndex {
            stored.withLock { cached in
                if let cached, cached.words.count == words.count,
                   cached.words.withUnsafeBufferPointer({ previous in
                       words.withUnsafeBufferPointer { previous.baseAddress == $0.baseAddress }
                   }) { return cached }
                let index = OptionIndex(words)
                cached = index
                return index
            }
        }
    }

    fileprivate final class OptionIndex: Sendable {
        static let lengthTolerance = 2

        // Give multi-sense spellings a second chance without letting a long article
        // dominate. All senses remain available for compatibility checks.
        static func weighted(_ heads: [Int], options: [Option]) -> [Int] {
            heads + heads.filter { options[$0].spellingSenses != nil }
        }

        struct Band {
            // Four choices plus one alternative for the next presentation.
            private static let minimum = 5

            var range: ClosedRange<Int>
            var rows: [Int]
            var bySenseCount: [Int: [Int]] = [:]

            func distance(to length: Int) -> Int {
                max(range.lowerBound - length, length - range.upperBound)
            }

            func priority(for length: Int) -> (Int, Int) {
                (distance(to: length), -rows.count)
            }

            // Merge sparse neighboring lengths for every member of the band. Picking
            // the nearest three to each answer separately favors the middle length.
            static func group(_ rows: [Int], length: (Int) -> Int) -> [Band] {
                let grouped = Dictionary(grouping: rows, by: length)
                var bands: [Band] = []
                for n in grouped.keys.sorted() {
                    let members = grouped[n]!
                    if let last = bands.last, last.range.upperBound + 1 == n, n - last.range.lowerBound <= lengthTolerance,
                       last.rows.count < minimum || members.count < minimum {
                        bands[bands.count - 1].range = last.range.lowerBound...n
                        bands[bands.count - 1].rows.append(contentsOf: members)
                    } else {
                        bands.append(Band(range: n...n, rows: members))
                    }
                }
                return bands
            }

            // In a large pool, keep words with similar numbers of senses together.
            // Use shared groups here too, so a rare count isn't a tell on mixed questions.
            mutating func groupSpellings(_ options: [Option]) {
                func count(_ i: Int) -> Int { options[i].spellingSenses?.count ?? 1 }
                let heads = rows
                rows = weighted(heads, options: options)
                guard heads.count >= 2 * Self.minimum else { return }
                let families = Dictionary(grouping: heads, by: count)
                var groups: [[Int]] = []
                var pending: [Int] = []
                for n in families.keys.sorted() {
                    pending.append(contentsOf: families[n]!)
                    if pending.count >= Self.minimum {
                        groups.append(pending)
                        pending = []
                    }
                }
                guard groups.count > 1 else { return }
                groups[groups.count - 1].append(contentsOf: pending)
                for group in groups {
                    let members = weighted(group, options: options)
                    for i in group { bySenseCount[count(i)] = members }
                }
            }
        }

        struct Pool {
            let rows: [Int]
            var count: Int { rows.count }
            let english: [Character?: [Band]]
            let chinese: [Bool: [Band]]
            let allEnglish: [Band]
            let englishSenses: [Band]
            let allChinese: [Band]
        }

        let words: [StudyWord]
        let options: [Option]
        let byPool: [ChoicePool: Pool]
        let positions: [String: Int]
        let neighbors: [Int]
        private let forms, senses: [String: [Int]]
        private let matchingCase: Bool
        private let subset: (base: OptionIndex, ids: Set<String>)?
        private let original = Mutex<OptionIndex?>(nil)

        private static func poolKey(_ word: StudyWord, matchingCase: Bool) -> ChoicePool {
            let pool = word.choicePool
            return matchingCase ? pool : ChoicePool(part: pool.part, spelling: pool.spelling.withoutInitialCase)
        }

        func pool(for entry: StudyWord) -> Pool? { byPool[Self.poolKey(entry, matchingCase: matchingCase)] }

        func withoutInitialCase() -> OptionIndex {
            original.withLock { stored in
                if let stored { return stored }
                let index = if let subset {
                    OptionIndex(subset.base.withoutInitialCase(), ids: subset.ids)
                } else {
                    OptionIndex(words, matchingCase: false)
                }
                stored = index
                return index
            }
        }

        // English labels don't reveal which sense was sampled.
        func spellingsOverlap(_ i: Int, _ j: Int) -> Bool {
            func overlaps(_ sense: Int) -> Bool {
                let row = neighbors[options[sense].related]
                return options[j].sameWord?.contains(where: row.contains) ?? row.contains(j)
            }
            return options[i].sameWord?.contains(where: overlaps) ?? overlaps(i)
        }

        func compatible(_ i: Int, _ j: Int, close: Bool = false, english: Bool = true, distractors: Bool = false) -> Bool {
            let a = options[i], b = options[j]
            guard a.valid, b.valid, a.id != b.id, a.spelling == b.spelling,
                  !close || abs(a.englishLength - b.englishLength) <= Self.lengthTolerance,
                  a.excluded?.contains(words[j].id) != true, b.excluded?.contains(words[i].id) != true,
                  !english || !spellingsOverlap(i, j) else { return false }
            if !english && distractors { return !neighbors[a.related].contains(j) }
            // A shared neighbor can be another sense of either word.
            let other = neighbors[b.related]
            return !neighbors[a.related].contains(where: other.contains)
        }

        func sameInitial(_ row: Int, pool: Pool, choiceCount: Int) -> [Int]? {
            let target = options[row]
            guard let bands = pool.english[target.initial] else { return nil }
            for high in target.englishLength...(target.englishLength + Self.lengthTolerance) {
                let range = (high - Self.lengthTolerance)...high
                var group = [row]
                for band in bands where range.overlaps(band.range) {
                    for i in band.rows where range.contains(options[i].englishLength) {
                        if group.allSatisfy({ compatible(i, $0) }) {
                            group.append(i)
                            if group.count == choiceCount { return group }
                        }
                    }
                }
            }
            return nil
        }

        private typealias Groups = [Int: [Int]]
        private let plans = Mutex<[Int: [Groups]]>([:])

        func mixedGroup(_ row: Int, choiceCount: Int, step: Int, seed: UInt64, hash: UInt64) -> [Int]? {
            plans.withLock { cached in
                if cached[choiceCount] == nil { cached[choiceCount] = makeGroups(choiceCount) }
                let variants = cached[choiceCount]!
                // An odd stride visits all eight rotations without making every word
                // present the harder-to-fill groups on the same steps.
                let turn = UInt64(step) &* (hash | 1) &+ seed
                return variants[Int(turn % UInt64(variants.count))][row]
            }
        }

        // Reserve a turn as the answer for every member of a mixed set. A word
        // already booked at this step can take its turn in another rotation.
        private func makeGroups(_ choiceCount: Int) -> [Groups] {
            var variants = Array(repeating: Groups(), count: 8)
            for pool in byPool.values where pool.english.count >= choiceCount && pool.count >= 2 * choiceCount {
                let required = pool.rows.filter { sameInitial($0, pool: pool, choiceCount: choiceCount) == nil }
                guard !required.isEmpty else { continue }
                let requiredSet = Set(required)
                let demand = Dictionary(grouping: required) { options[$0].initial }.mapValues(\.count)
                func priority(_ i: Int) -> Int { requiredSet.contains(i) ? demand[options[i].initial]! : 0 }
                let byLength = Dictionary(grouping: pool.rows) { options[$0].englishLength }
                let supply = byLength.keys.reduce(into: [Int: Int]()) { counts, n in
                    let range = (n - Self.lengthTolerance)...(n + Self.lengthTolerance)
                    counts[n] = range.reduce(0) { $0 + (byLength[$1]?.count ?? 0) }
                }
                let sizes = byLength.mapValues { rows in
                    Dictionary(grouping: rows) { options[$0].initial }.mapValues { members in
                        Set(members.map { options[$0].spellingSenses?.first ?? $0 }).count
                    }
                }
                var uses = [Int: Int]()
                for variant in variants.indices {
                    var random = Generator(state: UInt64(variant))
                    let candidates = byLength.keys.sorted().reduce(into: [Int: [Int]]()) { result, length in
                        result[length] = byLength[length]!.shuffled(using: &random).sorted {
                            priority($0) > priority($1)
                        }
                    }
                    // A group can accommodate just one word per initial. Serve
                    // the busiest initials first, then the lengths with fewer peers.
                    let anchors = required.shuffled(using: &random).sorted {
                        let l = supply[options[$0].englishLength]!, r = supply[options[$1].englishLength]!
                        return priority($0) == priority($1) ? l < r : priority($0) > priority($1)
                    }
                    for row in anchors where variants[variant][row] == nil {
                        let length = options[row].englishLength
                        let lengths = byLength.keys.sorted { (abs($0 - length), $0) < (abs($1 - length), $1) }
                        var group = [row]
                        var repeated: [Int]?
                        // Compare visible labels: changing the sense behind a spelling
                        // doesn't give the learner a fresh set of choices.
                        func repeatsEveryTurn() -> Bool {
                            group.contains { i in
                                guard uses[i] == variants.count - 1 else { return false }
                                return variants.allSatisfy { turn in
                                    guard let previous = turn[i] else { return true }
                                    return previous.allSatisfy { old in
                                        group.contains { words[$0].word == words[old].word }
                                    }
                                }
                            }
                        }
                        func fill(_ rows: [Int], current: Bool, close: Bool = true) -> Bool {
                            for i in rows {
                                if current && variants[variant][i] != nil { continue }
                                if uses[i] == variants.count { continue }
                                guard group.allSatisfy({
                                    options[i].initial != options[$0].initial && compatible(i, $0, close: close)
                                }) else { continue }
                                group.append(i)
                                if group.count == choiceCount {
                                    if !repeatsEveryTurn() { return true }
                                    if repeated == nil { repeated = group }
                                    group.removeLast()
                                }
                            }
                            return false
                        }
                        let near = lengths.prefix { abs($0 - length) <= Self.lengthTolerance }
                        for n in near {
                            let rows = candidates[n]!.filter { (uses[$0] ?? 0) < variants.count }
                            let small = rows.filter { sizes[n]![options[$0].initial]! <= 2 * choiceCount }
                            if fill(small, current: true) { break }
                            if n == length, small.count < rows.count, fill(small, current: false) { break }
                            if fill(rows, current: true) { break }
                        }
                        if group.count < choiceCount {
                            for n in near { if fill(candidates[n]!, current: false) { break } }
                        }
                        // Keep a compatible close set if the only novel ones would
                        // increase the length spread.
                        if group.count < choiceCount, repeated == nil {
                            for n in lengths {
                                if fill(candidates[n]!, current: false, close: false) { break }
                            }
                        }
                        if group.count < choiceCount, let repeated { group = repeated }
                        if group.count == choiceCount {
                            for i in group {
                                let slot = variants[variant][i] == nil ? variant : variants.firstIndex { $0[i] == nil }!
                                variants[slot][i] = group
                                uses[i, default: 0] += 1
                            }
                        }
                    }
                }
            }
            return variants
        }

        func related(to key: Keys) -> [Int] {
            var result = Set<Int>()
            for form in key.forms { result.formUnion(forms[form] ?? []) }
            for sense in key.senses { result.formUnion(senses[sense] ?? []) }
            return Array(result)
        }

        init(_ base: OptionIndex, ids: Set<String>) {
            matchingCase = base.matchingCase
            subset = (base, ids)
            words = base.words
            options = base.options
            positions = base.positions
            neighbors = base.neighbors
            forms = base.forms
            senses = base.senses
            let rows = ids.compactMap { base.positions[$0] }.sorted()
            byPool = Self.pools(Dictionary(grouping: rows) {
                Self.poolKey(base.words[$0], matchingCase: base.matchingCase)
            }, options: base.options)
        }

        private static func pools(_ groups: [ChoicePool: [Int]], options: [Option]) -> [ChoicePool: Pool] {
            var pools = [ChoicePool: Pool]()
            for (key, rows) in groups {
                // English displays one label per spelling. Chinese displays the actual sense.
                var seen = Set<Int>()
                let heads = rows.filter { seen.insert(options[$0].spellingSenses?.first ?? $0).inserted }
                func english(_ members: [Int]) -> [Band] { Band.group(members) { options[$0].englishLength } }
                func chinese(_ members: [Int]) -> [Band] { Band.group(members) { options[$0].chineseLength } }
                let formats = Dictionary(grouping: rows) { options[$0].hasSemicolon }
                let separate = formats.count > 1 && formats.values.allSatisfy { $0.count > 1 }
                let initials = Dictionary(grouping: heads) { options[$0].initial }
                let grouped = initials.mapValues { members in
                    var bands = english(members)
                    for i in bands.indices { bands[i].groupSpellings(options) }
                    return bands
                }
                let spellings = english(heads)
                pools[key] = Pool(rows: rows, english: grouped,
                    chinese: separate ? formats.mapValues(chinese) : [:],
                    allEnglish: spellings, englishSenses: rows.count == heads.count ? spellings : english(rows),
                    allChinese: chinese(rows))
            }
            return pools
        }

        init(_ words: [StudyWord], matchingCase: Bool = true) {
            self.words = words
            self.matchingCase = matchingCase
            subset = nil
            var keys: [(forms: [String], senses: [String])] = []
            keys.reserveCapacity(words.count)
            var options: [Option] = []
            options.reserveCapacity(words.count)
            var forms = Dictionary<String, [Int]>(minimumCapacity: words.count)
            var senses = Dictionary<String, [Int]>(minimumCapacity: words.count)
            var positions = Dictionary<String, Int>(minimumCapacity: words.count)
            func append(_ i: Int, to members: inout [Int]) {
                if members.last != i { members.append(i) }
            }
            for (i, word) in words.enumerated() {
                let key = Keys(word)
                var option = key.option
                option.id = i
                if !matchingCase { option.spelling = option.spelling.withoutInitialCase }
                keys.append((key.forms, key.senses))
                options.append(option)
                positions[word.id] = i
                for form in key.forms { append(i, to: &forms[form, default: []]) }
                for sense in key.senses { append(i, to: &senses[sense, default: []]) }
            }
            // The last occurrence is the catalog lookup position, including when
            // spellings of the same ID are canonically equivalent.
            if positions.count != words.count {
                for i in words.indices { options[i].id = positions[words[i].id]! }
            }
            let groups = Dictionary(grouping: words.indices) { Self.poolKey(words[$0], matchingCase: matchingCase) }
            for rows in groups.values {
                for family in Dictionary(grouping: rows, by: { keys[$0].forms.first }).values where family.count > 1 {
                    for i in family { options[i].spellingSenses = family }
                }
            }
            for family in Dictionary(grouping: words.indices, by: { keys[$0].forms.first }).values where family.count > 1 {
                for i in family { options[i].sameWord = family }
            }
            for family in Dictionary(grouping: words.indices, by: { words[$0].meaning.lowercased() }).values where family.count > 1 {
                for i in family { options[i].sameMeaning = family }
            }
            // Store rows contiguously and use the row number to deduplicate neighbors.
            var seen = Array(repeating: -1, count: words.count)
            var neighbors: [Int] = []
            neighbors.reserveCapacity(words.count)
            for (i, key) in keys.enumerated() {
                let start = neighbors.count
                func append(_ candidates: [Int]) {
                    for j in candidates where seen[j] != i {
                        seen[j] = i
                        neighbors.append(j)
                    }
                }
                for form in key.forms { append(forms[form]!) }
                for sense in key.senses { append(senses[sense]!) }
                options[i].related = start..<neighbors.count
            }
            // Either endpoint can appear under another sense of the same form or gloss.
            for (i, word) in words.enumerated() {
                for id in word.excludedOptionIDs ?? [] {
                    guard let j = positions[id] else { continue }
                    let left = neighbors[options[i].related], right = neighbors[options[j].related]
                    let leftIDs = left.map { words[$0].id }, rightIDs = right.map { words[$0].id }
                    for a in left { options[a].exclude(rightIDs) }
                    for b in right { options[b].exclude(leftIDs) }
                }
            }
            self.options = options
            self.byPool = Self.pools(groups, options: options)
            self.positions = positions
            self.forms = forms
            self.senses = senses
            self.neighbors = neighbors
        }
    }

    fileprivate struct Keys {
        let forms: [String]
        let senses: [String]
        let option: Option

        private static let whitespace = CharacterSet.whitespacesAndNewlines

        init(_ word: StudyWord) {
            func normalized(_ text: String) -> String {
                let scalars = text.unicodeScalars
                if let first = scalars.first, let last = scalars.last,
                   Self.whitespace.contains(first) || Self.whitespace.contains(last) {
                    return text.trimmingCharacters(in: Self.whitespace).lowercased()
                }
                return text.lowercased()
            }
            let spelling = normalized(word.word)
            // An intrinsic letter (e.g. T in T 恤 and T-shirt) can reveal
            // which word or Chinese label to choose.
            let latinTokens = word.meaning.split { !$0.isASCII || !$0.isLetter }.map { $0.lowercased() }
            let revealsAnswer = !latinTokens.isEmpty && spelling.split { !$0.isASCII || !$0.isLetter }.contains {
                latinTokens.contains(String($0))
            }
            var forms = [spelling]
            for alias in word.aliases { forms.append(normalized(alias)) }
            forms.removeAll(where: \.isEmpty)
            self.forms = forms
            senses = word.choiceMeanings
            // Separator matching uses scalars, whereas format matching uses
            // Character equivalence (for example, Greek question mark equals ";").
            var chineseLength = 0
            var hasSemicolon = false
            for character in word.meaning {
                chineseLength += 1
                if !hasSemicolon { hasSemicolon = character == "；" || character == ";" }
            }
            option = Option(excluded: word.excludedOptionIDs.flatMap { $0.isEmpty ? nil : Set($0) },
                            valid: !forms.isEmpty && !senses.isEmpty, initial: spelling.first(where: \.isLetter),
                            hasSemicolon: hasSemicolon, revealsAnswer: revealsAnswer, spelling: .init(word.word),
                            englishLength: word.word.count, chineseLength: chineseLength)
        }
    }

    fileprivate struct Option {
        var id = -1
        var related = 0..<0
        var excluded: Set<String>?
        var spellingSenses: [Int]?
        var sameWord, sameMeaning: [Int]?
        let valid: Bool
        let initial: Character?
        let hasSemicolon: Bool
        let revealsAnswer: Bool
        var spelling: ChoiceSpelling
        let englishLength: Int
        let chineseLength: Int

        mutating func exclude(_ ids: [String]) {
            if excluded == nil { excluded = Set(ids) }
            else { excluded!.formUnion(ids) }
        }
    }
}
