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
            choiceCount: choiceCount, direction: direction, cache: cache, { _, _, indices, random in
                var options = [entry]
                options.reserveCapacity(choiceCount)
                for i in indices { options.append(words[i]) }
                options.shuffle(using: &random)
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

    // SplitMix64 keeps sampling and the final shuffle reproducible across launches.
    private struct Generator: RandomNumberGenerator {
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
                                       choiceCount: Int, direction: Direction, cache: OptionCache?,
                                       _ result: (OptionIndex, Option, UnsafeBufferPointer<Int>, inout Generator) -> Result)
        -> Result? {
        guard choiceCount >= 2, words.count >= choiceCount - 1 else { return nil }

        let index = cache?.index(for: words) ?? OptionIndex(words)
        guard let pool = index.byPart[entry.partOfSpeech], pool.count >= choiceCount - 1 else { return nil }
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
            var count = 0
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
                    if previous.id == option.id ||
                        (english ? index.spellingsOverlap(i, other) : neighbors.contains(other)) ||
                        previous.excluded?.contains(words[i].id) == true { return false }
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
                    if english, let senses = option.spellingSenses {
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
            if english, let peers = pool.mixedPeers(for: target, choiceCount: choiceCount) {
                _ = sample(OptionIndex.weighted(peers, options: index.options), distinctInitials: true)
            } else if let matches = english ? pool.english[target.initial] : pool.chinese[target.hasSemicolon] {
                fill(matches, limit: english ? OptionIndex.lengthTolerance : nil)
            }
            if count < selected.count {
                // If the same-initial group is too small, use different initials throughout
                // so even a lone matching pair doesn't identify the answer pair.
                let mixed = english ? pool.allEnglish : pool.allChinese
                if english && (otherInitials >= selected.count || (count == 0 && otherInitials > 1)) {
                    count = 0
                    fill(mixed, distinctInitials: true)
                }
                if count < selected.count { fill(mixed) }
            }
            guard count == selected.count else { return nil }
            return result(index, target, UnsafeBufferPointer(selected), &random)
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
            struct Initial {
                let letter: Character?
                let rows: [Int]
                let nearby: Int
            }

            let count: Int
            let english: [Character?: [Band]]
            let chinese: [Bool: [Band]]
            let allEnglish: [Band]
            let allChinese: [Band]
            let byLength: [Int: [Initial]]

            // Everyone in a mixed group must also use it as the answer. Otherwise
            // uncommon initials only appear as answers among common distractors.
            func mixedPeers(for target: Option, choiceCount: Int) -> [Int]? {
                guard let groups = byLength[target.englishLength], groups.count >= choiceCount,
                      groups[0].nearby < choiceCount else { return nil }
                var sparse = Array(groups.prefix { $0.nearby < choiceCount })
                if sparse.count < choiceCount { sparse = groups.filter { $0.rows.count < choiceCount } }
                if sparse.count < choiceCount { sparse = groups.filter { $0.rows.count <= choiceCount } }
                guard sparse.count >= choiceCount, sparse.contains(where: { $0.letter == target.initial }) else { return nil }
                return sparse.flatMap(\.rows)
            }
        }

        let words: [StudyWord]
        let options: [Option]
        let byPart: [String: Pool]
        let positions: [String: Int]
        let neighbors: [Int]
        private let forms, senses: [String: [Int]]

        // English labels don't reveal which sense was sampled. Two distractors
        // that share a gloss in any of their senses still look synonymous.
        func spellingsOverlap(_ i: Int, _ j: Int) -> Bool {
            func overlaps(_ sense: Int) -> Bool {
                let row = neighbors[options[sense].related]
                return options[j].spellingSenses?.contains(where: row.contains) ?? row.contains(j)
            }
            return options[i].spellingSenses?.contains(where: overlaps) ?? overlaps(i)
        }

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
                positions[word.id] = i
                for form in key.forms { append(i, to: &forms[form, default: []]) }
                for sense in key.senses { append(i, to: &senses[sense, default: []]) }
            }
            // The last occurrence is the catalog lookup position, including when
            // spellings of the same ID are canonically equivalent.
            if positions.count != words.count {
                for i in words.indices { options[i].id = positions[words[i].id]! }
            }
            for (part, rows) in Dictionary(grouping: words.indices, by: { words[$0].partOfSpeech }) {
                // English displays one label per spelling. Chinese displays the actual sense.
                let senses = Dictionary(grouping: rows) { keys[$0].forms.first }
                let heads = rows.filter { i in
                    let family = senses[keys[i].forms.first]!
                    if family.count > 1 { options[i].spellingSenses = family }
                    return family.first == i
                }
                func english(_ members: [Int]) -> [Band] { Band.group(members) { options[$0].englishLength } }
                func chinese(_ members: [Int]) -> [Band] { Band.group(members) { options[$0].chineseLength } }
                let formats = Dictionary(grouping: rows) { options[$0].hasSemicolon }
                // A lone semicolon must also occur as a distractor, or it gives away the answer.
                let separate = formats.count > 1 && formats.values.allSatisfy { $0.count > 1 }
                let initials = Dictionary(grouping: heads) { options[$0].initial }
                let grouped = initials.mapValues { members in
                    var bands = english(members)
                    for i in bands.indices { bands[i].groupSpellings(options) }
                    return bands
                }
                let lengths = initials.mapValues { Dictionary(grouping: $0) { options[$0].englishLength } }
                let allEnglish = english(heads)
                var byLength: [Int: [Pool.Initial]] = [:]
                for band in allEnglish {
                    let groups = Dictionary(grouping: band.rows) { options[$0].initial }
                    let mixed = groups.map { letter, rows in
                        let sizes = lengths[letter]!
                        let nearby = band.range.compactMap { length -> Int? in
                            guard sizes[length] != nil else { return nil }
                            let range = (length - Self.lengthTolerance)...(length + Self.lengthTolerance)
                            return range.reduce(0) { $0 + (sizes[$1]?.count ?? 0) }
                        }
                        return Pool.Initial(letter: letter, rows: rows, nearby: nearby.min()!)
                    }.sorted { ($0.nearby, $0.rows[0]) < ($1.nearby, $1.rows[0]) }
                    for length in band.range { byLength[length] = mixed }
                }
                byPart[part] = Pool(count: rows.count,
                    english: grouped,
                    chinese: separate ? formats.mapValues(chinese) : [:],
                    allEnglish: allEnglish, allChinese: chinese(rows), byLength: byLength)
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
            let spelling = normalized(word.word)
            var forms = [spelling]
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
                            valid: !forms.isEmpty && !senses.isEmpty, initial: spelling.first(where: \.isLetter),
                            hasSemicolon: hasSemicolon,
                            englishLength: word.word.count, chineseLength: chineseLength)
        }
    }

    fileprivate struct Option {
        var id = -1
        var related = 0..<0
        var excluded: Set<String>?
        var spellingSenses: [Int]?
        let valid: Bool
        let initial: Character?
        let hasSemicolon: Bool
        let englishLength: Int
        let chineseLength: Int

        mutating func exclude(_ ids: [String]) {
            if excluded == nil { excluded = Set(ids) }
            else { excluded!.formUnion(ids) }
        }
    }
}
