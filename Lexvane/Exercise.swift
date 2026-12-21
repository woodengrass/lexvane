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
        let mode = mode ?? initialMix(step: step).mode
        let direction = direction ?? initialMix(step: step).direction
        let card = Exercise(entry: entry, mode: .card, direction: direction, options: [])
        guard mode != .card, let selection = select(entry: entry, words: words, step: step, seed: seed,
            choiceCount: choiceCount, direction: direction, cache: cache) else { return card }
        var options = [StudyWord]()
        options.reserveCapacity(choiceCount)
        for slot in 0..<choiceCount {
            if slot == selection.position { options.append(entry) }
            else { options.append(words[selection.indices[slot < selection.position ? slot : slot - 1]]) }
        }
        let question = Exercise(entry: entry, mode: mode, direction: direction, options: options)
        return !paused.isEmpty && paused.contains(question.questionID) ? card : question
    }

    // Scheduling needs the exact same distractors but only their combined length.
    static func choiceLength(entry: StudyWord, words: [StudyWord], step: Int, choiceCount: Int,
                             direction: Direction, cache: OptionCache) -> Int? {
        guard let selection = select(entry: entry, words: words, step: step, seed: 0,
                                     choiceCount: choiceCount, direction: direction, cache: cache) else { return nil }
        let english = direction == .chineseToEnglish
        var length = english ? entry.word.count : entry.meaning.count
        for i in selection.indices {
            length += english ? selection.index.keys[i].englishLength : selection.index.keys[i].chineseLength
        }
        return length
    }

    private static func select(entry: StudyWord, words: [StudyWord], step: Int, seed: UInt64,
                               choiceCount: Int, direction: Direction, cache: OptionCache?)
        -> (indices: [Int], position: Int, index: OptionIndex)? {
        guard choiceCount >= 2, words.count >= choiceCount - 1 else { return nil }

        let index = cache?.index(for: words) ?? OptionIndex(words)
        guard let pool = index.byPart[entry.partOfSpeech], pool.count >= choiceCount - 1 else { return nil }
        let target: Keys
        let related: [Int]
        if let i = index.positions[entry.id], words[i] == entry {
            target = index.keys[i]
            related = index.related[i]
        } else {
            target = Keys(entry)
            related = OptionIndex.related(to: target, forms: index.forms, senses: index.senses)
        }
        guard !target.forms.isEmpty, !target.senses.isEmpty else { return nil }

        // Swift's hashValue changes between launches. Use a stable offset into the catalog.
        let hash = entry.id.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        let offset = hash &+ (UInt64(step) &* 0x9E3779B97F4A7C15) &+ seed
        let start = Int(offset % UInt64(pool.count))
        var selected: [Int] = []
        selected.reserveCapacity(choiceCount - 1)
        var needsMatch = direction == .englishToChinese
        func eligible(_ i: Int) -> Bool {
            let id = words[i].id
            let keys = index.keys[i]
            guard id != entry.id, !target.excluded.contains(id), !keys.excluded.contains(entry.id),
                  !keys.forms.isEmpty, !keys.senses.isEmpty else { return false }
            // A shared neighbor means the candidate overlaps another sense of
            // the prompt. Distractors only need the direct overlap check.
            for neighbor in index.related[i] where related.contains(neighbor) { return false }
            for other in selected where index.related[i].contains(other) ||
                words[other].id == id || index.keys[other].excluded.contains(id) { return false }
            return true
        }
        for distance in pool.indices {
            let i = pool[(start + distance) % pool.count]
            guard eligible(i) else { continue }
            if selected.count == choiceCount - 2 {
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
                selected.append(last)
                if last != i {
                    selected.swapAt(selected.count - 1, Int((offset >> 16) % UInt64(selected.count)))
                }
                let position = ((offset >> 32) &+ seed) % UInt64(choiceCount)
                return (selected, Int(position), index)
            }
            if index.keys[i].hasSemicolon == target.hasSemicolon { needsMatch = false }
            selected.append(i)
        }
        return nil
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

    fileprivate final class OptionIndex: Sendable {
        let words: [StudyWord]
        let keys: [Keys]
        let byPart, forms, senses: [String: [Int]]
        let byFormat: [String: [Bool: [Int]]]
        let positions: [String: Int]
        let related: [[Int]]

        static func related(to key: Keys, forms: [String: [Int]], senses: [String: [Int]]) -> [Int] {
            var result = Set<Int>()
            for form in key.forms { result.formUnion(forms[form] ?? []) }
            for sense in key.senses { result.formUnion(senses[sense] ?? []) }
            return Array(result)
        }

        init(_ words: [StudyWord]) {
            self.words = words
            var keys = words.map(Keys.init)
            var byPart: [String: [Int]] = [:], forms: [String: [Int]] = [:], senses: [String: [Int]] = [:]
            var byFormat: [String: [Bool: [Int]]] = [:]
            var positions: [String: Int] = [:]
            for (i, key) in keys.enumerated() {
                byPart[words[i].partOfSpeech, default: []].append(i)
                byFormat[words[i].partOfSpeech, default: [:]][key.hasSemicolon, default: []].append(i)
                positions[words[i].id] = i
                for form in key.forms { forms[form, default: []].append(i) }
                for sense in key.senses { senses[sense, default: []].append(i) }
            }
            // Either endpoint can appear under another sense of the same form or gloss.
            let related = keys.map { Self.related(to: $0, forms: forms, senses: senses) }
            for (i, word) in words.enumerated() {
                for id in word.excludedOptionIDs ?? [] {
                    guard let j = positions[id] else { continue }
                    let left = related[i], right = related[j]
                    let leftIDs = left.map { words[$0].id }, rightIDs = right.map { words[$0].id }
                    for a in left { keys[a].excluded.formUnion(rightIDs) }
                    for b in right { keys[b].excluded.formUnion(leftIDs) }
                }
            }
            self.keys = keys
            self.byPart = byPart
            self.byFormat = byFormat
            self.positions = positions
            self.forms = forms
            self.senses = senses
            self.related = related
        }
    }

    fileprivate struct Keys {
        var forms: Set<String>
        var senses: Set<String>
        var excluded: Set<String>
        let hasSemicolon: Bool
        let englishLength: Int
        let chineseLength: Int

        init(_ word: StudyWord) {
            englishLength = word.word.count
            chineseLength = word.meaning.count
            func normalized(_ text: String) -> String {
                if text.utf8.allSatisfy({ (33...126).contains($0) }) { return text.lowercased() }
                return text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            forms = Set(([word.word] + word.aliases).map(normalized)).subtracting([""])
            excluded = Set(word.excludedOptionIDs ?? [])
            hasSemicolon = word.meaning.contains { $0 == "；" || $0 == ";" }
            senses = Set(word.meaning.components(separatedBy: CharacterSet(charactersIn: "；;、，,／/\n"))
                .map(normalized)).subtracting([""])
        }

    }
}
