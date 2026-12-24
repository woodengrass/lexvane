import ContentModel
import Foundation
import VocabularyFormat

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
        var revisions: [IdentityObservation] = []
        var withdrawn = [String]()
        var merges = [String: [String]]()
        var restorations = [String: [String: String]]()
        var replacements = [String: String]()

        func updateLedger(at url: URL) throws {
            try IdentityLedger.apply(registrations, revisions: revisions, withdrawing: withdrawn.sorted(),
                                     merging: merges, restoring: restorations, at: url)
        }

        func replaceArticles() throws {
            guard !replacements.isEmpty else { return }
            let file = output.appendingPathComponent("dictionary.jsonl")
            let lines = try CKJSONL.readLines(at: file).map { line in
                let entry = try JSONDecoder().decode(DictionaryEntry.self, from: Data(line.utf8))
                return replacements[entry.article.lemma] ?? line
            }
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        }

        private func seal(_ kind: ContractKind, _ id: String, revision: Int = 1,
                          _ payload: [String: Any]) throws -> ContractRecord {
            let row: [String: Any] = ["schema": "lexvane.content.v1", "kind": kind.rawValue, "record_id": id,
                                      "revision": revision, "content_sha256": "", "payload": payload]
            return try ContractJSON.seal(JSONSerialization.data(withJSONObject: row))
        }

        private func write(_ bytes: Data, to name: String) throws {
            try CKJSONL.appendLine(String(decoding: bytes, as: UTF8.self), to: output.appendingPathComponent(name))
        }

        private mutating func register(_ record: ContractRecord, kind: IdentityKind,
                                       previous: (any ContractDocumentInfo)? = nil) throws {
            try write(ContractJSON.bytes(record), to: "records.jsonl")
            let hash = record.contentSha256
            let observation = IdentityObservation(recordId: record.recordId, revision: record.document.revision,
                                                  contentSha256: hash)
            if let previous {
                if previous.contentSha256 != hash { revisions.append(observation) }
                return
            }
            registrations.append(.init(id: record.recordId,
                draft: .init(kind: kind, issuanceKey: record.recordId, contentHash: hash, semanticHash: hash, vendorIds: []),
                observations: [observation],
                reason: "reviewed vocabulary", evidenceRefs: ["vocabulary/records.jsonl"]))
        }

        mutating func append(_ i: Int, replacing previous: Published?) throws -> String {
            let source = packet.entries[i], decisions = review.entries[i].senses
            var article = draft.entries[i]
            let word = article.lemma
            let fromWordlist = !packet.isEditorial
            if !fromWordlist {
                let requested = packet.additionalAdverbs == true ? [.adverb] : source.editorialParts
                let core = Set(article.senses.filter { $0.priority == .foundational }.flatMap(\.parts))
                guard let requested, core == requested,
                      article.senses.allSatisfy({ Set($0.parts).isSubset(of: requested) }) else {
                    throw ContractFailure("invalid_editorial_pos:\(word)")
                }
            }
            guard !article.senses.isEmpty, decisions.count == article.senses.count,
                  Set(article.senses.map(\.meaning)).count == decisions.count else {
                throw ContractFailure("missing_or_duplicate_senses:\(word)")
            }
            let id = previous?.entry.recordId ?? "lx:word:\(UUID().uuidString.lowercased())"
            var claimed = Set<String>()
            var splits = [String: [Int]]()
            let matches = try article.senses.indices.map { j -> Int? in
                let definition = article.senses[j]
                let invalid = ContractFailure("invalid_sense_identity:\(word)#\(j + 1)")
                guard definition.senseId == decisions[j].senseId, definition.replaces == decisions[j].replaces else { throw invalid }
                guard let previous else {
                    guard definition.senseId == nil, definition.replaces == nil else { throw invalid }
                    return nil
                }
                guard let key = definition.senseId else { throw invalid }
                if key == "new" {
                    if let ids = definition.replaces {
                        if ids.count == 1, let parent = previous.article.senses.first(where: {
                            $0.replaces?.contains(ids[0]) == true
                        })?.senseId {
                            splits[parent, default: []].append(j)
                            return nil
                        }
                        let originals = previous.senses.filter { ids.contains($0.recordId) }
                        guard ids.count >= 2, originals.count == ids.count,
                              Set(originals.flatMap { $0.payload.parts }) == Set(definition.parts),
                              ids.allSatisfy({ claimed.insert($0).inserted }) else { throw invalid }
                    }
                    return nil
                }
                guard let index = previous.senses.firstIndex(where: { $0.recordId == key }),
                      Set(previous.senses[index].payload.parts) == Set(definition.parts),
                      previous.article.senses[index].replaces == definition.replaces,
                      claimed.insert(key).inserted else { throw invalid }
                return index
            }
            let ids = matches.map { index in
                index.flatMap { previous?.senses[$0].recordId } ?? "lx:sense:\(UUID().uuidString.lowercased())"
            }
            for (parent, indices) in splits {
                guard claimed.insert(parent).inserted,
                      let original = previous?.article.senses.first(where: { $0.senseId == parent }),
                      Set(indices.flatMap { article.senses[$0].parts }) == Set(original.parts) else {
                    throw ContractFailure("invalid_sense_split:\(word)")
                }
                restorations[parent] = Dictionary(uniqueKeysWithValues: indices.map { (ids[$0], article.senses[$0].replaces![0]) })
            }
            for j in ids.indices {
                if matches[j] == nil, let replaced = article.senses[j].replaces, replaced.count > 1 {
                    merges[ids[j]] = replaced
                }
                article.senses[j].senseId = ids[j]
            }
            if let previous { withdrawn += previous.entry.payload.senseIds.filter { !claimed.contains($0) } }
            let lessons = ids.map { "lesson/" + $0.dropFirst("lx:sense:".count) }
            let entry = try seal(.entry, id, revision: (previous?.entry.revision ?? 0) + 1, [
                "entry_kind": "word", "lemma": word, "sense_ids": ids, "status": "approved",
                "aliases": article.aliases.map { ["text": $0, "entry_id": id] }, "variants": [], "provenance_refs": lessons
            ])
            try register(entry, kind: .word, previous: previous?.entry)
            var articleSources = [String: String]()
            var pages = Set<String>()
            for (j, definition) in article.senses.enumerated() {
                let decision = decisions[j]
                let label = "\(word)#\(j + 1)"
                guard !ChineseGloss.hasEnglishAnnotation(definition.meaning) else {
                    throw ContractFailure("latin_in_meaning:\(label):content/meanings-without-english-notes.adr.md")
                }
                let checks = ["zh-Hant", "priority", "usage", "exclusions", "sources"]
                guard decision.verdict == .passed, Set(decision.checks.keys) == Set(checks),
                      decision.checks.values.allSatisfy(ContractRules.present) else {
                    throw ContractFailure("review_not_passed:\(label):\(decision.verdict.rawValue)")
                }
                let parts = Set(definition.parts.map(\.rawValue))
                let usage = definition.usage
                guard definition.priority != .deferred, !usage.examples.isEmpty,
                      (usage.examples + usage.collocations).allSatisfy({ pair in
                          pair.pos.map(parts.contains) ?? (parts.count == 1)
                      }), parts.count == 1 || Set(usage.examples.compactMap(\.pos)) == parts,
                      usage.collocations.count <= 3 * max(parts.count, definition.replaces?.count ?? 0),
                      definition.nounForm.map(article.aliases.contains) != false, ContractRules.refs(definition.refs),
                      source.supportsWordSense(definition.refs, hasCollocations: !definition.usage.collocations.isEmpty) else {
                    throw ContractFailure("invalid_usage_or_source:\(label)")
                }
                var lexical = Set<String>()
                for ref in definition.refs {
                    if ref.hasPrefix("S16:") {
                        lexical.insert("S16")
                    } else if ref.hasPrefix("S28:"), let spelling = source.sourceTitle(ref),
                              let page = spelling.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
                        lexical.insert("S28")
                        pages.insert("https://en.wiktionary.org/wiki/\(page)#English")
                    } else { throw ContractFailure("unknown_lexical_reference:\(label)") }
                }
                var origins = lexical.sorted().map { ["source_id": $0, "operations": ["extract", "adapt"]] as [String: Any] }
                if fromWordlist { origins.insert(["source_id": "S01", "operations": ["extract"]], at: 0) }
                let old = matches[j].flatMap { previous?.senses[$0] }
                var revision = old?.revision ?? 1
                if let previous, let index = matches[j],
                   try VocabularyBuilder.bytes(previous.article.senses[index]) != VocabularyBuilder.bytes(definition) {
                    revision += 1
                }
                var payload: [String: Any] = [
                    "entry_id": id, "pos": definition.pos.rawValue, "core_meaning_zh_hant": definition.meaning,
                    "priority_tier": definition.priority.rawValue, "priority_reason": definition.reason,
                    "usage_ids": [], "provenance_refs": [lessons[j]], "status": "approved", "source_refs": origins
                ]
                payload["additional_pos"] = definition.additionalPos?.map(\.rawValue)
                payload["noun_form"] = definition.nounForm
                payload["noun_aliases"] = definition.nounAliases
                let sense = try seal(.sense, ids[j], revision: revision, payload)
                try register(sense, kind: .sense, previous: old)
                guard case .sense(let document) = sense else { throw ContractFailure("invalid_sense:\(label)") }
                if lexical.contains("S16") { lexical.insert("S17") }
                let versions = packet.versions.filter { (fromWordlist && $0.key == "S01") || lexical.contains($0.key) }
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
                    "subject_id": ids[j], "subject_kind": "sense", "subject_revision": revision,
                    "subject_content_sha256": sense.contentSha256, "reviewer_session": review.session,
                    "reviewer_model": review.model, "verdict": decision.verdict.rawValue, "findings": [],
                    "receipt_refs": [receipt], "prompt_hash": packet.reviewerHash,
                    "input_hash": try VocabularyBuilder.digest(binding), "checklist": checklist
                ])
                try write(ContractJSON.bytes(verdict), to: "reviews.jsonl")
            }
            // Keep the existing wire representation for retained legacy senses.
            for j in ids.indices where previous?.implicitSenseIDs.contains(ids[j]) == true {
                article.senses[j].senseId = nil
            }
            let publicEntry = DictionaryEntry(article: article, sources: articleSources, pages: pages.sorted())
            let bytes = try VocabularyBuilder.bytes(publicEntry)
            if previous != nil { replacements[word] = String(decoding: bytes, as: UTF8.self) }
            else { try write(bytes, to: "dictionary.jsonl") }
            return id
        }
    }
}

extension VocabularyBatch.Lexeme {
    func sourceTitle(_ ref: String) -> String? {
        evidence[ref]?.components(separatedBy: " · ").first
    }

    func supportsWordSense(_ refs: [String], hasCollocations: Bool) -> Bool {
        // The quiz shows only the lemma. Reviewers judge semantic alignment;
        // a multiword citation alone cannot establish the answer.
        var supported = false
        for ref in refs {
            guard let title = sourceTitle(ref) else { return false }
            if title == lemma || variants.contains(title) ||
                (lemma == "few" && title == "a few") || (lemma == "little" && title == "a little") {
                supported = true
            } else if !hasCollocations {
                return false
            }
        }
        return supported
    }
}
