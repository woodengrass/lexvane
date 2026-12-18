import Foundation
import Synchronization

struct Exercise: Codable, Equatable {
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
                     cache: OptionCache? = nil) -> Exercise {
        let mix = initialMix(step: step)
        let mode = mode ?? mix.mode
        let direction = direction ?? mix.direction
        let card = Exercise(entry: entry, mode: .card, direction: direction, options: [])
        guard mode != .card, choiceCount >= 2, words.count >= choiceCount - 1 else { return card }

        let index = cache?.index(for: words) ?? OptionIndex(words)
        guard let pool = index.byPart[entry.partOfSpeech], pool.count >= choiceCount - 1 else { return card }
        let target: Keys
        if let i = index.positions[entry.id], words[i] == entry {
            target = index.keys[i]
        } else {
            target = Keys(entry)
        }
        guard !target.forms.isEmpty, !target.senses.isEmpty else { return card }
        var used = target
        // Another sense of the prompt can make an otherwise distinct option correct.
        for form in target.forms {
            for i in index.forms[form] ?? [] { used.include(index.keys[i]) }
        }
        for sense in target.senses {
            for i in index.senses[sense] ?? [] { used.include(index.keys[i]) }
        }

        // Swift's hashValue changes between launches. Use a stable offset into the catalog.
        let hash = entry.id.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        let offset = hash &+ (UInt64(step) &* 0x9E3779B97F4A7C15) &+ seed
        let start = Int(offset % UInt64(pool.count))
        var options: [StudyWord] = []
        var needsMatch = direction == .englishToChinese
        func eligible(_ i: Int) -> Bool {
            let id = words[i].id
            let keys = index.keys[i]
            return id != entry.id && !options.contains(where: { $0.id == id })
                && !used.excluded.contains(id) && !keys.excluded.contains(entry.id)
                && !keys.forms.isEmpty && !keys.senses.isEmpty
                && keys.forms.isDisjoint(with: used.forms) && keys.senses.isDisjoint(with: used.senses)
        }
        for distance in pool.indices {
            let i = pool[(start + distance) % pool.count]
            guard eligible(i) else { continue }
            if options.count == choiceCount - 2 {
                // Keep the original last distractor if no compatible format match exists.
                var last = i
                if needsMatch, index.keys[i].hasSemicolon != target.hasSemicolon,
                   let matches = index.byFormat[entry.partOfSpeech]?[target.hasSemicolon] {
                    let first = Int(offset % UInt64(matches.count))
                    for delta in matches.indices {
                        let j = matches[(first + delta) % matches.count]
                        if eligible(j) {
                            last = j
                            break
                        }
                    }
                }
                options.append(words[last])
                if last != i {
                    options.swapAt(options.count - 1, Int((offset >> 16) % UInt64(options.count)))
                }
                let position = ((offset >> 32) &+ seed) % UInt64(choiceCount)
                options.insert(entry, at: Int(position))
                let question = Exercise(entry: entry, mode: mode, direction: direction, options: options)
                return paused.contains(question.questionID) ? card : question
            }
            if index.keys[i].hasSemicolon == target.hasSemicolon { needsMatch = false }
            used.include(index.keys[i])
            used.excluded.formUnion(index.keys[i].excluded)
            options.append(words[i])
        }
        return card
    }

    // Retain the immutable array so a shared buffer identifies the exact catalog,
    // even if a later import reuses its version string.
    final class OptionCache: Sendable {
        private let stored = Mutex<OptionIndex?>(nil)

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

    fileprivate struct OptionIndex {
        let words: [StudyWord]
        var keys: [Keys]
        var byPart: [String: [Int]] = [:]
        var byFormat: [String: [Bool: [Int]]] = [:]
        var positions: [String: Int] = [:]
        var forms: [String: [Int]] = [:]
        var senses: [String: [Int]] = [:]

        init(_ words: [StudyWord]) {
            self.words = words
            keys = words.map(Keys.init)
            for (i, key) in keys.enumerated() {
                byPart[words[i].partOfSpeech, default: []].append(i)
                byFormat[words[i].partOfSpeech, default: [:]][key.hasSemicolon, default: []].append(i)
                positions[words[i].id] = i
                for form in key.forms { forms[form, default: []].append(i) }
                for sense in key.senses { senses[sense, default: []].append(i) }
            }
            // Either endpoint can appear under another sense of the same form or gloss.
            func related(_ i: Int) -> Set<Int> {
                var result: Set<Int> = [i]
                for form in keys[i].forms { result.formUnion(forms[form] ?? []) }
                for sense in keys[i].senses { result.formUnion(senses[sense] ?? []) }
                return result
            }
            for (i, word) in words.enumerated() {
                for id in word.excludedOptionIDs ?? [] {
                    guard let j = positions[id] else { continue }
                    let left = related(i), right = related(j)
                    let leftIDs = left.map { words[$0].id }, rightIDs = right.map { words[$0].id }
                    for a in left { keys[a].excluded.formUnion(rightIDs) }
                    for b in right { keys[b].excluded.formUnion(leftIDs) }
                }
            }
        }
    }

    fileprivate struct Keys {
        var forms: Set<String>
        var senses: Set<String>
        var excluded: Set<String>
        let hasSemicolon: Bool

        init(_ word: StudyWord) {
            func normalized(_ text: String) -> String {
                text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            forms = Set(([word.word] + word.aliases).map(normalized)).subtracting([""])
            excluded = Set(word.excludedOptionIDs ?? [])
            hasSemicolon = word.meaning.contains { $0 == "；" || $0 == ";" }
            senses = Set(word.meaning.components(separatedBy: CharacterSet(charactersIn: "；;、，,／/\n"))
                .map(normalized)).subtracting([""])
        }

        mutating func include(_ other: Keys) {
            forms.formUnion(other.forms)
            senses.formUnion(other.senses)
        }
    }
}
