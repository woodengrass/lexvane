import ContentModel
import Foundation
import VocabularyFormat

/// Each agent verdict binds one sense. The audit binds the complete set to
/// this release. Only the synthetic integration fixture exercises sampling.
struct VocabularyAudit: Codable {
    static let path = "vocabulary/audit.json"

    enum Kind: String, Codable { case agent, simulation }
    enum Direction: String, Codable, CaseIterable { case englishToChinese, chineseToEnglish }
    struct Risk: Codable {
        let senseID: String
        let reviewerSession: String
        let reason: String
        let verdict: ReviewVerdict
    }
    struct Solve: Codable {
        let senseID: String
        let reviewerSession: String
        let direction: Direction
        let optionIDs: [String]
        let blindInputSHA256: String
        let selectedIndex: Int
        let verdict: ReviewVerdict
    }
    let kind: Kind
    let inputsSHA256: String
    let sampleSeed: UInt64?
    let riskReviews: [Risk]?
    let blindSolves: [Solve]?

    func validate(words: [VocabularyPack.Word], inputs: [String: String],
                  highRisk: [String: String], sampled: [String: String]) throws {
        guard try CKHash.sha256Hex(of: Data(CKJSONL.canonicalJSON(inputs).utf8)) == inputsSHA256 else {
            throw ContractFailure("stale_release_audit")
        }
        if kind == .agent {
            guard highRisk.isEmpty, sampled.isEmpty, sampleSeed == nil, riskReviews == nil, blindSolves == nil else {
                throw ContractFailure("unexpected_sample_receipts")
            }
            return
        }
        guard let sampleSeed, let riskReviews, let blindSolves, !highRisk.isEmpty, riskReviews.count == highRisk.count,
              Set(riskReviews.map(\.senseID)) == Set(highRisk.keys),
              riskReviews.allSatisfy({ $0.verdict == .passed && ContractRules.present($0.reason)
                  && highRisk[$0.senseID] == $0.reviewerSession }) else {
            throw ContractFailure("incomplete_human_risk_review")
        }
        let ordinary = words.filter { highRisk[$0.id] == nil }.map {
            (CKHash.sha256Hex(of: Data("\(sampleSeed):\($0.id)".utf8)), $0.id)
        }.sorted { $0.0 < $1.0 }
        guard !sampled.isEmpty, Set(ordinary.prefix(sampled.count).map(\.1)) == Set(sampled.keys) else {
            throw ContractFailure("invalid_random_sample")
        }
        let byID = Dictionary(uniqueKeysWithValues: words.map { ($0.id, $0) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        for direction in Direction.allCases {
            let solves = blindSolves.filter { $0.direction == direction }
            guard solves.count == sampled.count, Set(solves.map(\.senseID)) == Set(sampled.keys) else {
                throw ContractFailure("incomplete_blind_sample:\(direction.rawValue)")
            }
            for answer in solves {
                let options = answer.optionIDs.compactMap { byID[$0] }
                guard answer.verdict == .passed, sampled[answer.senseID] == answer.reviewerSession,
                      let target = byID[answer.senseID], answer.optionIDs.count == 4,
                      options.count == 4, Set(answer.optionIDs).count == 4,
                      options.allSatisfy({ $0.partOfSpeech == target.partOfSpeech }),
                      options.indices.contains(answer.selectedIndex), options[answer.selectedIndex].id == target.id else {
                    throw ContractFailure("invalid_blind_response:\(answer.senseID)")
                }
                // The solver sees only the prompt followed by the ordered labels.
                let forward = direction == .englishToChinese
                let labels = options.map { forward ? $0.meaning : $0.word }
                let display = [forward ? target.word : target.meaning] + labels
                guard Set(labels).count == 4, try CKHash.sha256Hex(of: encoder.encode(display)) == answer.blindInputSHA256 else {
                    throw ContractFailure("blind_input_mismatch:\(answer.senseID)")
                }
            }
        }
    }
}
