import CryptoKit
import XCTest
@testable import Lexvane

final class BundledVocabularyTests: XCTestCase {
    func testOnlyRootResourceLoadsAndDamageIsNotAbsence() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).bundle")
        let nested = root.appending(path: "en.lproj")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "LexvaneVocabulary.json"
        try Data("broken".utf8).write(to: nested.appending(path: name))
        let bundle = try XCTUnwrap(Bundle(url: root))
        XCTAssertNil(try BundledVocabulary.load(from: bundle))
        try Data("broken".utf8).write(to: root.appending(path: name))
        XCTAssertThrowsError(try BundledVocabulary.load(from: bundle))
    }

    func testPackPreservesSenseOrderUsageExclusionsAndHistoricalQuestion() throws {
        let core = "lx:sense:00000000-0000-0000-0000-000000000002"
        let later = "lx:sense:00000000-0000-0000-0000-000000000001"
        let retired = "lx:sense:00000000-0000-0000-0000-000000000003"
        let digest = String(repeating: "a", count: 64)
        let base: [String: Any] = [
            "entryID": "lx:word:00000000-0000-0000-0000-000000000004",
            "word": "glim", "aliases": ["glims"], "partOfSpeech": "名詞",
            "priorityReason": "編輯分級", "sourceIDs": ["S01", "Z1"], "reviewSHA256": digest
        ]
        let words = [
            base.merging(["id": core, "priority": "foundational", "meaning": "微光",
                          "example": "", "translation": "", "excludedSenseIDs": [later],
                          "firstUsage": ["phrase": ["_0": "a glim"]]]) { _, new in new },
            base.merging(["id": later, "priority": "deferred", "meaning": "燈",
                          "example": "Light the glim.", "translation": "點燈。", "excludedSenseIDs": [core],
                          "firstUsage": ["example": [String: String]()]]) { _, new in new }
        ]
        let payload: [String: Any] = [
            "schema": "lexvane.vocabulary.v1", "version": "2", "denominator": 1, "words": words,
            "index": ["glim": [core, later], "glims": [core, later]],
            "sources": ["S01", "Z1"].map { ["id": $0, "version": "1", "sourceVersion": digest,
                "contentSHA256": digest, "attribution": "自造", "license": "本機測試"] },
            "coverage": [["originalID": "1", "term": "glim", "senseIDs": [core]]],
            "corrections": [["fromVersion": "1", "affectedSenseIDs": [retired], "explanation": "撤回舊題",
                             "withdrawnQuestionIDs": ["\(retired)|chineseToEnglish|\(core),\(retired)"]]]
        ]
        func load(_ document: [String: Any]) throws -> BundledVocabulary {
            let bytes = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .withoutEscapingSlashes])
            let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let data = Data("{\"payload\":".utf8) + bytes + Data(",\"sha256\":\"\(sha)\"}".utf8)
            let original = try BundledVocabulary(data: data)
            let index = try VocabularyIndex(VocabularyPack.decode(data)).encoded(source: data)
            let digest = VocabularyIndex.digest(index)
            let fast = try BundledVocabulary.indexed(data: data, index: index, digest: digest)
            XCTAssertEqual(fast.catalog.words, original.catalog.words)
            XCTAssertThrowsError(try BundledVocabulary.indexed(data: data + Data([0]), index: index, digest: digest))
            return fast
        }
        let pack = try load(payload)
        XCTAssertEqual(pack.sources.map(\.id), ["S01", "Z1"])
        XCTAssertEqual(pack.catalog.version, "2")
        let matches = pack.catalog.search("GLIMS")
        XCTAssertEqual(matches.map(\.id), [core, later])
        let importPreview = pack.catalog.preview("glims", enrolled: [])
        XCTAssertEqual(importPreview.newWords.map(\.id), [core])
        XCTAssertEqual(importPreview.rows.first?.other.map(\.id), [later])
        XCTAssertEqual(matches.first?.excludedOptionIDs, [later])
        XCTAssertEqual(matches.first?.example, "")
        XCTAssertEqual(matches.first?.translation, "")
        XCTAssertEqual(matches.first?.usageDetail(), .usage(english: "a glim", translation: nil))
        XCTAssertEqual(pack.catalog.dictionary[core]?.senses.first?.collocations.map(\.english), ["a glim"])
        XCTAssertEqual(matches.last?.firstUsage, .example)
        XCTAssertEqual(matches.last?.usageDetail(), .usage(english: "Light the glim.", translation: "點燈。"))
        let correction = try XCTUnwrap(pack.catalog.corrections.first)
        XCTAssertEqual(correction.fromVersion, "1")
        XCTAssertEqual(correction.affectedSenseIDs, [retired])
        XCTAssertEqual(correction.explanation, "撤回舊題")
        XCTAssertEqual(correction.withdrawnQuestions, [
            Exercise.QuestionID(entryID: retired, direction: .chineseToEnglish, optionIDs: [retired, core])
        ])

        var updated = payload
        updated["schema"] = "lexvane.vocabulary.v2"
        var revised = words
        for i in revised.indices {
            for key in ["example", "translation", "firstUsage"] { revised[i][key] = nil }
        }
        revised[0]["usage"] = ["examples": [["english": "A glim appeared.", "translation": "出現了微光。"],
                                            ["english": "A glim faded.", "translation": "微光消失了。"]],
                               "collocations": [["english": "a faint glim", "translation": "一絲微光"],
                                                ["english": "a distant glim", "translation": "遠處的微光"]],
                               "card": "collocation"] as [String: Any]
        revised[1]["usage"] = ["examples": [["english": "Light the glim.", "translation": "點燈。"]],
                               "collocations": []]
        updated["words"] = revised
        let catalog = try load(updated).catalog
        let hits = catalog.dictionaryMatches(catalog.search("glims"))
        XCTAssertEqual(hits.map(\.id), [core])
        let entry = try XCTUnwrap(catalog.dictionary[later])
        XCTAssertEqual(entry.id, base["entryID"] as? String)
        XCTAssertEqual(entry.senses.map(\.id), [core, later])
        XCTAssertEqual(entry.senses[0].examples.map(\.translation), ["出現了微光。", "微光消失了。"])
        XCTAssertEqual(entry.senses[0].collocations.map(\.english), ["a faint glim", "a distant glim"])
        XCTAssertEqual(entry.senses[1].examples.map(\.english), ["Light the glim."])
        XCTAssertEqual(hits.first?.usageDetail(), .usage(english: "a faint glim", translation: "一絲微光"))
    }
}
