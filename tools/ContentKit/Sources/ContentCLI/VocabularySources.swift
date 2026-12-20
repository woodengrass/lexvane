import ContentModel
import Foundation
import VocabularyFormat

/// One build's validated registry and the closure of sources actually used.
final class VocabularySources {
    private let root: URL
    private let registry: [SourceRecord]
    let versions: [String: String]
    let purpose: SourcePurpose
    let simulation: Bool
    private(set) var wordlist: VocabularyPack.Wordlist?
    private var used: [String: VocabularyPack.Source] = [:]
    var sources: [VocabularyPack.Source] { used.values.sorted { $0.id < $1.id } }

    init(root: URL, purpose: SourcePurpose) throws {
        self.root = root
        self.purpose = purpose
        let url = root.appendingPathComponent("sources/registry.jsonl")
        registry = try SourceRegistry.read(at: url)
        versions = try SourceRegistry.validate(registry, at: url).sourceVersions
        let locator = registry.first { $0.sourceID == "S01" }?.locator
        simulation = locator.flatMap { URL(string: $0)?.host?.lowercased() }?.hasSuffix(".invalid") == true
        if purpose == .privatePreview {
            try SourcePermissionGate.authorizePack(sourceID: "S01", purpose: purpose,
                                                   operations: [.retain, .extract, .localAnalysis], registry: registry)
        }
    }

    private func original(_ id: String) throws -> URL {
        guard !id.contains("/") else { throw ContractFailure("invalid_source_id:\(id)") }
        return try JobLedger.localURL("sources/originals/\(id)", base: root)
    }

    func mapping(release: VocabularyBuilder.Release, ledger: IdentitySnapshot) throws -> [CoverageRow] {
        guard purpose == .privatePreview else { return [] }
        guard release.version.hasPrefix("local-") else {
            throw ContractFailure("wrong_vocabulary_scope")
        }
        let map = root.appendingPathComponent(CoverageMap.localPath)
        let (header, rows) = try CoverageMap.read(at: map)
        let report = try CoverageMap.audit(header: header, rows: rows, identities: ledger)
        guard !report.mappingBlocked, report.materialComplete, let denominator = report.denominator,
              denominator > 0 else { throw ContractFailure("unknown_or_incomplete_coverage") }
        let selected: [CoverageRow]
        if let mappings = release.privateMappings {
            // Keep the complete extraction intact. Only a private pack can
            // declare a smaller denominator and overlay its own entry IDs.
            selected = try rows.compactMap { row in
                guard let item = row.item, let id = mappings[item.originalId] else { return nil }
                guard row.recordType == .originalItem,
                      row.status == .notYetAuthored || row.entryId == id else {
                    throw ContractFailure("invalid_private_mapping:\(item.originalId)")
                }
                var mapped = row
                mapped.entryId = id
                return mapped
            }
            guard !selected.isEmpty, selected.count == mappings.count, selected.count == release.denominator else {
                throw ContractFailure("incomplete_private_mapping")
            }
        } else {
            guard denominator == release.denominator, header.status == .mapped,
                  report.mappedHeadwords == denominator, report.qualifiedActiveTargetCount == denominator,
                  rows.allSatisfy({ $0.status == .mapped }) else { throw ContractFailure("unknown_or_incomplete_coverage") }
            selected = rows
        }
        let ruleURL = root.appendingPathComponent("coverage/ceec-rule.json")
        let ruleData = try Data(contentsOf: ruleURL)
        guard let ceec = registry.first(where: { $0.sourceID == "S01" }), ceec.kind == "ceec_wordlist",
              ceec.publicationDate == "2020-07-31", ceec.effectiveFrom == 111,
              header.url == ceec.locator, header.sourceVersion == versions["S01"],
              let hash = ceec.contentSHA256, hash == header.contentHash, let audit = header.extractionAudit,
              try CKHash.sha256Hex(ofFileAt: map) == release.coverageSHA256,
              CKHash.sha256Hex(of: ruleData) == release.ruleSHA256 else { throw ContractFailure("S01_edition_or_map_mismatch") }
        let file = try original("S01")
        guard try CKHash.sha256Hex(ofFileAt: file) == hash else { throw ContractFailure("original_sha256_mismatch:S01") }
        let rule = try JSONDecoder().decode(PDFParseRule.self, from: ruleData)
        let extracted = try PDFExtractor.extract(file: file, rule: rule)
        // Wrapped continuations already belong to the preceding parsed item.
        // Only an ignore rule can silently discard a complete, parseable row.
        let expression = try NSRegularExpression(pattern: rule.pattern)
        for ignored in extracted.ignoredLines where ignored.reason == "explicit_rule_ignored" {
            let line = ignored.text.trimmingCharacters(in: .whitespaces)
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            if !line.isEmpty, expression.firstMatch(in: line, range: range)?.range == range {
                throw ContractFailure("S01_ignored_parseable_item:p\(ignored.page):l\(ignored.line)")
            }
        }
        // Alias links are editorial annotations; they may not change a parsed
        // line, its locator, or the accounting for ignored material.
        let rawItems = audit.items.map {
            ExtractedItem(originalId: $0.originalId, page: $0.page, line: $0.line, term: $0.term, pos: $0.pos, level: $0.level)
        }
        guard extracted.complete, extracted.contentHash == hash, extracted.parseRule == audit.parseRule,
              extracted.pageCount == audit.pageCount, extracted.ignoredLines == audit.ignoredLines,
              extracted.items == rawItems else { throw ContractFailure("S01_extraction_mismatch") }
        return selected
    }

    func check(_ refs: [ContractSourceRef], method: DerivationMethod, versions pinned: [String: String]) throws -> String {
        let lexical = refs.filter { $0.sourceId != "S01" }
        guard Set(refs.map(\.sourceId)).count == refs.count, !lexical.isEmpty,
              lexical.contains(where: { !SourcePermissionGate.isReferenceOnly($0.operations) }),
              method != .reference, method != .extract || lexical.contains(where: { $0.operations.contains(.extract) }),
              method != .adapt || lexical.contains(where: { $0.operations.contains(.adapt) })
        else { throw ContractFailure("missing_lexical_origin") }
        var dependencies: [String: [SourceAncestor]] = [:]
        var packed = Set<String>()
        func include(_ id: String, packing: Bool) throws {
            // A second path can require distribution even after a citation.
            if packing {
                guard packed.insert(id).inserted else { return }
            } else if dependencies[id] != nil { return }
            guard let row = registry.first(where: { $0.sourceID == id }),
                  let version = versions[id], pinned[id] == version else {
                throw ContractFailure("missing_or_stale_source_version:\(id)")
            }
            dependencies[id] = row.ancestors
            guard VocabularyPack.isReleaseLabel(row.kind) else { throw ContractFailure("non_release_source:\(id)") }
            if id == "S01" {
                guard !packing, row.kind == "ceec_wordlist", row.effectiveFrom == 111,
                      row.publicationDate == "2020-07-31" else { throw ContractFailure("invalid_wordlist_reference") }
                wordlist = .init(locator: row.locator)
            } else if !packing {
                if used[id] == nil {
                    used[id] = .init(id: id, version: row.version, sourceVersion: version, contentSHA256: "",
                                     attribution: row.attribution, license: VocabularyPack.Source.referenceNotice)
                }
            } else if (used[id]?.contentSHA256 ?? "").isEmpty {
                try SourcePermissionGate.authorizePack(sourceID: id, purpose: purpose, operations: [.retain], registry: registry)
                guard let hash = row.contentSHA256, try CKHash.sha256Hex(ofFileAt: original(id)) == hash else {
                    throw ContractFailure("original_sha256_mismatch:\(id)")
                }
                let license = try JobLedger.localURL(row.licenseTextRef, base: root.appendingPathComponent("sources"))
                used[id] = .init(id: id, version: row.version, sourceVersion: version, contentSHA256: hash,
                                 attribution: row.attribution, license: try String(contentsOf: license, encoding: .utf8))
            }
            for ancestor in row.ancestors { try include(ancestor.sourceID, packing: packing) }
        }
        for ref in refs {
            // Historical lessons record the local headword extraction. The
            // exported dictionary cites the list once and carries no rows.
            let citation = SourcePermissionGate.isReferenceOnly(ref.operations)
                || (ref.sourceId == "S01" && ref.operations == [.extract])
            if citation {
                _ = try SourcePermissionGate.authorizeReference(sourceID: ref.sourceId, purpose: purpose, registry: registry)
            } else {
                try SourcePermissionGate.authorizePack(sourceID: ref.sourceId, purpose: purpose,
                                                       operations: ref.operations, registry: registry)
            }
            try include(ref.sourceId, packing: !citation)
        }
        guard Set(dependencies.keys) == Set(pinned.keys) else { throw ContractFailure("unexpected_source_version") }
        // Direct operations belong to the sealed sense. Source version hashes
        // intentionally exclude the edges between registry rows.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try CKHash.sha256Hex(of: encoder.encode(dependencies))
    }
}
