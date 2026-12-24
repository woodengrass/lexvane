@testable import ContentCLI
@testable import ContentModel
import Foundation
import VocabularyFormat
import XCTest

final class VocabularyRevisionTests: XCTestCase {
    private var root: URL!
    private var ledger: URL { root.appendingPathComponent("ids/ledger.jsonl") }
    private func job(_ name: String) -> URL { root.appendingPathComponent("jobs/vocabulary/\(name)") }

    private func setUpBatch(compoundPOS: Bool = false) throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        root = temp.appendingPathComponent("content")
        addTeardownBlock { try FileManager.default.removeItem(at: temp) }
        try VocabularyFixture.write(to: root, variant: .agents, compoundPOS: compoundPOS)
        try FileManager.default.removeItem(at: root.appendingPathComponent("vocabulary"))
        let registry = root.appendingPathComponent("sources/registry.jsonl")
        var sources = try SourceRegistry.read(at: registry)
        var lexical = try XCTUnwrap(sources.first { $0.sourceID == "BASE" })
        lexical.sourceID = "S28"
        sources.append(lexical)
        try FileManager.default.copyItem(at: root.appendingPathComponent("sources/originals/BASE"),
                                         to: root.appendingPathComponent("sources/originals/S28"))
        let lines = try sources.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try Data(lines.joined(separator: "\n").utf8).write(to: registry)
        let map = root.appendingPathComponent(CoverageMap.localPath)
        var (header, rows) = try CoverageMap.read(at: map)
        header.status = .notYetAuthored
        for i in rows.indices {
            rows[i].status = .notYetAuthored
            rows[i].entryId = nil
            rows[i].qualifiedActiveTarget = false
        }
        let mapping = try [CKIdentityJSON.line(header)] + rows.map(CKIdentityJSON.line)
        try Data(mapping.joined(separator: "\n").utf8).write(to: map)
        let entry: [String: Any] = ["lemma": "glim", "pos": try XCTUnwrap(rows.first?.item?.pos),
                                    "forms": [], "variants": [], "reserved": [],
                                    "evidence": ["S28:1.1": "glim · noun: a light", "S28:1.2": "glim · noun: a signal",
                                                 "S28:1.3": "glim · noun: a spark", "S28:1.4": "glim · noun: a hint"]]
        let second: [String: Any] = ["lemma": "lumo", "pos": "noun", "forms": [], "variants": [], "reserved": ["glim"],
                                     "evidence": ["S28:2.2": "lumo · noun: a light"]]
        let noun: [String: Any] = ["lemma": "kindness", "pos": "noun", "forms": ["kindness: kindnesses (plural)"],
                                     "variants": [], "reserved": [],
                                     "evidence": ["S28:3.1": "kindness · noun: a kind act"]]
        let language: [String: Any] = ["lemma": "French", "pos": "adjective/noun", "forms": [], "variants": [],
                                       "reserved": [], "evidence": ["S28:5.1": "French · adj: of France",
                                                                   "S28:6.1": "French · name: a language"]]
        let caseVariants = Dictionary(uniqueKeysWithValues: ["GLIM", "Glim"].map { word in
            (word, ["lemma": word, "pos": "noun", "forms": [], "variants": [], "reserved": [],
                    "evidence": ["S28:4.1": "\(word) · noun: a communications system"]] as [String: Any])
        })
        let index: [String: Any] = ["versions": ["S01": header.sourceVersion, "S28": try lexical.sourceVersionHash()],
                                      "coverageHash": try CKHash.sha256Hex(ofFileAt: map),
                                       "additional": caseVariants.merging(["kindness": noun, "French": language]) { first, _ in first },
                                     "entries": ["p1:l1": entry, "p1:l2": second], "phrases": ["glim": ["S28:2.1": "a glim · noun: a hint"]]]
        try JSONSerialization.data(withJSONObject: index).write(to: root.appendingPathComponent("coverage/local/lexical.json"))
        for path in ["policies/vocabulary.md", "policies/vocabulary-phrases.md", "policies/vocabulary-revision.md",
                     "prompts/vocabulary/writer.md", "prompts/vocabulary/reviewer.md"] {
            let file = root.appendingPathComponent(path)
            try CKPaths.ensureDirectory(at: file.deletingLastPathComponent())
            try Data(path.utf8).write(to: file)
        }
    }

    private func prepare(_ name: String, revision: Bool) throws {
        try VocabularyBatch.run(["prepare", "--root", root.path, "--batch", name]
            + (revision ? ["--revise"] : []) + ["--words", "glim"])
    }

    private func submit(_ name: String, _ meanings: [String], verdict: String = "passed",
                        lemma: String = "glim", aliases: [String] = [],
                        ids: [String: String] = [:], reviewed: [String: String]? = nil, pos: String = "noun",
                        supplementary: String? = nil, replaces: [String: [String]] = [:],
                        partsByMeaning: [String: String] = [:]) throws {
        let dir = job(name)
        let refs = ["微光": "S28:1.1", "訊號": "S28:1.2", "火花": "S28:1.3", "暗示": "S28:1.4",
                    "微光（glim）": "S28:1.1", "Ｔ恤（ｇｌｉｍ）": "S28:1.1", "T 恤": "S28:1.1",
                     "給人暗示": "S28:2.1", "亮光": "S28:2.2", "一絲微光": "S28:1.1", "善行": "S28:3.1",
                     "通訊系統": "S28:4.1", "法國的": "S28:5.1", "法語": "S28:6.1"]
        let senses: [[String: Any]] = meanings.map { meaning in
            let edited = name != "initial" && meaning == "微光"
            let example = edited ? "I saw a faint glim." : "There was a \(lemma)."
            var sense: [String: Any] = ["meaning": meaning, "pos": partsByMeaning[meaning] ?? pos,
                    "priority": meaning == supplementary ? "supplementary" : "foundational", "reason": "日常辨義",
                    "refs": [refs[meaning]!], "usage": ["collocations": [], "examples": [[
                        "english": example, "translation": "看見了\(meaning)。"]]]]
            sense["sense_id"] = ids[meaning]
            sense["replaces"] = replaces[meaning]
            return sense
        }
        let draft: [String: Any] = ["input_hash": try CKHash.sha256Hex(ofFileAt: dir.appendingPathComponent("input.json")),
                                    "session": "writer", "model": "author-model",
                                    "entries": [["lemma": lemma, "aliases": aliases, "senses": senses]]]
        let bytes = try JSONSerialization.data(withJSONObject: draft)
        try bytes.write(to: dir.appendingPathComponent("draft.json"))
        let checks = Dictionary(uniqueKeysWithValues: ["zh-Hant", "usage", "exclusions", "priority", "sources"].map { ($0, "已核對") })
        let decisions: [[String: Any]] = meanings.map { meaning in
            var decision: [String: Any] = ["verdict": verdict, "checks": checks]
            decision["sense_id"] = (reviewed ?? ids)[meaning]
            decision["replaces"] = replaces[meaning]
            return decision
        }
        let review: [String: Any] = ["draft_hash": CKHash.sha256Hex(of: bytes), "session": "reviewer", "model": "agent",
                                     "entries": [["lemma": lemma, "senses": decisions]]]
        try JSONSerialization.data(withJSONObject: review).write(to: dir.appendingPathComponent("review.json"))
        try VocabularyBatch.run(["import", "--root", root.path, "--batch", name])
    }

    private func pack() throws -> VocabularyPack {
        try VocabularyPack.decode(VocabularyBuilder.build(root: root, purpose: .privatePreview))
    }

    func testUndoingAMergeRoutesCombinedHistoryToTheFirstReviewedSense() throws {
        try setUpBatch()
        try prepare("initial", revision: false)
        try submit("initial", ["微光", "訊號"])
        let originals = try pack().words.map(\.id)
        try prepare("combine", revision: true)
        try submit("combine", ["微光"], ids: ["微光": "new"], replaces: ["微光": originals])
        let combined = try XCTUnwrap(pack().words.first)
        let prefix = try Data(contentsOf: ledger)
        try prepare("restore", revision: true)
        try submit("restore", ["訊號", "微光"], ids: ["微光": "new", "訊號": "new"],
                   replaces: ["微光": [originals[0]], "訊號": [originals[1]]])
        let restored = try pack().words
        XCTAssertEqual(restored.map(\.replaces), [[originals[1], combined.id], [originals[0]]])
        let retired = try IdentityLedger.audit(at: ledger).retiredIds
        XCTAssertTrue(retired.isSuperset(of: originals + [combined.id]))
        XCTAssertTrue(retired.isDisjoint(with: restored.map(\.id)))
        XCTAssertTrue(try Data(contentsOf: ledger).starts(with: prefix))

        try prepare("combine-again", revision: true)
        try submit("combine-again", ["微光"], ids: ["微光": "new"], replaces: ["微光": restored.map(\.id)])
        let combinedAgain = try XCTUnwrap(pack().words.first)
        try prepare("restore-again", revision: true)
        try submit("restore-again", ["微光", "訊號"], ids: ["微光": "new", "訊號": "new"],
                   replaces: ["微光": [restored[1].id], "訊號": [restored[0].id]])
        XCTAssertEqual(try pack().words.map(\.replaces), [
            [restored[1].id, originals[0], combinedAgain.id],
            [restored[0].id, originals[1], combined.id]
        ])
    }

    func testRevisedSenseOrderSurvivesPriorityAndIdentifierSortingInPackAndIndex() throws {
        try setUpBatch()
        try prepare("initial", revision: false)
        try submit("initial", ["微光", "訊號", "火花"])
        // Put the larger core ID first regardless of the UUIDs the coordinator issued.
        let source = try pack().words.sorted { $0.id > $1.id }
        let ids = Dictionary(uniqueKeysWithValues: source.map { ($0.meaning, $0.id) })
        try prepare("ordered", revision: true)
        try submit("ordered", source.map(\.meaning), aliases: ["glims"], ids: ids, supplementary: source[1].meaning)
        let rebuilt = try pack()
        XCTAssertEqual(rebuilt.words.map(\.id), source.map(\.id))
        XCTAssertEqual(rebuilt.words.first { $0.priority == .foundational }?.id, source[0].id)
        XCTAssertEqual(rebuilt.index["glims"], source.map(\.id))

        let dictionary = root.appendingPathComponent("vocabulary/dictionary.jsonl")
        var row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: dictionary)) as? [String: Any])
        var article = try XCTUnwrap(row["article"] as? [String: Any])
        var senses = try XCTUnwrap(article["senses"] as? [[String: Any]])
        senses.swapAt(0, 2)
        article["senses"] = senses
        row["article"] = article
        try (JSONSerialization.data(withJSONObject: row) + Data([0x0a])).write(to: dictionary)

        let reordered = try pack()
        XCTAssertNotEqual(reordered.version, rebuilt.version)
        XCTAssertEqual(reordered.words.map(\.id), source.reversed().map(\.id))
        XCTAssertEqual(reordered.words.first { $0.priority == .foundational }?.id, source[2].id)
        XCTAssertEqual(reordered.index["glims"], source.reversed().map(\.id))
        try prepare("next", revision: true)
        let packet = try JobLedger.read(VocabularyBatch.Packet.self, at: job("next").appendingPathComponent("input.json"))
        XCTAssertEqual(packet.entries.first?.currentArticle?.senses.compactMap(\.senseId), source.reversed().map(\.id))
    }

    func testEditorialNounImportKeepsPrivateCoverageAndSourceProvenanceSeparate() throws {
        try setUpBatch()
        try prepare("initial", revision: false)
        try submit("initial", ["微光"])
        let map = root.appendingPathComponent(CoverageMap.localPath)
        let mapBefore = try Data(contentsOf: map)
        let release = root.appendingPathComponent("vocabulary/release.json")
        let before = try JSONDecoder().decode(VocabularyBuilder.Release.self, from: Data(contentsOf: release))
        let command = ["prepare", "--root", root.path, "--batch", "additional"]
        XCTAssertThrowsError(try VocabularyBatch.run(command + ["--words", "kindness"]))
        try VocabularyBatch.run(command + ["--additional", "kindness"])
        try VocabularyBatch.run(command + ["--refresh"])
        XCTAssertThrowsError(try submit("additional", ["善行"], lemma: "kindness", pos: "adverb")) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "invalid_editorial_pos:kindness")
        }
        XCTAssertThrowsError(try submit("additional", ["善行"], lemma: "kindness", supplementary: "善行")) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "invalid_editorial_pos:kindness")
        }
        try submit("additional", ["善行"], lemma: "kindness", aliases: ["kindnesses"])
        let after = try JSONDecoder().decode(VocabularyBuilder.Release.self, from: Data(contentsOf: release))
        XCTAssertEqual(after.privateMappings, before.privateMappings)
        XCTAssertEqual(after.denominator, before.denominator)
        XCTAssertEqual(try Data(contentsOf: map), mapBefore)
        let result = try pack()
        let added = try XCTUnwrap(result.words.first { $0.word == "kindness" })
        XCTAssertEqual(result.index["kindness"], [added.id])
        XCTAssertEqual(result.index["kindnesses"], [added.id])
        XCTAssertEqual(added.partOfSpeech, "名詞")
        let records = root.appendingPathComponent("vocabulary/records.jsonl")
        let sense = try XCTUnwrap(CKJSONL.readLines(at: records).map { try ContractJSON.decode(Data($0.utf8)) }
            .first { $0.recordId == added.id })
        guard case .sense(let record) = sense else { return XCTFail("Expected a sense") }
        XCTAssertEqual(record.payload.sourceRefs.map(\.sourceId), ["S28"])
        XCTAssertThrowsError(try VocabularyBatch.run(command + ["--additional", "kindness"])) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "unavailable_or_already_imported:kindness")
        }
    }

    func testEditorialArticleRequiresFoundationalSensesForAllRequestedParts() throws {
        try setUpBatch()
        try prepare("initial", revision: false)
        try submit("initial", ["微光"])
        let command = ["prepare", "--root", root.path, "--batch"]
        try VocabularyBatch.run(command + ["language", "--additional", "French"])
        let input = job("language").appendingPathComponent("input.json")
        let before = try Data(contentsOf: input)
        try VocabularyBatch.run(command + ["language", "--refresh"])
        XCTAssertEqual(try Data(contentsOf: input), before)
        let packet = try JobLedger.read(VocabularyBatch.Packet.self, at: input)
        XCTAssertEqual(packet.entries.first?.pos, "adjective/noun")
        let parts = ["法國的": "adjective", "法語": "noun"]
        let meanings = ["法國的", "法語"]
        XCTAssertThrowsError(try submit("language", meanings, lemma: "French", supplementary: "法語", partsByMeaning: parts)) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "invalid_editorial_pos:French")
        }
        XCTAssertThrowsError(try submit("language", meanings, lemma: "French", partsByMeaning: ["法國的": "adjective", "法語": "adverb"])) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "invalid_editorial_pos:French")
        }
        try submit("language", meanings, lemma: "French", partsByMeaning: parts)
        let words = try pack().words.filter { $0.word == "French" }
        XCTAssertEqual(words.map(\.partOfSpeech), ["形容詞", "名詞"])
        let ids = Dictionary(uniqueKeysWithValues: words.map { ($0.meaning, $0.id) })
        try VocabularyBatch.run(command + ["language-edit", "--revise", "--additional", "French"])
        try VocabularyBatch.run(command + ["language-edit", "--refresh"])
        try submit("language-edit", meanings, lemma: "French", ids: ids, partsByMeaning: parts)
        XCTAssertEqual(try pack().words.filter { $0.word == "French" }.map(\.id), words.map(\.id))
    }

    func testImportHeadwordMatchingPublishedAliasKeepsBothEntriesSearchable() throws {
        try setUpBatch()
        try prepare("initial", revision: false)
        try submit("initial", ["微光"], aliases: ["lumo", "glims"])
        let original = try XCTUnwrap(pack().words.first)
        try VocabularyBatch.run(["prepare", "--root", root.path, "--batch", "second", "--words", "lumo"])
        try submit("second", ["亮光"], lemma: "lumo", aliases: ["glim", "glims"])
        let result = try pack()
        let added = try XCTUnwrap(result.words.first { $0.word == "lumo" })
        XCTAssertEqual(result.words.first { $0.id == original.id }?.aliases, ["lumo", "glims"])
        for key in ["glim", "lumo", "glims"] {
            XCTAssertEqual(result.index[key], [original.id, added.id])
        }
    }

    func testDeclaredCaseDistinctHeadwordsSharePostingsAndKeepSeparateIdentities() throws {
        try setUpBatch()
        try prepare("initial", revision: false)
        try submit("initial", ["微光"])
        let original = try XCTUnwrap(pack().words.first)
        let release = root.appendingPathComponent("vocabulary/release.json")
        let before = try JSONDecoder().decode(VocabularyBuilder.Release.self, from: Data(contentsOf: release))
        let preferences = root.appendingPathComponent("vocabulary/spelling-preferences.json")
        let spelling = """
        {"additionalForms":{},"restrictedForms":{},"defaults":{"GLIM":{"word":"GLIM"},"glim":{"word":"glim"}},
        "caseDistinctHeadwords":{"GLIM":"glim"}}
        """
        try Data(spelling.utf8).write(to: preferences)
        let command = ["prepare", "--root", root.path, "--batch"]
        try VocabularyBatch.run(command + ["acronym", "--additional", "GLIM"])
        try submit("acronym", ["通訊系統"], lemma: "GLIM")
        let added = try XCTUnwrap(pack().words.first { $0.word == "GLIM" })
        XCTAssertNotEqual(added.entryID, original.entryID)
        XCTAssertEqual(try pack().index["glim"], [added.id, original.id])
        XCTAssertEqual(try pack().preferredSenses, ["GLIM": added.id, "glim": original.id])
        let after = try JSONDecoder().decode(VocabularyBuilder.Release.self, from: Data(contentsOf: release))
        XCTAssertEqual(after.privateMappings, before.privateMappings)

        try VocabularyBatch.run(command + ["acronym-edit", "--revise", "--additional", "GLIM"])
        try submit("acronym-edit", ["通訊系統"], lemma: "GLIM", aliases: ["GLIMs"], ids: ["通訊系統": added.id])
        XCTAssertEqual(try pack().index["glims"], [added.id])
        XCTAssertEqual(try pack().words.first { $0.word == "glim" }?.id, original.id)

        try VocabularyBatch.run(command + ["capitalization-typo", "--additional", "Glim"])
        XCTAssertThrowsError(try submit("capitalization-typo", ["通訊系統"], lemma: "Glim")) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "duplicate_headword:glim")
        }
    }

    func testMissingDesignatedPOSRequiresExactPhraseOnlyPair() throws {
        try setUpBatch(compoundPOS: true)
        try prepare("initial", revision: false)
        let list = root.appendingPathComponent("vocabulary/phrase-only-pos.jsonl")
        try CKPaths.ensureDirectory(at: list.deletingLastPathComponent())
        let unrelated = """
        {"lemma":"lumo","pos":"verb","phrase":"lumo up","reason":"僅見於片語"}
        {"lemma":"glim","pos":"adverb","phrase":"glim away","reason":"僅見於片語"}

        """
        try Data(unrelated.utf8).write(to: list)
        XCTAssertThrowsError(try submit("initial", ["微光"])) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "missing_core_pos:p1:l1")
        }
        let matching = #"{"lemma":"glim","pos":"verb","phrase":"glim up","reason":"僅見於片語"}"#
        try Data((unrelated + matching).utf8).write(to: list)
        try VocabularyBatch.run(["import", "--root", root.path, "--batch", "initial"])
        let result = try pack()
        XCTAssertEqual(result.words.map(\.partOfSpeech), ["名詞"])
        XCTAssertEqual(result.index["glim"], result.words.map(\.id))
    }

    func testPhraseEvidenceCannotSupplyAWordAnswerEvenAfterReview() throws {
        try setUpBatch()
        try prepare("phrase", revision: false)
        XCTAssertThrowsError(try submit("phrase", ["給人暗示"])) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "invalid_usage_or_source:glim#1")
        }
    }

    func testImportRejectsLatinAnnotationsEvenInPassedReviews() throws {
        for (batch, meaning) in [("annotation", "微光（glim）"), ("fullwidth", "Ｔ恤（ｇｌｉｍ）")] {
            try setUpBatch()
            try prepare(batch, revision: false)
            XCTAssertThrowsError(try submit(batch, [meaning])) {
                XCTAssertEqual(($0 as? ContractFailure)?.reason, "latin_in_meaning:glim#1:content/meanings-without-english-notes.adr.md")
            }
        }
        try setUpBatch()
        try prepare("intrinsic", revision: false)
        try submit("intrinsic", ["T 恤"])
        XCTAssertEqual(try pack().words.map(\.meaning), ["T 恤"])
    }

    func testWordEvidenceDistinguishesCollocationsAndTheTwoGrammaticalExceptions() {
        func allows(_ word: String, _ titles: [String], collocations: Bool = false) -> Bool {
            let refs = titles.indices.map { "S28:1.\($0 + 1)" }
            let evidence = Dictionary(uniqueKeysWithValues: zip(refs, titles.map { "\($0) · adv: usage" }))
            let lexeme = VocabularyBatch.Lexeme(lemma: word, variants: [], pos: "adv.", forms: [],
                                                reserved: [], evidence: evidence)
            return lexeme.supportsWordSense(refs, hasCollocations: collocations)
        }
        XCTAssertTrue(allows("few", ["a few"]))
        XCTAssertTrue(allows("little", ["a little"]))
        XCTAssertTrue(allows("rain", ["rain", "heavy rain"], collocations: true))
        XCTAssertFalse(allows("lot", ["a lot"]))
        XCTAssertFalse(allows("after", ["look after"], collocations: true))
        XCTAssertFalse(allows("after", ["after", "look after"]))
        XCTAssertFalse(allows("little", ["little by little"]))
    }

    func testReviewedReplacementKeepsProgressAndWithdrawsOnlyRemovedSenses() throws {
        try setUpBatch()
        try prepare("initial", revision: false)
        try submit("initial", ["微光", "訊號", "火花"])
        let original = try pack()
        let old = Dictionary(uniqueKeysWithValues: original.words.map { ($0.meaning, $0.id) })
        let before = try IdentityLedger.audit(at: ledger)
        try prepare("edit", revision: true)
        try prepare("obsolete", revision: true)
        try VocabularyBatch.run(["prepare", "--root", root.path, "--batch", "edit", "--refresh"])
        let data = try Data(contentsOf: job("edit").appendingPathComponent("input.json"))
        let packet = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entries = try XCTUnwrap(packet["entries"] as? [[String: Any]])
        let current = try XCTUnwrap(entries.first?["current_article"] as? [String: Any])
        XCTAssertEqual((current["senses"] as? [[String: Any]])?.compactMap { $0["meaning"] as? String }, ["微光", "訊號", "火花"])
        XCTAssertEqual((current["senses"] as? [[String: Any]])?.compactMap { $0["sense_id"] as? String },
                       ["微光", "訊號", "火花"].compactMap { old[$0] })

        let replacement = ["暗示", "訊號", "微光"]
        let ids = ["暗示": "new", "訊號": old["訊號"]!, "微光": old["微光"]!]
        XCTAssertThrowsError(try submit("edit", replacement, verdict: "changes_requested", ids: ids)) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "review_not_passed:glim#1:changes_requested")
        }
        XCTAssertEqual(try IdentityLedger.audit(at: ledger).terminalHash, before.terminalHash)
        try submit("edit", replacement, ids: ids)
        let updated = try pack()
        let now = Dictionary(uniqueKeysWithValues: updated.words.map { ($0.meaning, $0.id) })
        XCTAssertEqual(updated.words.count, replacement.count)
        XCTAssertEqual(now["微光"], old["微光"])
        XCTAssertEqual(now["訊號"], old["訊號"])
        XCTAssertFalse(old.values.contains(try XCTUnwrap(now["暗示"])))
        XCTAssertEqual(updated.words.first { $0.meaning == "微光" }?.primaryExample, "I saw a faint glim.")
        let word = try XCTUnwrap(original.words.first?.entryID)
        XCTAssertEqual(Set(updated.words.map(\.entryID)), [word])
        let after = try IdentityLedger.audit(at: ledger)
        XCTAssertEqual(after.records[word]?.revision, 2)
        XCTAssertNotEqual(after.records[word]?.contentHash, before.records[word]?.contentHash)
        XCTAssertEqual(after.records[old["微光"]!]?.revision, 2)
        XCTAssertEqual(after.records[old["訊號"]!], before.records[old["訊號"]!])
        XCTAssertEqual(after.retiredIds, [old["火花"]!])
        let originalEdition = String(original.version.prefix { $0 != ":" })
        XCTAssertEqual(updated.corrections.map(\.fromVersion), [originalEdition])
        XCTAssertEqual(updated.corrections.first?.affectedSenseIDs, [old["火花"]!])
        let articles = try CKJSONL.readLines(at: root.appendingPathComponent("vocabulary/dictionary.jsonl"))
        XCTAssertEqual(articles.count, 1)
        XCTAssertTrue(articles[0].contains("暗示"))
        XCTAssertFalse(articles[0].contains("火花"))
        XCTAssertThrowsError(try submit("obsolete", replacement, ids: ids)) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "changed_batch_or_stale_verdict")
        }
        XCTAssertThrowsError(try VocabularyBatch.run(["prepare", "--root", root.path, "--batch", "obsolete", "--refresh"])) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "changed_published_article:glim")
        }
        try prepare("later", revision: true)
        try submit("later", ["訊號", "微光", "暗示"], ids: now)
        XCTAssertEqual(try pack().corrections.map(\.fromVersion), [originalEdition])
    }

    func testWordingRevisionNeedsOneConfirmedPredecessorAndRetainsItsIdentity() throws {
        try setUpBatch()
        try prepare("initial", revision: false)
        try submit("initial", ["微光", "火花"])
        let old = try Dictionary(uniqueKeysWithValues: pack().words.map { ($0.meaning, $0.id) })
        let light = try XCTUnwrap(old["微光"])
        let before = try IdentityLedger.audit(at: ledger)
        try prepare("edit", revision: true)
        let meanings = ["暗示", "一絲微光"]
        let ids = ["暗示": "new", "一絲微光": light]
        XCTAssertThrowsError(try submit("edit", meanings)) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "invalid_sense_identity:glim#1")
        }
        XCTAssertThrowsError(try submit("edit", meanings, ids: ids, reviewed: ["暗示": "new", "一絲微光": "new"])) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "invalid_sense_identity:glim#2")
        }
        XCTAssertThrowsError(try submit("edit", meanings, ids: ["暗示": light, "一絲微光": light])) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "invalid_sense_identity:glim#2")
        }
        XCTAssertEqual(try IdentityLedger.audit(at: ledger).terminalHash, before.terminalHash)
        try submit("edit", meanings, ids: ids)
        let result = try pack()
        XCTAssertEqual(result.words.first { $0.meaning == "一絲微光" }?.id, light)
        XCTAssertFalse(old.values.contains(try XCTUnwrap(result.words.first { $0.meaning == "暗示" }?.id)))
        let after = try IdentityLedger.audit(at: ledger)
        XCTAssertEqual(after.records[light]?.revision, 2)
        XCTAssertEqual(after.records[light]?.semanticHash, before.records[light]?.semanticHash)
        XCTAssertEqual(after.retiredIds, [old["火花"]!])
        XCTAssertEqual(result.corrections.first?.affectedSenseIDs, [old["火花"]!])
    }
}
