@testable import ContentCLI
@testable import ContentModel
import Foundation
import VocabularyFormat
import XCTest

final class VocabularyCommandsTests: XCTestCase {
    private var root: URL!
    private var out: URL { root.deletingLastPathComponent().appendingPathComponent("out") }
    private var pack: URL { out.appendingPathComponent("LexvaneVocabulary.json") }
    private var build: [String] { ["vocabulary", "build", "--root", root.path, "--out", out.path] }
    private var verify: [String] { ["vocabulary", "verify", "--root", root.path, "--pack", pack.path] }

    override func setUpWithError() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        root = temp.appendingPathComponent("content")
        addTeardownBlock { try FileManager.default.removeItem(at: temp) }
        try VocabularyFixture.write(to: root)
    }

    private func replace(_ path: String, _ original: String, _ replacement: String) throws {
        let url = root.appendingPathComponent(path)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains(original))
        try Data(text.replacingOccurrences(of: original, with: replacement).utf8).write(to: url)
    }

    private func blocked(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(CKCLI.run(build), 65, file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pack.path), file: file, line: line)
    }

    private func use(_ variant: VocabularyFixture.Variant) throws {
        root = root.deletingLastPathComponent().appendingPathComponent(String(describing: variant))
        try VocabularyFixture.write(to: root, variant: variant)
    }

    func testParseableVerbCannotBeIgnoredEvenWithMatchingApprovals() throws {
        try use(.ignoredVerb)
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root, purpose: .privatePreview)) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "S01_ignored_parseable_item:p1:l6")
        }
    }

    func testPreparationAddsPhraseEvidenceWithoutReplacingBareSynsets() throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent("vocabulary/release.json"))
        let map = root.appendingPathComponent(CoverageMap.localPath)
        let version = try CoverageMap.read(at: map).0.sourceVersion
        let lexeme: [String: Any] = ["lemma": "glim", "pos": "noun", "forms": [], "variants": [], "reserved": [],
                                     "evidence": ["S16:1-n": "glim · n: light"]]
        let index: [String: Any] = ["versions": ["S01": version], "coverageHash": try CKHash.sha256Hex(ofFileAt: map),
                                    "entries": ["p1:l1": lexeme], "phrases": ["glim": [
                                        "S16:1-n": "a glim · n: light", "S28:7.2": "a glim · adv: slightly"]]]
        try JSONSerialization.data(withJSONObject: index).write(to: root.appendingPathComponent("coverage/local/lexical.json"))
        for path in ["policies/vocabulary.md", "policies/vocabulary-phrases.md",
                     "prompts/vocabulary/writer.md", "prompts/vocabulary/reviewer.md"] {
            let file = root.appendingPathComponent(path)
            try CKPaths.ensureDirectory(at: file.deletingLastPathComponent())
            try Data(path.utf8).write(to: file)
        }
        try VocabularyBatch.run(["prepare", "--root", root.path, "--batch", "phrase", "--words", "glim"])
        let packet = try JobLedger.read(VocabularyBatch.Packet.self, at: root.appendingPathComponent("jobs/vocabulary/phrase/input.json"))
        XCTAssertEqual(packet.entries.first?.evidence, ["S16:1-n": "glim · n: light", "S28:7.2": "a glim · adv: slightly"])
        XCTAssertTrue(packet.policy.contains("vocabulary-phrases.md"))

        let job = root.appendingPathComponent("jobs/vocabulary/phrase")
        let input = job.appendingPathComponent("input.json")
        let expected = try Data(contentsOf: input)
        var previous = try XCTUnwrap(JSONSerialization.jsonObject(with: expected) as? [String: Any])
        previous.removeValue(forKey: "evidence_version")
        previous["policy"] = "policies/vocabulary.md"
        previous["entries"] = [lexeme]
        try JSONSerialization.data(withJSONObject: previous).write(to: input)
        let returns = [job.appendingPathComponent("draft.json"), job.appendingPathComponent("review.json")]
        for url in returns { try Data("unmodified".utf8).write(to: url) }
        let refresh = ["prepare", "--root", root.path, "--batch", "phrase", "--refresh"]
        try VocabularyBatch.run(refresh)
        XCTAssertEqual(try Data(contentsOf: input), expected)
        for url in returns { XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "unmodified") }
        try replace("coverage/local/lexical.json", "slightly", "unrelated")
        XCTAssertThrowsError(try VocabularyBatch.run(refresh)) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "changed_existing_evidence:glim")
        }
        XCTAssertEqual(try Data(contentsOf: input), expected)
    }

    func testIndependentAgentReviewBindsEverySenseWithoutOwnerSampling() throws {
        try use(.agents)
        XCTAssertEqual(CKCLI.run(build), 0)
        try VocabularyFixture.records(root, version: "1.12", variant: .agents, reviewerModel: "review-agent",
                                      reviewerSession: "local-author")
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root)) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "incomplete_or_stale_review:\(VocabularyFixture.sense(1))")
        }
        try VocabularyFixture.records(root, version: "1.12", variant: .agents, reviewerModel: "review-agent",
                                      auditChange: { $0["inputsSHA256"] = String(repeating: "0", count: 64) })
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root)) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "stale_release_audit")
        }
    }

    func testPrivateBuildDoesNotConferDistributionOrBypassAncestorRights() throws {
        try use(.agents)
        try VocabularyFixture.records(root, variant: .agents, reviewerModel: "review-agent")
        let local = ["vocabulary", "build-private", "--root", root.path, "--out", out.path]
        try VocabularyFixture.registry(root, denied: ("BASE", .privatePack, .rejected), agents: true)
        XCTAssertEqual(CKCLI.run(local), 65)
        try VocabularyFixture.registry(root, denied: ("S01", .distribution, .pending), agents: true)
        XCTAssertEqual(CKCLI.run(local), 0)
        XCTAssertEqual(CKCLI.run(verify), 65)
        try VocabularyFixture.registry(root, agents: true)
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root)) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "wrong_vocabulary_scope")
        }
    }

    func testSimulatedSampleCannotClaimRealModelReviews() throws {
        try VocabularyFixture.records(root, reviewerModel: "gemini")
        blocked()
    }

    func testSampleReceiptsCannotOmitRiskOrReuseStaleOrIncorrectBlindAnswers() throws {
        try VocabularyFixture.records(root, auditChange: { $0["riskReviews"] = [] })
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root))
        try VocabularyFixture.records(root, auditChange: { $0["inputsSHA256"] = String(repeating: "0", count: 64) })
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root))
        try VocabularyFixture.records(root, auditChange: { $0["blindSolves"] = [] })
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root))
        try VocabularyFixture.records(root, auditChange: { audit in
            var answers = audit["blindSolves"] as! [[String: Any]]
            answers[0]["selectedIndex"] = 0
            audit["blindSolves"] = answers
        })
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root))
        try VocabularyFixture.records(root, auditChange: { $0["kind"] = "human" })
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root))
    }

    func testRelabeledAncestorOperationInvalidatesTheReviewedPack() throws {
        XCTAssertEqual(CKCLI.run(build), 0)
        try VocabularyFixture.registry(root, denied: ("BASE", .extract, .rejected), ancestor: .reference)
        XCTAssertEqual(CKCLI.run(verify), 65)
    }

    func testCompoundPOSNeedsFoundationalSensesForEveryPart() throws {
        try use(.missingVerb)
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root, purpose: .privatePreview)) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "missing_core_pos:p1:l1")
        }
        try use(.bothParts)
        let words = try VocabularyPack.decode(VocabularyBuilder.build(root: root, purpose: .privatePreview))
        XCTAssertEqual(words.index["glim"], [1, 7].map(VocabularyFixture.sense))
    }

    func testPureReferenceNeedsNoOriginalOrRedistributionAndShipsNoLicenseText() throws {
        try use(.pureReference)
        try FileManager.default.removeItem(at: root.appendingPathComponent("sources/originals/BASE"))
        XCTAssertEqual(CKCLI.run(build), 0)
        let words = try VocabularyPack.decode(Data(contentsOf: pack))
        let source = try XCTUnwrap(words.sources.first { $0.id == "BASE" })
        XCTAssertFalse(source.license.contains("本機合成資料"))
        XCTAssertEqual(source.attribution, "自造底稿，僅供本機整合")
        try VocabularyFixture.registry(root, denied: ("BASE", .reference, .rejected), referenceOnly: true)
        XCTAssertEqual(CKCLI.run(verify), 65)
    }

    func testReferenceOnOnePathCannotWaiveDistributionOnAnother() throws {
        try use(.mixedUse)
        XCTAssertEqual(CKCLI.run(build), 0)
        let words = try VocabularyPack.decode(Data(contentsOf: pack))
        XCTAssertTrue(try XCTUnwrap(words.sources.first { $0.id == "BASE" }).license.contains("本機合成資料"))
        try VocabularyFixture.registry(root, denied: ("BASE", .distribution, .pending))
        XCTAssertEqual(CKCLI.run(verify), 65)
    }

    func testRebuildWithNoQuestionBankKeepsStudyWordsAndStableIndex() throws {
        if let path = ProcessInfo.processInfo.environment["LEXVANE_VOCABULARY_FIXTURE_DIR"] {
            try FileManager.default.copyItem(at: root, to: URL(fileURLWithPath: path))
        }
        XCTAssertEqual(CKCLI.run(build), 0)
        let bytes = try Data(contentsOf: pack)
        let words = try VocabularyPack.decode(bytes)
        XCTAssertEqual(Set(words.words.map(\.entryID)).count, 6)
        XCTAssertEqual(words.words.map(\.id), [6, 1, 7, 5, 2, 4, 3].map(VocabularyFixture.sense))
        XCTAssertEqual(words.words.map(\.priority), [.foundational, .foundational, .supplementary,
                                                   .foundational, .foundational, .foundational, .foundational])
        XCTAssertEqual(words.index["glims"], [VocabularyFixture.sense(1), VocabularyFixture.sense(7)])
        let glim = try XCTUnwrap(words.words.first { $0.id == VocabularyFixture.sense(1) })
        XCTAssertEqual(glim.excludedSenseIDs, [VocabularyFixture.sense(2)])
        XCTAssertEqual(glim.firstUsage, .phrase("a faint glim", translation: "一絲微光"))
        XCTAssertEqual(glim.usage?.examples.map(\.english), ["A glim appeared.", "I saw a glim."])
        XCTAssertEqual(glim.usage?.collocations.map(\.translation), ["一絲微光", "遠處的微光"])
        XCTAssertEqual(words.words[2].usage?.examples.map(\.translation), ["等訊號。"])
        XCTAssertEqual(glim.sourceIDs, ["AUTH", "BASE"])
        XCTAssertEqual(words.sources.first { $0.id == "BASE" }?.attribution, "自造底稿，僅供本機整合")
        XCTAssertEqual(words.corrections.first?.affectedSenseIDs, [VocabularyFixture.sense(8)])
        XCTAssertEqual(words.corrections.first?.withdrawnQuestionIDs.first,
                       VocabularyPack.questionID(entryID: glim.id, direction: "englishToChinese",
                            optionIDs: [4, 1, 3, 5].map(VocabularyFixture.sense)))
        let old = root.appendingPathComponent("records/pilot-230/merged")
        try CKPaths.ensureDirectory(at: old)
        try Data("broken old family".utf8).write(to: old.appendingPathComponent("question.jsonl"))
        try FileManager.default.removeItem(at: pack)
        XCTAssertEqual(CKCLI.run(build), 0)
        XCTAssertEqual(try Data(contentsOf: pack), bytes)
        XCTAssertEqual(CKCLI.run(verify), 0)
        try (bytes + Data([10])).write(to: pack)
        XCTAssertEqual(CKCLI.run(verify), 65)
    }

    func testVerifyRechecksAncestorRightsEvenAfterSuccessfulBuild() throws {
        XCTAssertEqual(CKCLI.run(build), 0)
        try VocabularyFixture.registry(root, denied: ("BASE", .distribution, .rejected))
        XCTAssertEqual(CKCLI.run(verify), 65)
        try VocabularyFixture.registry(root)
        try VocabularyFixture.records(root, version: "local-1.13")
        XCTAssertEqual(CKCLI.run(verify), 65)
    }

    func testDistributionRequiresWordlistReferenceAndLexicalRights() throws {
        try VocabularyFixture.registry(root, denied: ("S01", .reference, .pending))
        blocked()
        try VocabularyFixture.registry(root, denied: ("S01", .extract, .pending))
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root, purpose: .privatePreview))
        try VocabularyFixture.registry(root, denied: ("AUTH", .adapt, .rejected))
        blocked()
        try VocabularyFixture.registry(root, denied: ("BASE", .extract, .pending))
        blocked()
    }

    func testOriginalBytesAndSourceVersionsAreBothPinned() throws {
        try VocabularyFixture.registry(root, edition: "2")
        blocked()
        try VocabularyFixture.registry(root)
        try Data("changed".utf8).write(to: root.appendingPathComponent("sources/originals/S01"))
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root, purpose: .privatePreview))
        try Data("changed".utf8).write(to: root.appendingPathComponent("sources/originals/AUTH"))
        blocked()
    }

    func testMissingRowUnknownCountAndFalseMappingCannotBecomeCoverage() throws {
        let path = CoverageMap.localPath
        let file = root.appendingPathComponent(path)
        let original = try Data(contentsOf: file)
        let lines = try CKJSONL.readLines(at: file)
        try Data((lines.dropLast().joined(separator: "\n") + "\n").utf8).write(to: file)
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root, purpose: .privatePreview))
        try original.write(to: file)
        try replace(path, "\"denominator\":6", "\"denominator\":null")
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root, purpose: .privatePreview))
        try original.write(to: file)
        try replace(path, VocabularyFixture.entry(2), VocabularyFixture.entry(1))
        try VocabularyFixture.records(root)
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root, purpose: .privatePreview)) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "coverage_spelling_mismatch:p1:l2")
        }
        try original.write(to: file)
        try replace(path, "lumo", "lume")
        try VocabularyFixture.records(root)
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root, purpose: .privatePreview)) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "S01_extraction_mismatch")
        }
    }

    func testDraftAndWrongLedgerRevisionCannotShip() throws {
        try VocabularyFixture.records(root, revision: 2)
        blocked()
        try FileManager.default.removeItem(at: root.appendingPathComponent("ids/ledger.jsonl"))
        try VocabularyFixture.records(root, status: "candidate")
        XCTAssertThrowsError(try VocabularyBuilder.build(root: root)) {
            XCTAssertEqual(($0 as? ContractFailure)?.reason, "unapproved_or_non_vocabulary_record:\(VocabularyFixture.entry(1))")
        }
    }

    func testChangedUsageMissingReviewOrChangedEvidenceInvalidateApproval() throws {
        let path = "vocabulary/lessons.jsonl"
        try replace(path, "a faint glim", "an altered glim")
        blocked()
        try replace(path, "an altered glim", "a faint glim")
        try replace("vocabulary/receipts.txt", "通過", "待核")
        blocked()
        try VocabularyFixture.records(root)
        try Data().write(to: root.appendingPathComponent("vocabulary/reviews.jsonl"))
        blocked()
    }

    func testDebugAndUnmodeledDataCannotEnterAnApprovedLesson() throws {
        try VocabularyFixture.records(root, extra: ["debug": true])
        blocked()
        try VocabularyFixture.records(root, extra: ["privateHistory": ["entry"]])
        blocked()
        try VocabularyFixture.records(root, version: "demo-3")
        blocked()
        try VocabularyFixture.registry(root, edition: "debug-1")
        try VocabularyFixture.records(root)
        blocked()
    }

    func testIndependentDictionaryCanIncludeUnlistedWordsWithoutCitingS01() throws {
        try use(.independent)
        try VocabularyFixture.registry(root, denied: ("S01", .reference, .rejected))
        let dictionary = try VocabularyPack.decode(VocabularyBuilder.build(root: root))
        XCTAssertNil(dictionary.wordlist)
        XCTAssertEqual(dictionary.index["unlisted"], [VocabularyFixture.sense(6)])
    }

    func testPendingWordlistShipsOnlyAttributionWithoutOriginalOrMap() throws {
        try VocabularyFixture.registry(root, denied: ("S01", .distribution, .pending))
        try FileManager.default.removeItem(at: root.appendingPathComponent("sources/originals/S01"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("coverage"))
        let data = try VocabularyBuilder.build(root: root)
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let payload = try XCTUnwrap(file["payload"] as? [String: Any])
        XCTAssertNil(payload["coverage"])
        XCTAssertNil(payload["denominator"])
        XCTAssertEqual(payload["wordlist"] as? [String: String], [
            "id": "S01", "title": "高中英文參考詞彙表（111 學年度起適用）",
            "publisher": "大考中心", "locator": "https://local.invalid/S01"
        ])
        let decoded = try VocabularyPack.decode(data)
        XCTAssertFalse(decoded.sources.contains { $0.id == "S01" })
        XCTAssertFalse(decoded.words.contains { $0.sourceIDs.contains("S01") })
    }
}
