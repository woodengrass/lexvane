import ContentModel
import Foundation
import VocabularyFormat

enum VocabularyCommands {
    static let usage = """
        Usage: contentkit vocabulary prepare --root CONTENT_DIR --batch NAME [--count N --offset N | --words WORD ... | --refresh]
               contentkit vocabulary prepare --root CONTENT_DIR --batch NAME --additional WORD ...
               contentkit vocabulary prepare --root CONTENT_DIR --batch NAME --revise [--words | --additional] WORD ...
               contentkit vocabulary import --root CONTENT_DIR --batch NAME
               contentkit vocabulary build --root CONTENT_DIR --out DIRECTORY
               contentkit vocabulary build-private --root CONTENT_DIR --out DIRECTORY
               contentkit vocabulary verify --root CONTENT_DIR --pack PATH/LexvaneVocabulary.json
        Run python3 tools/ContentKit/index_vocabulary.py once after pinning local originals.
        Prepare chooses up to 25 unimported entries. Hand jobs/vocabulary/NAME/input.json to
        the writer, then input.json and draft.json to an independent reviewer. Import requires
        review.json in the same directory. See prompts/vocabulary/ and policies/vocabulary.md.
        --additional uses editorial headwords indexed with index_vocabulary.py --additional POS WORD ...;
        these entries use lexical sources only and do not count toward CEEC coverage.
        --refresh updates only input.json for an unimported batch, including a revision
        whose published articles have not changed. Existing evidence is preserved.
        The writer must update input_hash and obtain a new review before import.
        --revise includes current_article with sense_id for each sense. Both draft and review
        must use that ID for the same sense and POS (including wording edits), or "new" for
        new, changed, split or merged senses. For a merge both list the predecessor IDs
        in replaces; preserve that list on wording edits. Unclaimed IDs are withdrawn. An intervening
        edit of the same entry invalidates the draft.
        Build and verify require distribution rights for included content. S01 is attribution only.
        Only build-private checks the local CEEC mapping and private_pack rights.
        Inputs under CONTENT_DIR:
          sources/registry.jsonl, its evidence, sources/originals/<included source_id>, ids/ledger.jsonl
          build-private only: sources/originals/S01, \(CoverageMap.localPath) and coverage/ceec-rule.json
          vocabulary/records.jsonl (approved entry and sense documents)
          vocabulary/lessons.jsonl (one provenance and usage record per sense; usage.examples and
            usage.collocations are arrays of {english,translation,pos}; pos required for multi-POS
            senses, with at least one example per part of speech.
            Optional usage.card selects the first "example" or "collocation".)
          vocabulary/reviews.jsonl (passed sense reviews) and their local receipts
          vocabulary/audit.json (kind: agent, inputsSHA256 covering all independently reviewed senses)
          vocabulary/release.json (version, corrections; local audit: denominator, coverageSHA256, ruleSHA256)
        Lessons and release use sorted compact JSON without escaped slashes. See VocabularyFixture.swift
        for the input hash calculation. Build never overwrites a pack. Verify rebuilds and compares bytes.
        Validation checks records only. It cannot authenticate a reviewer or establish legal authorization.
        Simulation receipts are restricted to local-* versions with an .invalid wordlist origin.
        """

    static func run(_ arguments: [String]) -> Int32 {
        do {
            if let operation = arguments.first, ["prepare", "import"].contains(operation) {
                try VocabularyBatch.run(arguments)
                return 0
            }
            guard arguments.count == 5, let operation = arguments.first, ["build", "build-private", "verify"].contains(operation)
            else { throw ContractFailure("usage:vocabulary build|build-private|verify --root DIR --out DIR|--pack FILE") }
            let destination = operation == "verify" ? "--pack" : "--out"
            var flags: [String: URL] = [:]
            for i in [1, 3] {
                let value = arguments[i + 1]
                guard ContractRules.present(value), !value.hasPrefix("--") else { throw ContractFailure("missing_path") }
                flags[arguments[i]] = URL(fileURLWithPath: value).standardizedFileURL.resolvingSymlinksInPath()
            }
            guard let root = flags["--root"], let path = flags[destination] else { throw ContractFailure("invalid_flags") }
            let local = operation == "build-private"
            let expected = try VocabularyBuilder.build(root: root, purpose: local ? .privatePreview : .distribution)
            let filename = "LexvaneVocabulary.json"
            let pack: VocabularyPack
            if operation != "verify" {
                guard path.path != root.path, !path.path.hasPrefix(root.path + "/") else {
                    throw ContractFailure("output_overlaps_input")
                }
                pack = try VocabularyPack.decode(expected)
                try CKPaths.ensureDirectory(at: path)
                try expected.write(to: path.appendingPathComponent(filename), options: .withoutOverwriting)
            } else {
                let actual = try Data(contentsOf: path)
                pack = try VocabularyPack.decode(actual)
                guard path.lastPathComponent == filename, actual == expected else {
                    throw ContractFailure("vocabulary_does_not_match_reviewed_inputs")
                }
            }
            let scope = local ? "private" : (pack.version.hasPrefix("local-") ? "simulation" : "records-only")
            print("valid=true command=vocabulary-\(operation) version=\(pack.version) entries=\(Set(pack.words.map(\.entryID)).count) senses=\(pack.words.count) scope=\(scope) sha256=\(CKHash.sha256Hex(of: expected))")
            return 0
        } catch let error as SourceGateFailure {
            if case let .permission(operation, status) = error.reason {
                writeStandardError("vocabulary blocked: \(error.sourceID) \(operation.rawValue)=\(status.rawValue)\n")
            } else {
                writeStandardError("vocabulary blocked: \(error)\n")
            }
            return 65
        } catch {
            writeStandardError("vocabulary blocked: \(error)\n")
            return 65
        }
    }
}

/// The registry, append-only ledger and complete map keep their existing
/// contracts. Only the explicitly named vocabulary files supply lessons.
enum VocabularyBuilder {
    struct Release: Codable {
        let version: String
        let corrections: [VocabularyPack.Correction]
        let denominator: Int?
        let coverageSHA256: String?
        let ruleSHA256: String?
        let privateMappings: [String: String]?

        // Imported versions embed a local map count. Keep only the draft
        // fingerprint in public IDs, including references to older editions.
        func publicVersion(_ value: String) -> String {
            value.replacingOccurrences(of: "^local-[0-9]+-([a-f0-9]{12})$", with: "release-$1",
                                       options: .regularExpression)
        }
    }

    /// One provenance attachment per sense. The entry lists all its attachments.
    /// The sense's sources cover its definition, priority, usage and exclusions.
    struct Lesson: Codable {
        let ref: String
        let author: String
        let method: DerivationMethod
        let model: String?
        let promptHash: String?
        let sourceVersions: [String: String]
        let usage: VocabularyPack.Usage
        let excludedSenseIDs: [String]
        let evidence: [String]?
    }

    private static func canonical<T: Codable>(_ type: T.Type, _ data: Data) throws -> T {
        let result = try JSONDecoder().decode(type, from: data)
        guard try bytes(result) == data else { throw ContractFailure("unexpected_fields_or_noncanonical_\(type)") }
        return result
    }

    static func build(root: URL, purpose: SourcePurpose = .distribution) throws -> Data {
        let rights = try VocabularySources(root: root, purpose: purpose)
        return try assemble(root: root, rights: rights, createAudit: false)
    }

    /// Only the importer's temporary inputs may acquire a new audit. Build
    /// and verify always require the existing audit before reading reviews.
    static func validateImport(staging: URL, rights: VocabularySources) throws {
        _ = try assemble(root: staging, rights: rights, createAudit: true)
    }

    private struct PhraseOnlyPOS: Decodable {
        let lemma: String
        let pos: PartOfSpeech
        let phrase, reason: String

        static func labels(root: URL) throws -> [String: Set<String>] {
            let file = root.appendingPathComponent("vocabulary/phrase-only-pos.jsonl")
            guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
            var result: [String: Set<String>] = [:]
            for line in try CKJSONL.readLines(at: file) {
                let row = try JSONDecoder().decode(Self.self, from: Data(line.utf8))
                guard [row.lemma, row.phrase, row.reason].allSatisfy(ContractRules.present),
                      result[row.lemma, default: []].insert(row.pos.label).inserted else {
                    throw ContractFailure("invalid_or_duplicate_phrase_only_pos:\(row.lemma)")
                }
            }
            return result
        }
    }

    private struct SpellingPreferences: Decodable {
        struct Choice: Decodable {
            let word: String
            let part: String?
            let meaning: String?

            func matches(_ candidate: VocabularyPack.Word) -> Bool {
                candidate.word == word && (part.map(candidate.parts.contains) ?? true)
                    && (meaning.map { $0 == candidate.meaning } ?? true)
            }
        }

        let additionalForms: [String: [String: PartOfSpeech]]
        let restrictedForms: [String: [String: [String]]]
        let defaults: [String: Choice]
        let caseDistinctHeadwords: [String: String]?

        static func read(root: URL) throws -> Self {
            let file = root.appendingPathComponent("vocabulary/spelling-preferences.json")
            guard FileManager.default.fileExists(atPath: file.path) else {
                return .init(additionalForms: [:], restrictedForms: [:], defaults: [:], caseDistinctHeadwords: nil)
            }
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        }
    }

    private static func validateHeadwords(_ lemmas: [String], pairs: [String: String]) throws {
        let grouped = Dictionary(grouping: lemmas, by: SearchIndex.normalizeKey)
        var unmatched = pairs
        for (key, group) in grouped where group.count > 1 {
            let pair = group.sorted()
            guard pair.count == 2, pair[0] != pair[1],
                  pair[0].lowercased() == pair[1].lowercased() else {
                throw ContractFailure("duplicate_headword:\(key)")
            }
            if unmatched[pair[0]] == pair[1] {
                unmatched.removeValue(forKey: pair[0])
            } else if unmatched[pair[1]] == pair[0] {
                unmatched.removeValue(forKey: pair[1])
            } else {
                throw ContractFailure("duplicate_headword:\(key)")
            }
        }
        guard unmatched.isEmpty else {
            throw ContractFailure("unmatched_case_distinct_headwords:\(unmatched.keys.sorted())")
        }
    }

    private static func assemble(root: URL, rights: VocabularySources, createAudit: Bool) throws -> Data {
        let ledger = try IdentityLedger.audit(at: root.appendingPathComponent("ids/ledger.jsonl"))
        let releaseData = try Data(contentsOf: root.appendingPathComponent("vocabulary/release.json"))
        let release = try canonical(Release.self, releaseData)
        let rows = try rights.mapping(release: release, ledger: ledger)
        let publishing = rights.purpose == .distribution && !rights.simulation
        let version = publishing ? release.publicVersion(release.version) : release.version
        guard version.hasPrefix("local-") != publishing else { throw ContractFailure("wrong_vocabulary_scope") }
        let spelling = try SpellingPreferences.read(root: root)
        var unusedForms = spelling.additionalForms
        var unusedRestrictedForms = spelling.restrictedForms
        for change in release.corrections {
            guard try change.referencedSenseIDs().allSatisfy({ ledger.records[$0]?.kind == .sense }) else {
                throw ContractFailure("unknown_historical_sense:\(change.fromVersion)")
            }
        }
        var entries: [String: Entry] = [:], senses: [String: Sense] = [:]
        for line in try CKJSONL.readLines(at: root.appendingPathComponent("vocabulary/records.jsonl")) {
            let record = try ContractJSON.decode(Data(line.utf8))
            let id = record.recordId
            guard let issued = ledger.records[id], !ledger.retiredIds.contains(id),
                  issued.revision == record.document.revision, issued.contentHash == record.contentSha256 else {
                throw ContractFailure("stale_or_unknown_identity:\(id)")
            }
            switch record {
            case .entry(let e) where e.payload.status == .approved && issued.kind == e.payload.entryKind:
                guard entries.updateValue(e, forKey: id) == nil else { throw ContractFailure("duplicate_entry:\(id)") }
            case .sense(let s) where s.payload.status == .approved && issued.kind == .sense && s.payload.usageIds.isEmpty:
                guard senses.updateValue(s, forKey: id) == nil else { throw ContractFailure("duplicate_sense:\(id)") }
            default: throw ContractFailure("unapproved_or_non_vocabulary_record:\(id)")
            }
        }
        let casePairs = spelling.caseDistinctHeadwords ?? [:]
        try validateHeadwords(entries.values.map(\.payload.lemma), pairs: casePairs)
        var lessons: [String: (value: Lesson, hash: String)] = [:]
        for line in try CKJSONL.readLines(at: root.appendingPathComponent("vocabulary/lessons.jsonl")) {
            let bytes = Data(line.utf8)
            let lesson = try canonical(Lesson.self, bytes)
            guard ContractRules.localRef(lesson.ref), ContractRules.present(lesson.author),
                  lesson.method != .aiGenerated || (lesson.model.map(ContractRules.present) == true
                    && lesson.promptHash.map(CKIdentityJSON.hashValid) == true),
                  lessons.updateValue((lesson, CKHash.sha256Hex(of: bytes)), forKey: lesson.ref) == nil else {
                throw ContractFailure("invalid_or_duplicate_provenance:\(lesson.ref)")
            }
        }
        var reviews = try Reviews(root: root, releaseHash: CKHash.sha256Hex(of: releaseData),
                                  simulation: rights.simulation, createAudit: createAudit)
        // Distinct Chinese glosses can still be translations of the same
        // synset or dictionary sense. Never use one as a foil for the other.
        var citedBy = [String: [String]]()
        for (id, sense) in senses {
            guard let ref = sense.payload.provenanceRefs.first else { continue }
            for citation in lessons[ref]?.value.evidence ?? [] {
                citedBy[citation, default: []].append(id)
            }
        }
        var shared = [String: Set<String>]()
        for ids in citedBy.values where ids.count > 1 {
            for id in ids {
                shared[id, default: []].formUnion(ids.filter { senses[id]?.payload.entryId != senses[$0]?.payload.entryId })
            }
        }
        // These are judged translation overlaps, even when the two editors
        // cited different English senses. Key by gloss so new words using
        // either translation participate automatically.
        let overlaps = root.appendingPathComponent("vocabulary/choice-overlaps.json")
        if FileManager.default.fileExists(atPath: overlaps.path) {
            let pairs = try JSONDecoder().decode([[String]].self, from: Data(contentsOf: overlaps))
            let byGloss = Dictionary(grouping: senses.keys) { senses[$0]!.payload.coreMeaningZhHant }
            for pair in pairs {
                guard pair.count == 2, pair[0] != pair[1],
                      let left = byGloss[pair[0]], let right = byGloss[pair[1]] else {
                    throw ContractFailure("unknown_choice_overlap:\(pair)")
                }
                for id in left { shared[id, default: []].formUnion(right) }
                for id in right { shared[id, default: []].formUnion(left) }
            }
        }
        var words: [VocabularyPack.Word] = []
        let dictionary = root.appendingPathComponent("vocabulary/dictionary.jsonl")
        var articles = [String: VocabularyBatch.Article]()
        if FileManager.default.fileExists(atPath: dictionary.path) {
            let decoder = JSONDecoder()
            for line in try CKJSONL.readLines(at: dictionary) {
                let article = try decoder.decode(VocabularyBatch.DictionaryEntry.self, from: Data(line.utf8)).article
                guard articles.updateValue(article, forKey: article.lemma) == nil else {
                    throw ContractFailure("duplicate_published_article:\(article.lemma)")
                }
            }
        }
        for entry in entries.values.sorted(by: { $0.recordId < $1.recordId }) {
            let e = entry.payload
            let key = SearchIndex.normalizeKey(e.lemma)
            var refs = Set<String>()
            let aliases = (e.aliases + e.variants).map(\.text)
            let nounForms = Set(e.senseIds.compactMap { senses[$0]?.payload }.flatMap {
                [$0.nounForm].compactMap { $0 } + ($0.nounAliases ?? [])
            })
            guard nounForms.isSubset(of: aliases) else { throw ContractFailure("unknown_noun_form:\(key)") }
            let baseForms = aliases.filter { !nounForms.contains($0) }
            let orderedIDs = try articles[e.lemma].map {
                try VocabularyBatch.Published.orderedSenses($0, entry: entry, senses: senses).map(\.recordId)
            } ?? e.senseIds
            for id in orderedIDs {
                guard let sense = senses.removeValue(forKey: id), sense.payload.entryId == entry.recordId,
                      sense.payload.provenanceRefs.count == 1, let ref = sense.payload.provenanceRefs.first,
                      let lesson = lessons.removeValue(forKey: ref),
                      let priority = VocabularyPack.Priority(rawValue: sense.payload.priorityTier.rawValue) else {
                    throw ContractFailure("missing_or_mismatched_sense_or_provenance:\(id)")
                }
                refs.insert(ref)
                let s = sense.payload, value = lesson.value
                let ancestry = try rights.check(s.sourceRefs, method: value.method, versions: value.sourceVersions)
                let reviewHash = try reviews.accept(entry: entry, sense: sense, lesson: value, hash: lesson.hash,
                                                    ancestry: ancestry)
                let noun = s.parts == [.noun] ? s.nounForm : nil
                var forms = noun == nil ? baseForms : []
                if noun == nil, let form = s.nounForm { forms.append(form) }
                forms += s.nounAliases ?? []
                if noun == nil, let additions = spelling.additionalForms[e.lemma] {
                    for (form, part) in additions.sorted(by: { $0.key < $1.key }) where s.parts.contains(part) {
                        if !forms.contains(form) { forms.append(form) }
                        unusedForms[e.lemma]?.removeValue(forKey: form)
                    }
                }
                if noun == nil, let additions = spelling.restrictedForms[e.lemma] {
                    for (form, meanings) in additions.sorted(by: { $0.key < $1.key })
                        where meanings.contains(s.coreMeaningZhHant) {
                        if !forms.contains(form) { forms.append(form) }
                        unusedRestrictedForms[e.lemma]?[form]?.removeAll { $0 == s.coreMeaningZhHant }
                    }
                }
                let exclusions = value.excludedSenseIDs + (shared[id] ?? []).subtracting(value.excludedSenseIDs)
                let usage = try value.usage.labeled { raw in
                    guard let part = PartOfSpeech(rawValue: raw) else { throw ContractFailure("unknown_usage_pos:\(id)") }
                    return part.label
                }
                words.append(.init(id: id, entryID: entry.recordId, word: noun ?? e.lemma,
                    aliases: forms, partOfSpeech: s.parts.map(\.label).joined(separator: "・"),
                    meaning: s.coreMeaningZhHant, usage: usage,
                    priority: priority, priorityReason: s.priorityReason,
                    excludedSenseIDs: exclusions.sorted(), sourceIDs: value.sourceVersions.keys.filter { $0 != "S01" }.sorted(),
                    reviewSHA256: reviewHash, replaces: ledger.mergedFrom[id], nounForm: s.nounForm))
            }
            guard refs == Set(e.provenanceRefs) else { throw ContractFailure("entry_provenance_mismatch:\(entry.recordId)") }
        }
        guard senses.isEmpty, lessons.isEmpty, reviews.remaining.isEmpty else { throw ContractFailure("orphan_vocabulary_record") }
        guard unusedForms.values.allSatisfy(\.isEmpty) else {
            throw ContractFailure("unmatched_editorial_forms:\(unusedForms.filter { !$0.value.isEmpty }.keys.sorted())")
        }
        guard unusedRestrictedForms.values.allSatisfy({ $0.values.allSatisfy(\.isEmpty) }) else {
            throw ContractFailure("unmatched_restricted_editorial_forms:\(unusedRestrictedForms)")
        }
        try reviews.validateAudit(words: words)
        // Stable sorting by article alone preserves the editorial order,
        // including the first core sense and interleaved tiers.
        words.sort { entries[$0.entryID]!.payload.lemma < entries[$1.entryID]!.payload.lemma }
        var index: [String: [String]] = [:]
        // Pack postings follow sense order, even when several entries share a form.
        for word in words {
            for form in [word.word] + word.aliases {
                index[SearchIndex.normalizeKey(form), default: []].append(word.id)
            }
        }
        let byID = Dictionary(uniqueKeysWithValues: words.map { ($0.id, $0) })
        var defaults: [String: String] = [:]
        for (form, choice) in spelling.defaults {
            guard let match = index[SearchIndex.normalizeKey(form)]?.compactMap({ byID[$0] }).first(where: {
                $0.priority == .foundational && choice.matches($0)
            }) else {
                throw ContractFailure("unmatched_spelling_default:\(form)")
            }
            defaults[form] = match.id
        }
        if !rows.isEmpty {
            let distinctSpellings = Set(casePairs.flatMap { [$0.key, $0.value] }.map(SearchIndex.normalizeKey))
            try auditCoverage(rows, words: words, index: index, entries: entries, distinctSpellings: distinctSpellings,
                              phraseOnly: PhraseOnlyPOS.labels(root: root))
        }
        let corrections = release.corrections.map { change in
            VocabularyPack.Correction(fromVersion: publishing ? release.publicVersion(change.fromVersion) : change.fromVersion,
                withdrawnQuestionIDs: change.withdrawnQuestionIDs, affectedSenseIDs: change.affectedSenseIDs,
                explanation: change.explanation)
        }
        return try VocabularyPack.encode(version: version, sources: rights.sources, wordlist: rights.wordlist,
            words: words, index: index, corrections: corrections, preferredSenses: defaults)
    }

    private static func auditCoverage(_ rows: [CoverageRow], words: [VocabularyPack.Word],
                                      index: [String: [String]], entries: [String: Entry],
                                      distinctSpellings: Set<String>, phraseOnly: [String: Set<String>]) throws {
        let grouped = Dictionary(grouping: words, by: \.entryID)
        for row in rows {
            guard let item = row.item, let id = row.entryId, let matches = grouped[id],
                  !distinctSpellings.contains(SearchIndex.normalizeKey(item.headword)) || entries[id]?.payload.lemma == item.headword,
                  let candidates = index[SearchIndex.normalizeKey(item.headword)],
                  matches.allSatisfy({ candidates.contains($0.id) || ($0.word == $0.nounForm && index[SearchIndex.normalizeKey($0.word)]?.contains($0.id) == true) }) else {
                throw ContractFailure("coverage_spelling_mismatch:\(row.item?.originalId ?? "unknown")")
            }
            let parts = item.pos.components(separatedBy: "/")
            let labels = parts.compactMap(PartOfSpeech.label)
            let core = matches.filter { $0.priority == .foundational }
            let missing = Set(labels).subtracting(core.flatMap(\.parts))
            guard labels.count == parts.count, missing.isSubset(of: phraseOnly[item.headword] ?? []) else {
                throw ContractFailure("missing_core_pos:\(item.originalId)")
            }
            if row.recordType == .originalItem && !matches.contains(where: { $0.priority == .foundational }) {
                throw ContractFailure("missing_core_pos:\(item.originalId)")
            }
        }
    }

    private struct Reviews {
        let root: URL
        let releaseHash: String
        var remaining: [String: Review] = [:]
        private let audit: VocabularyAudit?
        private var sampled: [String: String] = [:]
        private var highRisk: [String: String] = [:]
        private var inputs: [String: String] = [:]
        private var evidence: [String: String] = [:]

        init(root: URL, releaseHash: String, simulation: Bool, createAudit: Bool) throws {
            self.root = root; self.releaseHash = releaseHash
            inputs["release"] = releaseHash
            if createAudit {
                guard !simulation else { throw ContractFailure("wrong_review_scope") }
                audit = nil
            } else {
                let bytes = try Data(contentsOf: JobLedger.localURL(VocabularyAudit.path, base: root))
                audit = try canonical(VocabularyAudit.self, bytes)
                guard (audit?.kind == .simulation) == simulation else { throw ContractFailure("wrong_review_scope") }
                evidence[VocabularyAudit.path] = CKHash.sha256Hex(of: bytes)
            }
            var ids = Set<String>()
            for line in try CKJSONL.readLines(at: root.appendingPathComponent("vocabulary/reviews.jsonl")) {
                guard case .review(let review) = try ContractJSON.decode(Data(line.utf8)),
                      ids.insert(review.recordId).inserted,
                      remaining.updateValue(review, forKey: review.payload.subjectId) == nil else {
                    throw ContractFailure("invalid_or_duplicate_review")
                }
            }
        }

        mutating func accept(entry: Entry, sense: Sense, lesson: Lesson, hash: String, ancestry: String) throws -> String {
            let id = sense.recordId
            guard let review = remaining.removeValue(forKey: id) else { throw ContractFailure("missing_review:\(id)") }
            let r = review.payload
            let checks = Set(r.checklist.map(\.item))
            guard r.subjectKind == .sense, r.subjectRevision == sense.revision,
                  r.subjectContentSha256 == sense.contentSha256, r.verdict == .passed,
                  audit?.kind == .simulation || !["human", "simulated-human"].contains(r.reviewerModel.lowercased()),
                  r.reviewerSession != lesson.author, checks.isSuperset(of: ["zh-Hant", "priority", "usage", "exclusions", "sources"]),
                  r.checklist.allSatisfy({ $0.result == .passed && Set($0.sourceEvidence).isSubset(of: lesson.sourceVersions.keys) })
            else { throw ContractFailure("incomplete_or_stale_review:\(id)") }
            var binding = VocabularyBuilder.binding(entry: entry.contentSha256, sense: sense.contentSha256,
                                                    lesson: hash, ancestry: ancestry)
            // Hash the reviewed inputs before adding receipts so the audit can
            // cover every sense without depending on its own digest.
            inputs[id] = try VocabularyBuilder.digest(binding)
            if checks.contains("random-sample") || checks.contains("high-risk") {
                guard audit?.kind == .simulation, r.receiptRefs.contains(VocabularyAudit.path),
                      r.reviewerModel == "simulated-human" else {
                    throw ContractFailure("simulation_receipt_required:\(id)")
                }
                binding["release"] = releaseHash
                if checks.contains("random-sample") { sampled[id] = r.reviewerSession }
                if checks.contains("high-risk") { highRisk[id] = r.reviewerSession }
            }
            for ref in r.receiptRefs {
                guard ref.hasPrefix("vocabulary/") else { throw ContractFailure("invalid_review_receipt:\(ref)") }
                if evidence[ref] == nil {
                    let url = try JobLedger.localURL(ref, base: root)
                    let data = try Data(contentsOf: url)
                    guard let text = String(data: data, encoding: .utf8), ContractRules.present(text) else {
                        throw ContractFailure("empty_review_receipt:\(ref)")
                    }
                    evidence[ref] = CKHash.sha256Hex(of: data)
                }
                binding[ref] = evidence[ref]
            }
            guard try VocabularyBuilder.digest(binding) == r.inputHash else {
                throw ContractFailure("review_input_mismatch:\(id)")
            }
            return review.contentSha256
        }

        func validateAudit(words: [VocabularyPack.Word]) throws {
            if let audit {
                try audit.validate(words: words, inputs: inputs, highRisk: highRisk, sampled: sampled)
            } else {
                let audit = try VocabularyAudit(kind: .agent, inputsSHA256: VocabularyBuilder.digest(inputs),
                                                sampleSeed: nil, riskReviews: nil, blindSolves: nil)
                try VocabularyBuilder.bytes(audit).write(to: root.appendingPathComponent(VocabularyAudit.path), options: .atomic)
            }
        }
    }

    static func binding(entry: String, sense: String, lesson: String, ancestry: String) -> [String: String] {
        ["entry": entry, "sense": sense, "lesson": lesson, "ancestry": ancestry]
    }

    static func digest(_ binding: [String: String]) throws -> String {
        try CKHash.sha256Hex(of: Data(CKJSONL.canonicalJSON(binding).utf8))
    }

    static func bytes(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}

extension ExtractedItem {
    // Slashes, optional suffixes and parenthesized forms share a list slot.
    var headword: String {
        String(term.prefix { $0 != "/" && $0 != "(" }).trimmingCharacters(in: .whitespaces)
    }
}

private extension PartOfSpeech {
    var label: String {
        switch self {
        case .noun: "名詞"
        case .verb: "動詞"
        case .adjective: "形容詞"
        case .adverb: "副詞"
        case .pronoun: "代名詞"
        case .preposition: "介系詞"
        case .conjunction: "連接詞"
        case .determiner: "限定詞"
        case .interjection: "感嘆詞"
        }
    }

    static func label(for raw: String) -> String? {
        let name = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". ()"))
        let short: [String: Self] = ["n": .noun, "v": .verb, "adj": .adjective, "adv": .adverb, "pron": .pronoun,
                                     "prep": .preposition, "conj": .conjunction, "det": .determiner, "int": .interjection,
                                     "art": .determiner, "aux": .verb]
        return (Self(rawValue: name) ?? short[name])?.label
    }
}
