import ContentModel
import Foundation
import VocabularyFormat
import XCTest

final class VocabularyFormatTests: XCTestCase {
    private let sense = "lx:sense:a383110d-d66d-4d82-8b50-abd495f5e918"
    private let entry = "lx:word:a383110d-d66d-4d82-8b50-abd495f5e918"
    private let digest = String(repeating: "a", count: 64)

    // Recompute the envelope digest independently, including for malformed payloads.
    private func file(change: (inout [String: Any], inout [String: Any]) -> Void = { _, _ in }) throws -> Data {
        var word: [String: Any] = [
            "id": sense, "entryID": entry, "word": "glim", "aliases": ["glims"], "partOfSpeech": "名詞",
            "meaning": "微光", "example": "", "translation": "", "priority": "foundational",
            "priorityReason": "基本義", "excludedSenseIDs": [], "sourceIDs": ["S01", "Z1"], "reviewSHA256": digest
        ]
        var pack: [String: Any] = [
            "schema": "lexvane.vocabulary.v1", "version": "1.0", "denominator": 1,
            "index": ["glim": [sense], "glims": [sense]], "corrections": [],
            "sources": ["S01", "Z1"].map { ["id": $0, "version": "1", "sourceVersion": digest,
                "contentSHA256": digest, "attribution": "自造", "license": "本機工程專用"] },
            "coverage": [["originalID": "p1:l1", "term": "glim", "senseIDs": [sense]]]
        ]
        change(&word, &pack)
        pack["words"] = [word]
        let payload = try JSONSerialization.data(withJSONObject: pack, options: [.sortedKeys, .withoutEscapingSlashes])
        let sha = CKHash.sha256Hex(of: payload)
        return try JSONSerialization.data(withJSONObject: ["payload": pack, "sha256": sha],
                                          options: [.sortedKeys, .withoutEscapingSlashes])
    }

    func testDecoderRejectsDamageAndUnmodeledData() throws {
        let bytes = try file()
        XCTAssertEqual(try VocabularyPack.decode(bytes).words.first?.id, sense)
        let corrupted = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "微光", with: "月光")
        XCTAssertThrowsError(try VocabularyPack.decode(Data(corrupted.utf8)))
        XCTAssertThrowsError(try VocabularyPack.decode(file { _, pack in pack["personalHistory"] = ["private"] }))
        XCTAssertThrowsError(try VocabularyPack.decode(file { word, _ in word["partOfSpeech"] = nil }))
    }

    func testValidDigestCannotExcuseInvalidLessonsOrDanglingReferences() throws {
        _ = try VocabularyPack.decode(file())
        XCTAssertThrowsError(try VocabularyPack.decode(file { word, _ in word["meaning"] = "English only" }))
        XCTAssertThrowsError(try VocabularyPack.decode(file { word, _ in word["priority"] = "deferred" }))
        XCTAssertThrowsError(try VocabularyPack.decode(file { word, _ in word["firstUsage"] = ["example": [:]] }))
        XCTAssertThrowsError(try VocabularyPack.decode(file { word, _ in word["excludedSenseIDs"] = ["missing"] }))
        XCTAssertThrowsError(try VocabularyPack.decode(file { _, pack in pack["version"] = "demo-3" }))
        XCTAssertThrowsError(try VocabularyPack.decode(file { _, pack in pack["denominator"] = 2 }))
        XCTAssertThrowsError(try VocabularyPack.decode(file { _, pack in pack["index"] = ["glim": [sense]] }))
        XCTAssertThrowsError(try VocabularyPack.decode(file { _, pack in
            pack["corrections"] = [["fromVersion": "0.9", "withdrawnQuestionIDs": [],
                                    "affectedSenseIDs": ["unknown"], "explanation": "修正義項"]]
        }))
    }
}
