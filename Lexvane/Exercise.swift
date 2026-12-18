import Foundation

struct Exercise: Codable, Equatable {
    enum Mode: String, Codable { case card, choice, delayed }
    enum Direction: String, Codable { case englishToChinese, chineseToEnglish }

    let entry: StudyWord
    let mode: Mode
    let direction: Direction
    let options: [StudyWord]

    struct QuestionID: Hashable {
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

    /// Count new presentations from zero across rounds, keeping the same step on resume.
    static func make(entry: StudyWord, words: [StudyWord], step: Int, seed: UInt64 = 0, choiceCount: Int = 4,
                     paused: Set<QuestionID> = []) -> Exercise {
        // Rotate each block of three, including larger blocks divisible by three.
        var rotation = 0
        var block = step
        while block > 0 {
            rotation += block % 3
            block /= 3
        }
        let mode = [Mode.card, .choice, .delayed][rotation % 3]
        let reverse = (step % 2 + (step / 6).nonzeroBitCount) % 2 == 1
        let direction: Direction = reverse ? .chineseToEnglish : .englishToChinese
        let card = Exercise(entry: entry, mode: .card, direction: direction, options: [])
        guard mode != .card, choiceCount >= 2, words.count >= choiceCount - 1 else { return card }

        let target = Keys(entry)
        var used = target
        // Another sense of the prompt can make an otherwise distinct option correct.
        for word in words {
            let keys = Keys(word)
            if !keys.forms.isDisjoint(with: target.forms) || !keys.senses.isDisjoint(with: target.senses) {
                used.include(keys)
            }
        }

        // Swift's hashValue changes between launches. Use a stable offset into the catalog.
        let hash = entry.id.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        let offset = hash &+ (UInt64(step) &* 0x9E3779B97F4A7C15) &+ seed
        let start = Int(offset % UInt64(words.count))
        var options: [StudyWord] = []
        for index in words.indices {
            let candidate = words[(start + index) % words.count]
            guard candidate.partOfSpeech == entry.partOfSpeech, candidate.id != entry.id,
                  !options.contains(where: { $0.id == candidate.id }) else { continue }
            let keys = Keys(candidate)
            guard !keys.forms.isEmpty, !keys.senses.isEmpty,
                  keys.forms.isDisjoint(with: used.forms), keys.senses.isDisjoint(with: used.senses) else { continue }
            used.include(keys)
            options.append(candidate)
            if options.count == choiceCount - 1 {
                let position = ((offset >> 32) &+ seed) % UInt64(choiceCount)
                options.insert(entry, at: Int(position))
                let question = Exercise(entry: entry, mode: mode, direction: direction, options: options)
                return paused.contains(question.questionID) ? card : question
            }
        }
        return card
    }

    private struct Keys {
        var forms: Set<String>
        var senses: Set<String>

        init(_ word: StudyWord) {
            func normalized(_ text: String) -> String {
                text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            forms = Set(([word.word] + word.aliases).map(normalized)).subtracting([""])
            senses = Set(word.meaning.components(separatedBy: CharacterSet(charactersIn: "；;、，,／/\n"))
                .map(normalized)).subtracting([""])
        }

        mutating func include(_ other: Keys) {
            forms.formUnion(other.forms)
            senses.formUnion(other.senses)
        }
    }
}
