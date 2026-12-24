import ContentModel
import Foundation
import VocabularyFormat

/// Only the coordinator issues identities. Revisions can refer to existing senses
/// in the supplied article.
enum VocabularyBatch {
    struct Lexeme: Codable {
        let lemma: String
        let variants: [String]
        let pos: String
        let forms: [String]
        let reserved: [String]
        var evidence: [String: String]
        var currentArticle: Article?
        var currentRevision: Int?

        var editorialParts: Set<PartOfSpeech>? {
            let names = pos.components(separatedBy: "/")
            let parts = Set(names.compactMap(PartOfSpeech.init(rawValue:)))
            return parts.count == names.count ? parts : nil
        }
    }
    struct Index: Decodable {
        let versions: [String: String]
        let coverageHash: String
        let entries: [String: Lexeme]
        let phrases: [String: [String: String]]?
        let additional: [String: Lexeme]?
        let adverbs: [String: Lexeme]?
    }
    struct Packet: Codable {
        let evidenceVersion: Int?
        let versions: [String: String]
        let policy: String
        let writerHash: String
        let reviewerHash: String
        let entries: [Lexeme]
        let additional: Bool?
        // Keep the original key when reconstructing an already prepared adverb batch.
        let additionalAdverbs: Bool?
        var isEditorial: Bool { additional == true || additionalAdverbs == true }
    }
    struct Draft: Codable {
        let inputHash: String
        let session: String
        let model: String
        let entries: [Article]
    }
    struct Article: Codable {
        let lemma: String
        let aliases: [String]
        var senses: [Definition]
    }
    struct Definition: Codable {
        var senseId: String?
        let pos: PartOfSpeech
        var additionalPos: [PartOfSpeech]?
        var nounForm: String?
        var nounAliases: [String]?
        var replaces: [String]?
        var parts: [PartOfSpeech] { [pos] + (additionalPos ?? []) }
        let meaning: String
        let priority: PriorityTier
        let reason: String
        let refs: [String]
        let usage: VocabularyPack.Usage
    }
    struct Verdicts: Codable {
        struct Entry: Codable {
            let lemma: String
            let senses: [Decision]
        }
        struct Decision: Codable {
            let senseId: String?
            var replaces: [String]?
            let verdict: ReviewVerdict
            let checks: [String: String]
        }
        let draftHash: String
        let session: String
        let model: String
        let entries: [Entry]
    }

    static func run(_ args: [String]) throws {
        guard args.count >= 5, args[1] == "--root", args[3] == "--batch",
              args[4].range(of: "^[A-Za-z0-9][A-Za-z0-9_-]*$", options: .regularExpression) != nil,
              args[0] == "prepare" || args.count == 5 else {
            throw ContractFailure("usage:vocabulary prepare|import --root DIR --batch NAME")
        }
        let root = URL(fileURLWithPath: args[2]).standardizedFileURL
        let rights = try VocabularySources(root: root, purpose: .privatePreview)
        let job = try JobLedger.localURL("jobs/vocabulary/\(args[4])", base: root)
        let input = job.appendingPathComponent("input.json")
        let index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: root.appendingPathComponent("coverage/local/lexical.json")))
        let coverage = root.appendingPathComponent(CoverageMap.localPath)
        guard try index.coverageHash == CKHash.sha256Hex(ofFileAt: coverage),
              index.versions == rights.versions.filter({ ["S01", "S16", "S17", "S28"].contains($0.key) }) else {
            throw ContractFailure("stale_lexical_index")
        }
        let existing = root.appendingPathComponent("vocabulary/release.json")
        var mappings = [String: String]()
        var previousRelease: VocabularyBuilder.Release?
        if FileManager.default.fileExists(atPath: existing.path) {
            let release = try JSONDecoder().decode(VocabularyBuilder.Release.self, from: Data(contentsOf: existing))
            guard let current = release.privateMappings,
                  release.version.hasPrefix("local-"), release.coverageSHA256 == index.coverageHash else {
                throw ContractFailure("cannot_append_to_this_release")
            }
            mappings = current
            previousRelease = release
        }
        let preparing = args[0] == "prepare"
        let options = args.dropFirst(5)
        let refresh = preparing && options.elementsEqual(["--refresh"])
        let saved = try preparing && !refresh ? nil : JobLedger.read(Packet.self, at: input)
        let revising = options.starts(with: ["--revise", "--words"]) || options.starts(with: ["--revise", "--additional"])
            || saved?.entries.first?.currentArticle != nil
        let selection = options.dropFirst(revising ? 1 : 0)
        let legacyAdverbs = saved?.additionalAdverbs == true
        let editorial = selection.first == "--additional" || saved?.isEditorial == true
        let (_, rows) = try CoverageMap.read(at: coverage)
        // Stable sort preserves source order within each level. Several CEEC
        // rows can supply different parts of speech for one dictionary article.
        let items = rows.filter { $0.recordType == .originalItem }.compactMap(\.item).sorted { $0.level < $1.level }
        let groups = Dictionary(grouping: items, by: \.headword)
        let lookup = groups.compactMapValues { group -> ExtractedItem? in
            let published = group.first { mappings[$0.originalId] != nil }
            return revising ? published : (published == nil ? group.first : nil)
        }
        let available = items.filter { lookup[$0.headword]?.originalId == $0.originalId }.map(\.headword)
        let words = try saved?.entries.map(\.lemma) ?? (editorial
            ? Array(selection.dropFirst()) : select(Array(selection), from: available))
        guard (1...25).contains(words.count), Set(words).count == words.count else {
            throw ContractFailure("expected_1_to_25_distinct_headwords")
        }
        // In-flight batches must reconstruct the original bytes (including policy)
        // before the draft and review hashes can be checked.
        let withPhrases = preparing || saved?.evidenceVersion != nil
        var policy = try String(contentsOf: root.appendingPathComponent("policies/vocabulary.md"), encoding: .utf8)
        if withPhrases {
            guard index.phrases != nil else { throw ContractFailure("stale_lexical_index") }
            policy += try "\n" + String(contentsOf: root.appendingPathComponent("policies/vocabulary-phrases.md"), encoding: .utf8)
        }
        let directory = root.appendingPathComponent("vocabulary")
        let dictionary = directory.appendingPathComponent("dictionary.jsonl")
        let existingHeadwords: Set<String>
        if editorial, !revising, FileManager.default.fileExists(atPath: dictionary.path) {
            existingHeadwords = try Set(CKJSONL.readLines(at: dictionary).map {
                try JSONDecoder().decode(DictionaryEntry.self, from: Data($0.utf8)).article.lemma
            })
        } else {
            existingHeadwords = []
        }
        let published = try revising ? Published.read(directory: directory, words: words,
                                                        lookup: lookup, mappings: mappings, editorial: editorial) : [:]
        if revising {
            policy += try "\n" + String(contentsOf: root.appendingPathComponent("policies/vocabulary-revision.md"), encoding: .utf8)
        }
        let entries = try words.map { word -> Lexeme in
            var entry: Lexeme
            if editorial {
                let indexed = index.additional?[word]
                guard groups[word] == nil, !existingHeadwords.contains(word),
                      let lexical = (legacyAdverbs ? (index.adverbs?[word] ?? indexed) : indexed),
                      lexical.lemma == word, !lexical.evidence.isEmpty else {
                    throw ContractFailure("unavailable_or_already_imported:\(word)")
                }
                if legacyAdverbs {
                    guard lexical.pos == "adv." || lexical.pos == PartOfSpeech.adverb.rawValue else {
                        throw ContractFailure("unavailable_or_already_imported:\(word)")
                    }
                    entry = Lexeme(lemma: word, variants: [], pos: "adv.", forms: [], reserved: [], evidence: lexical.evidence)
                } else {
                    guard lexical.editorialParts != nil else {
                        throw ContractFailure("invalid_editorial_pos:\(word)")
                    }
                    entry = lexical
                }
            } else {
                guard lookup[word] != nil, let group = groups[word] else {
                    throw ContractFailure("unavailable_or_already_imported:\(word)")
                }
                let parts = try group.map { item -> Lexeme in
                    guard let part = index.entries[item.originalId], part.lemma == word,
                          part.pos == item.pos, !part.evidence.isEmpty else {
                        throw ContractFailure("unavailable_or_already_imported:\(word)")
                    }
                    return part
                }
                entry = parts[0]
                for part in parts.dropFirst() {
                    entry = Lexeme(lemma: word, variants: entry.variants + part.variants,
                         pos: entry.pos + "/" + part.pos, forms: entry.forms + part.forms.filter { !entry.forms.contains($0) },
                         reserved: Set(entry.reserved + part.reserved).sorted(),
                         evidence: entry.evidence.merging(part.evidence) { first, _ in first })
                }
                if withPhrases, let additional = index.phrases?[word] {
                    entry.evidence.merge(additional) { bare, _ in bare }
                }
            }
            entry.currentArticle = published[word]?.article
            entry.currentRevision = published[word]?.entry.revision
            return entry
        }
        let versions = editorial && !legacyAdverbs ? index.versions.filter { $0.key != "S01" } : index.versions
        let packet = try Packet(evidenceVersion: withPhrases ? 2 : nil, versions: versions, policy: policy,
            writerHash: CKHash.sha256Hex(ofFileAt: root.appendingPathComponent("prompts/vocabulary/writer.md")),
            reviewerHash: CKHash.sha256Hex(ofFileAt: root.appendingPathComponent("prompts/vocabulary/reviewer.md")),
             entries: entries, additional: editorial && !legacyAdverbs ? true : nil,
             additionalAdverbs: legacyAdverbs ? true : nil)
        let bytes = try JobLedger.bytes(packet)
        if preparing {
            if refresh, let saved {
                guard saved.versions == packet.versions else { throw ContractFailure("stale_source_versions") }
                for (old, new) in zip(saved.entries, entries) {
                    guard old.currentRevision == new.currentRevision else {
                        throw ContractFailure("changed_published_article:\(old.lemma)")
                    }
                    guard old.evidence.allSatisfy({ new.evidence[$0.key] == $0.value }) else {
                        throw ContractFailure("changed_existing_evidence:\(old.lemma)")
                    }
                }
            }
            try CKPaths.ensureDirectory(at: job)
            try bytes.write(to: input, options: refresh ? .atomic : .withoutOverwriting)
            print("prepared=\(words.count) input=\(input.path) sha256=\(CKHash.sha256Hex(of: bytes))")
            return
        }
        let draftURL = job.appendingPathComponent("draft.json")
        let reviewURL = job.appendingPathComponent("review.json")
        let draft = try JobLedger.read(Draft.self, at: draftURL)
        let review = try JobLedger.read(Verdicts.self, at: reviewURL)
        guard try Data(contentsOf: input) == bytes, draft.inputHash == CKHash.sha256Hex(of: bytes),
              try review.draftHash == CKHash.sha256Hex(ofFileAt: draftURL),
              draft.entries.map(\.lemma) == words, review.entries.map(\.lemma) == words else {
            throw ContractFailure("changed_batch_or_stale_verdict")
        }
        guard [draft.session, draft.model, review.session, review.model].allSatisfy(ContractRules.present),
              draft.session != review.session else { throw ContractFailure("self_review_or_missing_identity") }
        let staging = job.appendingPathComponent(UUID().uuidString)
        let files = FileManager.default
        try CKPaths.ensureDirectory(at: staging.appendingPathComponent("ids"))
        defer { try? files.removeItem(at: staging) }
        let ledger = root.appendingPathComponent("ids/ledger.jsonl")
        let tempLedger = staging.appendingPathComponent("ids/ledger.jsonl")
        let output = staging.appendingPathComponent("vocabulary")
        try files.copyItem(at: ledger, to: tempLedger)
        let hasDirectory = files.fileExists(atPath: directory.path)
        if hasDirectory { try files.copyItem(at: directory, to: output) }
        if revising { try Published.removeActiveRecords(published, from: output) }
        try CKPaths.ensureDirectory(at: output.appendingPathComponent("receipts"))
        let receipt = "vocabulary/receipts/\(args[4]).json"
        let receiptBytes = try Data(contentsOf: reviewURL)
        try receiptBytes.write(to: staging.appendingPathComponent(receipt), options: .withoutOverwriting)
        var batch = Importer(output: output, rights: rights, packet: packet, draft: draft, review: review,
                             receipt: receipt, receiptHash: CKHash.sha256Hex(of: receiptBytes))
        for (i, word) in words.enumerated() {
            let id = try batch.append(i, replacing: published[word])
            for item in groups[word] ?? [] { mappings[item.originalId] = id }
        }
        try batch.replaceArticles()
        var corrections = previousRelease?.corrections ?? []
        if let previousRelease, !batch.withdrawn.isEmpty {
            corrections.append(.init(fromVersion: previousRelease.version, withdrawnQuestionIDs: [],
                                     affectedSenseIDs: batch.withdrawn.sorted(),
                                     explanation: "詞典已撤回部分舊義項，相關題目不再出現。"))
        }
        let release = try VocabularyBuilder.Release(version: "local-\(mappings.count)-\(review.draftHash.prefix(12))",
            corrections: corrections, denominator: mappings.count, coverageSHA256: index.coverageHash,
            ruleSHA256: CKHash.sha256Hex(ofFileAt: root.appendingPathComponent("coverage/ceec-rule.json")),
            privateMappings: mappings)
        try VocabularyBuilder.bytes(release).write(to: output.appendingPathComponent("release.json"))
        try batch.updateLedger(at: tempLedger)
        try VocabularyBuilder.validateImport(staging: staging, rights: rights)
        try batch.updateLedger(at: ledger)
        if hasDirectory {
            _ = try files.replaceItemAt(directory, withItemAt: output)
        } else {
            try files.moveItem(at: output, to: directory)
        }
        let coverageLabel = editorial ? "ceec_mappings" : "total"
        print("imported=\(words.count) \(coverageLabel)=\(mappings.count) version=\(release.version)")
    }

    private static func select(_ args: [String], from available: [String]) throws -> [String] {
        if args.first == "--words" { return Array(args.dropFirst()) }
        var count = 25, offset = 0
        guard args.count.isMultiple(of: 2) else { throw ContractFailure("expected_--count_N_--offset_N") }
        for i in stride(from: 0, to: args.count, by: 2) {
            guard let n = Int(args[i + 1]), n >= 0 else { throw ContractFailure("invalid_batch_range") }
            switch args[i] {
            case "--count" where (1...25).contains(n): count = n
            case "--offset": offset = n
            default: throw ContractFailure("expected_--count_1...25_--offset_N")
            }
        }
        return Array(available.dropFirst(offset).prefix(count))
    }
}
