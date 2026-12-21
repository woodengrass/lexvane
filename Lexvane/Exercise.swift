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
        guard mode != .card, let options = select(entry: entry, words: words, step: step, seed: seed,
            choiceCount: choiceCount, direction: direction, cache: cache, { _, _, indices, offset in
                let position = Int(((offset >> 32) &+ seed) % UInt64(choiceCount))
                var options = [StudyWord]()
                options.reserveCapacity(choiceCount)
                for slot in 0..<choiceCount {
                    if slot == position { options.append(entry) }
                    else { options.append(words[indices[slot < position ? slot : slot - 1]]) }
                }
                return options
            }) else { return card }
        let question = Exercise(entry: entry, mode: mode, direction: direction, options: options)
        return !paused.isEmpty && paused.contains(question.questionID) ? card : question
    }

    // Scheduling needs the exact same distractors but only their combined length.
    static func choiceLength(entry: StudyWord, words: [StudyWord], step: Int, choiceCount: Int,
                             direction: Direction, cache: OptionCache) -> Int? {
        select(entry: entry, words: words, step: step, seed: 0,
               choiceCount: choiceCount, direction: direction, cache: cache) { index, target, indices, _ in
            let english = direction == .chineseToEnglish
            var length = english ? target.englishLength : target.chineseLength
            for i in indices {
                length += english ? index.options[i].englishLength : index.options[i].chineseLength
            }
            return length
        }
    }

    private static func select<Result>(entry: StudyWord, words: [StudyWord], step: Int, seed: UInt64,
                                       choiceCount: Int, direction: Direction, cache: OptionCache?,
                                       _ result: (OptionIndex, Option, UnsafeBufferPointer<Int>, UInt64) -> Result)
        -> Result? {
        guard choiceCount >= 2, words.count >= choiceCount - 1 else { return nil }

        let index = cache?.index(for: words) ?? OptionIndex(words)
        guard let pool = index.byPart[entry.partOfSpeech], pool.all.count >= choiceCount - 1 else { return nil }
        let target: Option
        let related: ArraySlice<Int>
        let position = index.positions[entry.id]
        if let i = position, words[i] == entry {
            target = index.options[i]
            related = index.neighbors[target.related]
        } else {
            let keys = Keys(entry)
            target = keys.option
            related = index.related(to: keys)[...]
        }
        guard target.valid else { return nil }

        // Swift's hashValue changes between launches. Use a stable offset into the catalog.
        var id = entry.id
        let hash = id.withUTF8 { buffer in
            var hash: UInt64 = 14695981039346656037
            for byte in buffer { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
            return hash
        }
        let offset = hash &+ (UInt64(step) &* 0x9E3779B97F4A7C15) &+ seed
        let start = Int(offset % UInt64(pool.all.count))
        return withUnsafeTemporaryAllocation(of: Int.self, capacity: choiceCount - 1) { selected in
            var count = 0
            var needsMatch = direction == .englishToChinese
            func eligible(_ i: Int) -> Bool {
                let option = index.options[i]
                guard option.valid, option.id != position,
                      target.excluded?.contains(words[i].id) != true,
                      option.excluded?.contains(entry.id) != true else { return false }
                let neighbors = index.neighbors[option.related]
                // A shared neighbor means the candidate overlaps another sense of
                // the prompt. Distractors only need the direct overlap check.
                for neighbor in neighbors where related.contains(neighbor) { return false }
                for slot in 0..<count {
                    let other = selected[slot]
                    let previous = index.options[other]
                    if previous.id == option.id || neighbors.contains(other) ||
                        previous.excluded?.contains(words[i].id) == true { return false }
                }
                return true
            }
            var cursor = start
            for _ in pool.all.indices {
                let i = pool.all[cursor]
                cursor += 1
                if cursor == pool.all.count { cursor = 0 }
                guard eligible(i) else { continue }
                if count == choiceCount - 2 {
                    // Keep the original last distractor if no compatible format match exists.
                    var last = i
                    let matches = target.hasSemicolon ? pool.withSemicolon : pool.withoutSemicolon
                    if needsMatch, index.options[i].hasSemicolon != target.hasSemicolon, !matches.isEmpty {
                        var matchCursor = Int(offset % UInt64(matches.count))
                        for _ in matches.indices {
                            let j = matches[matchCursor]
                            if eligible(j) {
                                last = j
                                break
                            }
                            matchCursor += 1
                            if matchCursor == matches.count { matchCursor = 0 }
                        }
                    }
                    selected.initializeElement(at: count, to: last)
                    if last != i {
                        selected.swapAt(count, Int((offset >> 16) % UInt64(count + 1)))
                    }
                    return result(index, target, UnsafeBufferPointer(selected), offset)
                }
                if index.options[i].hasSemicolon == target.hasSemicolon { needsMatch = false }
                selected.initializeElement(at: count, to: i)
                count += 1
            }
            return nil
        }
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
        struct Pool {
            var all: [Int] = []
            var withSemicolon: [Int] = []
            var withoutSemicolon: [Int] = []

            mutating func append(_ i: Int, hasSemicolon: Bool) {
                all.append(i)
                if hasSemicolon { withSemicolon.append(i) }
                else { withoutSemicolon.append(i) }
            }
        }

        let words: [StudyWord]
        let options: [Option]
        let byPart: [String: Pool]
        let positions: [String: Int]
        let neighbors: [Int]
        private let forms, senses: [String: [Int]]

        func related(to key: Keys) -> [Int] {
            var result = Set<Int>()
            for form in key.forms { result.formUnion(forms[form] ?? []) }
            for sense in key.senses { result.formUnion(senses[sense] ?? []) }
            return Array(result)
        }

        init(_ words: [StudyWord]) {
            self.words = words
            var keys: [(forms: [String], senses: [String])] = []
            keys.reserveCapacity(words.count)
            var options: [Option] = []
            options.reserveCapacity(words.count)
            var byPart: [String: Pool] = [:]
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
                keys.append((key.forms, key.senses))
                options.append(option)
                byPart[word.partOfSpeech, default: Pool()].append(i, hasSemicolon: option.hasSemicolon)
                positions[word.id] = i
                for form in key.forms { append(i, to: &forms[form, default: []]) }
                for sense in key.senses { append(i, to: &senses[sense, default: []]) }
            }
            // The last occurrence is the catalog lookup position, including when
            // spellings of the same ID are canonically equivalent.
            if positions.count != words.count {
                for i in words.indices { options[i].id = positions[words[i].id]! }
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
            self.byPart = byPart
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
            var forms = [normalized(word.word)]
            for alias in word.aliases { forms.append(normalized(alias)) }
            forms.removeAll(where: \.isEmpty)
            self.forms = forms
            let scalars = word.meaning.unicodeScalars
            let fragments = scalars.split { scalar in
                switch scalar {
                case ";", "；", "、", "，", ",", "／", "/", "\n":
                    return true
                default:
                    return false
                }
            }
            senses = fragments.map { normalized(String($0)) }.filter { !$0.isEmpty }
            // Separator matching uses scalars, whereas format matching uses
            // Character equivalence (for example, Greek question mark equals ";").
            var chineseLength = 0
            var hasSemicolon = false
            for character in word.meaning {
                chineseLength += 1
                if !hasSemicolon { hasSemicolon = character == "；" || character == ";" }
            }
            option = Option(excluded: word.excludedOptionIDs.flatMap { $0.isEmpty ? nil : Set($0) },
                            valid: !forms.isEmpty && !senses.isEmpty, hasSemicolon: hasSemicolon,
                            englishLength: word.word.count, chineseLength: chineseLength)
        }
    }

    fileprivate struct Option {
        var id = -1
        var related = 0..<0
        var excluded: Set<String>?
        let valid: Bool
        let hasSemicolon: Bool
        let englishLength: Int
        let chineseLength: Int

        mutating func exclude(_ ids: [String]) {
            if excluded == nil { excluded = Set(ids) }
            else { excluded!.formUnion(ids) }
        }
    }
}
