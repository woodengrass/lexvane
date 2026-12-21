import ContentCLI
@testable import ContentModel
import Foundation

/// Entirely invented data. S01 is the registry slot in this isolated test root.
/// No license, review or material from the repository is used.
enum VocabularyFixture {
    enum Variant {
        case standard, agents, ignoredVerb, bothParts, missingVerb, pureReference, mixedUse, independent
        var count: Int { self == .ignoredVerb ? 5 : terms.count }
        var compound: Bool { self == .bothParts || self == .missingVerb }
    }
    private static let terms = ["glim", "lumo", "veln", "spro", "kiva", "drel"]
    private static let meanings = ["微光", "亮光", "窄橋", "布袋", "短笛", "跳躍", "訊號"]
    private static let evidence = "本機合成資料的模擬核對結果：通過。不得散布，不代表任何真實授權。"

    static func entry(_ n: Int) -> String { "lx:word:dcfb51bc-41b7-43f3-8d10-92b885c65b4\(n)" }
    static func sense(_ n: Int) -> String { "lx:sense:f6138110-a346-4acc-b574-2baa64a6a2b\(n)" }

    private static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func write(to root: URL, variant: Variant = .standard, compoundPOS: Bool = false) throws {
        let rule = PDFParseRule(version: "space-v1", pattern: "^([a-z]+) ([a-z./]+) ([0-9]+)$",
                                termGroup: 1, posGroup: 2, levelGroup: 3,
                                ignoredPatterns: variant == .ignoredVerb ? ["^.* verb [0-9]+$"] : [])
        for path in ["ids", "coverage/local", "sources/originals", "vocabulary"] {
            try CKPaths.ensureDirectory(at: root.appendingPathComponent(path))
        }
        try Data(evidence.utf8).write(to: root.appendingPathComponent("sources/notice.txt"))
        let original = root.appendingPathComponent("sources/originals/S01")
        try pdf(compound: variant.compound || compoundPOS).write(to: original)
        for id in ["AUTH", "BASE"] {
            try Data("自行編寫 \(id)：\(meanings.joined(separator: "、"))".utf8)
                .write(to: root.appendingPathComponent("sources/originals/\(id)"))
        }
        try registry(root, referenceOnly: variant == .pureReference, agents: variant == .agents)
        let registry = try SourceRegistry.read(at: root.appendingPathComponent("sources/registry.jsonl"))
        let source = registry[0]
        let version = try source.sourceVersionHash()
        let extraction = try PDFExtractor.extract(file: original, rule: rule)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(rule).write(to: root.appendingPathComponent("coverage/ceec-rule.json"))
        let header = CoverageHeader(recordType: "header", sourceVersion: version, url: source.locator,
            cutoff: "2026-12-18", inventoryRefs: ["S01"], parseRule: rule.version,
            contentHash: extraction.contentHash, denominator: variant.count, extractionAudit: extraction,
            status: .mapped, complete: true)
        var lines = [try CKIdentityJSON.line(header)]
        for (i, item) in extraction.items.enumerated() {
            lines.append(try CKIdentityJSON.line(CoverageRow(recordType: .originalItem, sourceVersion: version,
                item: item, entryId: entry(i + 1), status: .mapped, qualifiedActiveTarget: true,
                reason: "自造單頁逐行對照", evidenceRefs: ["S01"])))
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: root.appendingPathComponent(CoverageMap.localPath))
        if variant == .agents {
            try records(root, version: "1.12", variant: variant, reviewerModel: "review-agent")
        } else {
            try records(root, variant: variant)
        }
    }

    static func registry(_ root: URL, denied: (String, SourceOperation, PermissionStatus)? = nil,
                         edition: String = "1", ancestor: SourceOperation = .extract, referenceOnly: Bool = false,
                         agents: Bool = false) throws {
        var rows = Data()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        for id in ["S01", "AUTH", "BASE"] {
            var permissions: [String: SourcePermission] = [:]
            for operation in SourceOperation.allCases {
                var status = denied?.0 == id && denied?.1 == operation ? denied!.2 : .allowed
                if referenceOnly && id == "BASE" && operation != .reference { status = .pending }
                permissions[operation.rawValue] = SourcePermission(status: status, evidence: "notice.txt", quote: evidence)
            }
            let original = root.appendingPathComponent("sources/originals/\(id)")
            let host = agents ? "example.org" : "local.invalid"
            let source = SourceRecord(sourceID: id, locator: "https://\(host)/\(id)", version: id == "BASE" ? edition : "1",
                publicationDate: "2020-07-31", effectiveFrom: 111, effectiveTo: nil,
                kind: id == "S01" ? "ceec_wordlist" : "dictionary", examYear: nil, retrievedAt: "2026-12-18T00:00:00Z",
                contentSHA256: referenceOnly && id == "BASE" ? nil : try CKHash.sha256Hex(ofFileAt: original),
                contentSHA256Reason: referenceOnly && id == "BASE" ? "Citation only" : nil,
                attribution: id == "BASE" ? "自造底稿，僅供本機整合" : "自造 \(id)，非正式詞庫",
                licenseTextRef: "notice.txt", permissions: permissions,
                ancestors: id == "AUTH" && !referenceOnly ? [.init(sourceID: "BASE", operations: [ancestor])] : [])
            rows.append(try encoder.encode(source)); rows.append(10)
        }
        try rows.write(to: root.appendingPathComponent("sources/registry.jsonl"))
    }

    private static func release(_ root: URL, version: String, count: Int) throws {
        let correction: [String: Any] = [
            "fromVersion": "local-1.11", "affectedSenseIDs": [sense(8)],
            "withdrawnQuestionIDs": ["\(sense(1))|englishToChinese|\([1, 3, 4, 5].map(sense).joined(separator: ","))"],
            "explanation": "舊義項的例句有誤，請參考新版釋義。"
        ]
        try json(["version": version, "corrections": [correction], "denominator": count,
            "coverageSHA256": try CKHash.sha256Hex(ofFileAt: root.appendingPathComponent(CoverageMap.localPath)),
            "ruleSHA256": try CKHash.sha256Hex(ofFileAt: root.appendingPathComponent("coverage/ceec-rule.json"))])
            .write(to: root.appendingPathComponent("vocabulary/release.json"))
    }

    static func records(_ root: URL, status: String = "approved", revision: Int = 1,
                        extra: [String: Any] = [:], version: String = "local-1.12", variant: Variant = .standard,
                        reviewerModel: String = "simulated-human", reviewerSession: String = "local-reviewer",
                        auditChange: (inout [String: Any]) -> Void = { _ in }) throws {
        try release(root, version: version, count: variant.count)
        var versions = try SourceRegistry.validate(at: root.appendingPathComponent("sources/registry.jsonl")).sourceVersions
        if variant == .independent { versions["S01"] = nil }
        let sources = try SourceRegistry.read(at: root.appendingPathComponent("sources/registry.jsonl"))
        let edges = Dictionary(uniqueKeysWithValues: sources.map { ($0.sourceID, $0.ancestors) }).filter { versions[$0.key] != nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let ancestry = try CKHash.sha256Hex(of: encoder.encode(edges))
        let receipt = "vocabulary/receipts.txt"
        try Data(evidence.utf8).write(to: root.appendingPathComponent(receipt))
        let ledger = root.appendingPathComponent("ids/ledger.jsonl")
        let releaseHash = try CKHash.sha256Hex(ofFileAt: root.appendingPathComponent("vocabulary/release.json"))
        var documents = Data(), lessons = Data(), reviews = Data()
        var bindings: [Int: [String: String]] = [:]
        var registrations: [IdentityRegistration] = []
        func document(_ kind: String, _ id: String, _ payload: [String: Any]) throws -> ContractRecord {
            try ContractJSON.seal(json(["schema": "lexvane.content.v1", "kind": kind, "record_id": id,
                                       "revision": revision, "content_sha256": "", "payload": payload]))
        }
        func register(_ record: ContractRecord, kind: IdentityKind) throws {
            let digest = record.contentSha256
            registrations.append(.init(id: record.recordId,
                draft: .init(kind: kind, issuanceKey: record.recordId, contentHash: digest, semanticHash: digest, vendorIds: []),
                observations: [.init(recordId: record.recordId, revision: revision, contentSha256: digest)],
                reason: "local simulation", evidenceRefs: [receipt]))
            documents.append(try ContractJSON.line(record))
        }
        for n in 1...variant.count {
            let ids = n == 1 ? [1, 7] : [n]
            let word = try document("entry", entry(n), [
                "entry_kind": "word", "lemma": variant == .independent && n == 6 ? "unlisted" : terms[n - 1], "sense_ids": ids.map(sense),
                "aliases": n == 1 ? [["text": "glims", "entry_id": entry(n)]] : [], "variants": [],
                "provenance_refs": ids.map { "lesson/\($0)" }, "status": status])
            try register(word, kind: .word)
            for i in ids {
                let ref = "lesson/\(i)"
                var origins: [[String: Any]] = [["source_id": "S01", "operations": ["extract"]],
                                               ["source_id": "AUTH", "operations": ["adapt"]]]
                if variant == .independent { origins.removeFirst() }
                if variant == .pureReference || variant == .mixedUse {
                    origins.insert(["source_id": "BASE", "operations": ["reference"]], at: 0)
                }
                let topic = try document("sense", sense(i), [
                    "entry_id": entry(n), "pos": n == 6 || (i == 7 && variant.compound) ? "verb" : "noun",
                    "core_meaning_zh_hant": meanings[i - 1],
                    "priority_tier": i == 7 && variant != .bothParts ? "supplementary" : "foundational", "priority_reason": "編輯分級",
                    "usage_ids": [], "provenance_refs": [ref], "status": status,
                    "source_refs": origins])
                try register(topic, kind: .sense)
                let examples = [
                    ("A glim appeared.", "出現了一道微光。"), ("The lumo woke me.", "亮光把我照醒了。"),
                    ("We crossed the veln.", "我們走過窄橋。"), ("I filled the spro.", "我裝滿了布袋。"),
                    ("She played the kiva.", "她吹了短笛。"), ("Can you drel?", "你會跳躍嗎？"),
                    ("Wait for the glim.", "等訊號。")
                ]
                let (english, translation) = examples[i - 1]
                var usage: [String: Any] = ["examples": [["english": english, "translation": translation]], "collocations": []]
                if i == 1 {
                    usage["examples"] = [["english": english, "translation": translation],
                                         ["english": "I saw a glim.", "translation": "我看到微光。"]]
                    usage["collocations"] = [["english": "a faint glim", "translation": "一絲微光"],
                                             ["english": "a distant glim", "translation": "遠處的微光"]]
                    usage["card"] = "collocation"
                }
                if i == 3 { usage["card"] = "example" }
                let lesson: [String: Any] = ["ref": ref, "usage": usage, "method": "adapt",
                    "author": "local-author", "sourceVersions": versions, "excludedSenseIDs": i <= 2 ? [sense(3 - i)] : []]
                let data = try json(lesson.merging(extra) { _, new in new })
                lessons.append(data); lessons.append(10)
                bindings[i] = ["entry": word.contentSha256, "sense": topic.contentSha256,
                               "ancestry": ancestry, "lesson": CKHash.sha256Hex(of: data)]
            }
        }
        let auditRef = "vocabulary/audit.json"
        var inputs = ["release": releaseHash]
        for (i, binding) in bindings {
            inputs[sense(i)] = CKHash.sha256Hex(of: Data(try CKJSONL.canonicalJSON(binding).utf8))
        }
        let solves: [[String: Any]] = try ["englishToChinese", "chineseToEnglish"].map { direction in
            let ids = [3, 2, 4, 5]
            let forward = direction == "englishToChinese"
            let display = [forward ? terms[1] : meanings[1]] + ids.map { (forward ? meanings : terms)[$0 - 1] }
            return ["senseID": sense(2), "reviewerSession": "local-reviewer", "direction": direction,
                    "optionIDs": ids.map(sense), "selectedIndex": 1, "verdict": "passed",
                    "blindInputSHA256": try CKHash.sha256Hex(of: encoder.encode(display))]
        }
        var audit: [String: Any] = [
            "kind": "simulation", "sampleSeed": 7, "blindSolves": solves,
            "inputsSHA256": CKHash.sha256Hex(of: Data(try CKJSONL.canonicalJSON(inputs).utf8)),
            "riskReviews": [["senseID": sense(1), "reviewerSession": "local-reviewer", "verdict": "passed",
                             "reason": "模擬覆核多義與搭配"]]]
        if variant == .agents {
            audit = ["kind": "agent", "inputsSHA256": audit["inputsSHA256"]!]
        }
        auditChange(&audit)
        let auditData = try json(audit)
        try auditData.write(to: root.appendingPathComponent(auditRef))
        for i in bindings.keys.sorted() {
            var binding = bindings[i]!
            binding[receipt] = CKHash.sha256Hex(of: Data(evidence.utf8))
            var checks = ["zh-Hant", "priority", "usage", "exclusions", "sources"]
            var receipts = [receipt]
            if i <= 2 && variant != .agents {
                checks.append(i == 1 ? "high-risk" : "random-sample")
                binding["release"] = releaseHash
                binding[auditRef] = CKHash.sha256Hex(of: auditData)
                receipts.append(auditRef)
            }
            let review = try document("review", "review/\(i)", [
                "subject_id": sense(i), "subject_kind": "sense", "subject_revision": revision,
                "subject_content_sha256": binding["sense"]!, "reviewer_session": reviewerSession,
                "reviewer_model": reviewerModel, "verdict": "passed", "findings": [], "receipt_refs": receipts,
                "prompt_hash": CKHash.sha256Hex(of: Data("simulated-checklist".utf8)),
                "input_hash": CKHash.sha256Hex(of: Data(try CKJSONL.canonicalJSON(binding).utf8)),
                "checklist": checks.map { ["item": $0, "result": "passed", "reason": "已逐項比對", "source_evidence": ["AUTH"]] }])
            reviews.append(try ContractJSON.line(review))
        }
        if !FileManager.default.fileExists(atPath: ledger.path) {
            let old = try document("sense", sense(8), [
                "entry_id": entry(1), "pos": "noun", "core_meaning_zh_hant": "舊義", "priority_tier": "deferred",
                "priority_reason": "歷史", "usage_ids": [], "provenance_refs": ["old"], "status": "quarantined",
                "source_refs": [["source_id": "AUTH", "operations": ["adapt"]]]])
            let current = documents
            try register(old, kind: .sense)
            documents = current
            _ = try IdentityLedger.registerExisting(registrations, at: ledger)
        }
        try documents.write(to: root.appendingPathComponent("vocabulary/records.jsonl"))
        try lessons.write(to: root.appendingPathComponent("vocabulary/lessons.jsonl"))
        try reviews.write(to: root.appendingPathComponent("vocabulary/reviews.jsonl"))
    }

    private static func pdf(compound: Bool) -> Data {
        let lines = terms.enumerated().map { i, term in
            let pos = i == 0 && compound ? "n./v" : (i == 5 ? "verb" : "noun")
            return "(\(term) \(pos) 1) Tj T*"
        }
        let stream = "BT /F1 12 Tf 18 TL 40 400 Td \(lines.joined(separator: " ")) ET"
        let objects = ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 500 500] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>", "<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream"]
        var pdf = "%PDF-1.4\n", offsets: [Int] = []
        for (i, object) in objects.enumerated() {
            offsets.append(pdf.utf8.count); pdf += "\(i + 1) 0 obj\n\(object)\nendobj\n"
        }
        let xref = pdf.utf8.count
        pdf += "xref\n0 6\n0000000000 65535 f \n" + offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
        return Data((pdf + "trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n").utf8)
    }
}
