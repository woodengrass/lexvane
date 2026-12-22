import ContentModel
import Foundation

extension VocabularyBatch {
    struct Published {
        let article: Article
        let entry: Entry
        let senses: [Sense]

        /// Bind each packet to its own articles, so importing a different batch
        /// does not make outstanding reviews stale.
        static func read(directory: URL, words: [String], lookup: [String: ExtractedItem],
                         mappings: [String: String]) throws -> [String: Published] {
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
            var result = [String: Published]()
            for word in words {
                guard let item = lookup[word], let id = mappings[item.originalId],
                      var article = articles[word], let entry = entries[id], entry.payload.lemma == word,
                      entry.payload.senseIds.count == article.senses.count else {
                    throw ContractFailure("missing_published_article:\(word)")
                }
                let ordered = try entry.payload.senseIds.enumerated().map { index, key in
                    let definition = article.senses[index]
                    guard let sense = senses[key], sense.payload.entryId == id,
                          definition.senseId == nil || definition.senseId == key,
                           sense.payload.parts == definition.parts, sense.payload.nounForm == definition.nounForm,
                           sense.payload.nounAliases == definition.nounAliases,
                           sense.payload.coreMeaningZhHant == definition.meaning else {
                        throw ContractFailure("published_sense_mismatch:\(key)")
                    }
                    // Older dictionary rows stored the ID only in the approved records.
                    article.senses[index].senseId = key
                    return sense
                }
                result[word] = Published(article: article, entry: entry, senses: ordered)
            }
            return result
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
