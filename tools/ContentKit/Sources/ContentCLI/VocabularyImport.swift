import ContentModel
import Foundation

extension VocabularyBatch {
    struct Importer {
        let output: URL
        let rights: VocabularySources
        let packet: Packet
        let draft: Draft
        let review: Verdicts
        let receipt: String
        let receiptHash: String
        var registrations: [IdentityRegistration] = []

        private struct DictionaryEntry: Encodable {
            let article: Article
            let sources: [String: String]
            let pages: [String]
        }

        private func seal(_ kind: ContractKind, _ id: String, _ payload: [String: Any]) throws -> ContractRecord {
            let row: [String: Any] = ["schema": "lexvane.content.v1", "kind": kind.rawValue, "record_id": id,
                                      "revision": 1, "content_sha256": "", "payload": payload]
            return try ContractJSON.seal(JSONSerialization.data(withJSONObject: row))
        }

        private func write(_ bytes: Data, to name: String) throws {
            try CKJSONL.appendLine(String(decoding: bytes, as: UTF8.self), to: output.appendingPathComponent(name))
        }

        private mutating func register(_ record: ContractRecord, kind: IdentityKind) throws {
            try write(ContractJSON.bytes(record), to: "records.jsonl")
            let hash = record.contentSha256
            registrations.append(.init(id: record.recordId,
                draft: .init(kind: kind, issuanceKey: record.recordId, contentHash: hash, semanticHash: hash, vendorIds: []),
                observations: [.init(recordId: record.recordId, revision: 1, contentSha256: hash)],
                reason: "reviewed vocabulary", evidenceRefs: ["vocabulary/records.jsonl"]))
        }

        mutating func append(_ i: Int) throws -> String {
            let source = packet.entries[i], article = draft.entries[i], decisions = review.entries[i].senses
            let word = article.lemma
            let reserved = Set(source.reserved.map(SearchIndex.normalizeKey))
            guard reserved.isDisjoint(with: article.aliases.map(SearchIndex.normalizeKey)) else {
                throw ContractFailure("alias_shadows_another_entry:\(word)")
            }
            guard !article.senses.isEmpty, decisions.count == article.senses.count,
                  Set(article.senses.map { "\($0.pos.rawValue):\($0.meaning)" }).count == decisions.count else {
                throw ContractFailure("missing_or_duplicate_senses:\(word)")
            }
            let id = "lx:word:\(UUID().uuidString.lowercased())"
            let ids = decisions.map { _ in "lx:sense:\(UUID().uuidString.lowercased())" }
            let lessons = ids.map { "lesson/" + $0.dropFirst("lx:sense:".count) }
            let entry = try seal(.entry, id, [
                "entry_kind": "word", "lemma": word, "sense_ids": ids, "status": "approved",
                "aliases": article.aliases.map { ["text": $0, "entry_id": id] }, "variants": [], "provenance_refs": lessons
            ])
            try register(entry, kind: .word)
            var articleSources = [String: String]()
            var pages = Set<String>()
            for (j, definition) in article.senses.enumerated() {
                let decision = decisions[j]
                let label = "\(word)#\(j + 1)"
                let checks = ["zh-Hant", "priority", "usage", "exclusions", "sources"]
                guard decision.verdict == .passed, Set(decision.checks.keys) == Set(checks),
                      decision.checks.values.allSatisfy(ContractRules.present) else {
                    throw ContractFailure("review_not_passed:\(label):\(decision.verdict.rawValue)")
                }
                guard definition.priority != .deferred, !definition.usage.examples.isEmpty,
                      definition.usage.collocations.count <= 3, ContractRules.refs(definition.refs),
                      definition.refs.allSatisfy({ source.evidence[$0] != nil }) else {
                    throw ContractFailure("invalid_usage_or_source:\(label)")
                }
                var lexical = Set<String>()
                for ref in definition.refs {
                    if ref.hasPrefix("S16:") {
                        lexical.insert("S16")
                    } else if ref.hasPrefix("S28:"), let text = source.evidence[ref],
                              let spelling = text.components(separatedBy: " · ").first,
                              let page = spelling.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
                        lexical.insert("S28")
                        pages.insert("https://en.wiktionary.org/wiki/\(page)#English")
                    } else { throw ContractFailure("unknown_lexical_reference:\(label)") }
                }
                let origins = [["source_id": "S01", "operations": ["extract"]] as [String: Any]]
                    + lexical.sorted().map { ["source_id": $0, "operations": ["extract", "adapt"]] }
                let sense = try seal(.sense, ids[j], [
                    "entry_id": id, "pos": definition.pos.rawValue, "core_meaning_zh_hant": definition.meaning,
                    "priority_tier": definition.priority.rawValue, "priority_reason": definition.reason,
                    "usage_ids": [], "provenance_refs": [lessons[j]], "status": "approved", "source_refs": origins
                ])
                try register(sense, kind: .sense)
                guard case .sense(let document) = sense else { throw ContractFailure("invalid_sense:\(label)") }
                if lexical.contains("S16") { lexical.insert("S17") }
                let versions = packet.versions.filter { $0.key == "S01" || lexical.contains($0.key) }
                for (key, version) in versions where key != "S01" { articleSources[key] = version }
                let ancestry = try rights.check(document.payload.sourceRefs, method: .aiGenerated, versions: versions)
                let lesson = VocabularyBuilder.Lesson(ref: lessons[j], author: draft.session, method: .aiGenerated,
                    model: draft.model, promptHash: packet.writerHash, sourceVersions: versions, usage: definition.usage,
                    excludedSenseIDs: [], evidence: definition.refs)
                let data = try VocabularyBuilder.bytes(lesson)
                try write(data, to: "lessons.jsonl")
                var binding = VocabularyBuilder.binding(entry: entry.contentSha256, sense: sense.contentSha256,
                                                        lesson: CKHash.sha256Hex(of: data), ancestry: ancestry)
                binding[receipt] = receiptHash
                let checklist: [[String: Any]] = checks.map {
                    ["item": $0, "result": "passed", "reason": decision.checks[$0]!, "source_evidence": lexical.sorted()]
                }
                let verdict = try seal(.review, "review/\(UUID().uuidString.lowercased())", [
                    "subject_id": ids[j], "subject_kind": "sense", "subject_revision": 1,
                    "subject_content_sha256": sense.contentSha256, "reviewer_session": review.session,
                    "reviewer_model": review.model, "verdict": decision.verdict.rawValue, "findings": [],
                    "receipt_refs": [receipt], "prompt_hash": packet.reviewerHash,
                    "input_hash": try VocabularyBuilder.digest(binding), "checklist": checklist
                ])
                try write(ContractJSON.bytes(verdict), to: "reviews.jsonl")
            }
            let publicEntry = DictionaryEntry(article: article, sources: articleSources, pages: pages.sorted())
            try write(VocabularyBuilder.bytes(publicEntry), to: "dictionary.jsonl")
            return id
        }
    }
}
