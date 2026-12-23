import ContentModel
import Foundation

extension VocabularyBatch {
    struct Published {
        let article: Article
        let entry: Entry
        let senses: [Sense]
        let implicitSenseIDs: Set<String>

        /// Bind each packet to its own articles, so importing a different batch
        /// does not make outstanding reviews stale.
        static func read(directory: URL, words: [String], lookup: [String: ExtractedItem],
                         mappings: [String: String], editorial: Bool) throws -> [String: Published] {
            let requested = Set(words)
            var articles = [String: Article]()
            for line in try CKJSONL.readLines(at: directory.appendingPathComponent("dictionary.jsonl")) {
                let article = try JSONDecoder().decode(DictionaryEntry.self, from: Data(line.utf8)).article
                if requested.contains(article.lemma) {
                    guard articles.updateValue(article, forKey: article.lemma) == nil else {
                        throw ContractFailure("duplicate_published_article:\(article.lemma)")
                    }
                }
            }
            var entries = [String: Entry](), senses = [String: Sense]()
            for line in try CKJSONL.readLines(at: directory.appendingPathComponent("records.jsonl")) {
                switch try ContractJSON.decode(Data(line.utf8)) {
                case .entry(let entry): entries[entry.recordId] = entry
                case .sense(let sense): senses[sense.recordId] = sense
                default: throw ContractFailure("unexpected_vocabulary_record")
                }
            }
            let byLemma = editorial ? Dictionary(grouping: entries.values, by: \.payload.lemma) : [:]
            var result = [String: Published]()
            for word in words {
                let candidates = byLemma[word] ?? []
                let entry = editorial ? (candidates.count == 1 ? candidates.first : nil)
                    : lookup[word].flatMap { mappings[$0.originalId] }.flatMap { entries[$0] }
                guard var article = articles[word], let entry, entry.payload.lemma == word else {
                    throw ContractFailure("missing_published_article:\(word)")
                }
                let ordered = try orderedSenses(article, entry: entry, senses: senses)
                var implicitIDs = Set<String>()
                for (index, sense) in ordered.enumerated() {
                    // Older dictionary rows stored the ID only in the approved records.
                    if article.senses[index].senseId == nil { implicitIDs.insert(sense.recordId) }
                    article.senses[index].senseId = sense.recordId
                }
                result[word] = Published(article: article, entry: entry, senses: ordered, implicitSenseIDs: implicitIDs)
            }
            return result
        }

        // Display order is editorial. The approved records still supply the
        // vocabulary and the review bindings, including the original entry hash.
        static func orderedSenses(_ article: Article, entry: Entry, senses: [String: Sense]) throws -> [Sense] {
            let approved = entry.payload.senseIds.compactMap { senses[$0] }
            let byMeaning = Dictionary(grouping: approved, by: \.payload.coreMeaningZhHant)
            let mismatch = ContractFailure("published_sense_mismatch:\(article.lemma)")
            guard approved.count == entry.payload.senseIds.count, approved.count == article.senses.count else {
                throw mismatch
            }
            var seen = Set<String>()
            return try article.senses.map { definition in
                guard let matches = byMeaning[definition.meaning], matches.count == 1, let sense = matches.first,
                      sense.payload.entryId == entry.recordId, seen.insert(sense.recordId).inserted,
                      definition.senseId == nil || definition.senseId == sense.recordId,
                      sense.payload.parts == definition.parts, sense.payload.nounForm == definition.nounForm,
                      sense.payload.nounAliases == definition.nounAliases,
                      sense.payload.priorityTier.rawValue == definition.priority.rawValue else {
                    throw mismatch
                }
                return sense
            }
        }

        /// Only edit the staged copy. Receipts from earlier reviews stay intact.
        static func removeActiveRecords(_ old: [String: Published], from output: URL) throws {
            let ids = Set(old.values.flatMap { [$0.entry.recordId] + $0.entry.payload.senseIds })
            let lessons = Set(old.values.flatMap { $0.entry.payload.provenanceRefs })
            func remove(_ name: String, matching: (Data) throws -> Bool) throws {
                let path = output.appendingPathComponent(name)
                let kept = try CKJSONL.readLines(at: path).filter { try !matching(Data($0.utf8)) }
                try Data(kept.map { $0 + "\n" }.joined().utf8).write(to: path)
            }
            try remove("records.jsonl") { ids.contains(try ContractJSON.decode($0).recordId) }
            try remove("lessons.jsonl") { lessons.contains(try JSONDecoder().decode(VocabularyBuilder.Lesson.self, from: $0).ref) }
            try remove("reviews.jsonl") {
                guard case .review(let review) = try ContractJSON.decode($0) else { throw ContractFailure("invalid_review") }
                return ids.contains(review.payload.subjectId)
            }
        }
    }

    struct DictionaryEntry: Codable {
        let article: Article
        let sources: [String: String]
        let pages: [String]
    }
}
