import XCTest
@testable import Lexvane

final class DurationTests: XCTestCase {
    private func question(_ id: String = "bank-1", mode: Exercise.Mode = .choice,
                          direction: Exercise.Direction = .englishToChinese,
                          prompt: String = "bank", option: String = "家園") -> Exercise {
        let entry = StudyWord(id: id, word: prompt, aliases: [], partOfSpeech: "n",
                              meaning: id == "bank-2" ? "河岸" : "銀行", example: "", translation: "")
        let other = StudyWord(id: "other", word: "home", aliases: [], partOfSpeech: "n",
                              meaning: option, example: "", translation: "")
        return Exercise(entry: entry, mode: mode, direction: direction, options: mode == .card ? [] : [entry, other])
    }

    private func estimate(_ model: DurationModel, _ exercise: Exercise, feedback: Int = 550,
                          detail: CardDetail = .standard, first: Bool = false) -> DurationEstimate {
        model.predict(exercise, first: first, detail: detail, delay: 4, feedbackMS: feedback)
    }

    private func slice(_ phase: StudyPhase, _ seconds: Double, idle: Bool = false, day: Double = 0) -> TimeSlice {
        TimeSlice(id: UUID(), day: Date(timeIntervalSince1970: day), phase: phase, seconds: seconds, uncertain: idle)
    }

    private func answer(_ model: inout DurationModel, _ exercise: Exercise, seconds: Double,
                        wait: Double? = nil, correction: Double? = nil) {
        var slices = [slice(.choosing, seconds)]
        if let wait { slices.insert(slice(.waiting, wait), at: 0) }
        slices.append(correction.map { slice(.correction, $0) } ?? slice(.feedback, 0.55))
        model.observe(estimate(model, exercise), slices: slices, manual: (wait ?? 4) < 4, correct: correction == nil)
    }

    func testSparseAndExtremeAnswersDoNotOverrideRecentPace() {
        var model = DurationModel()
        let q = question()
        let seed = estimate(model, q).seconds
        var interrupted = model
        answer(&interrupted, q, seconds: 110)
        XCTAssertLessThan(estimate(interrupted, q).seconds, seed * 1.3)
        answer(&model, q, seconds: 1)
        XCTAssertGreaterThan(estimate(model, q).seconds, seed * 0.7)
        for _ in 0..<100 { answer(&model, q, seconds: 14) }
        for _ in 0..<60 { answer(&model, q, seconds: 2) }
        answer(&model, q, seconds: 110)
        XCTAssertLessThan(estimate(model, q).seconds, 5)
        XCTAssertLessThan(estimate(model, question("unseen")).seconds, seed)
    }

    func testOnlineForecastImprovesOnFixedEightForAlternatingPaces() {
        var model = DurationModel()
        for _ in 0..<150 {
            answer(&model, question(), seconds: 15)
            answer(&model, question("bank-2"), seconds: 2)
        }
        XCTAssertLessThan(model.errors.mae, model.errors.fixedMAE * 0.65)
    }

    func testConsistentSensesOverrideOppositeLengthGroupPaces() {
        var model = DurationModel()
        let questions = (0..<20).map { question("sense-\($0)", prompt: $0 < 10 ? "bank" : "invest") }
        for _ in 0..<20 {
            for (index, q) in questions.enumerated() {
                let slow = index == 0 || index > 10
                answer(&model, q, seconds: slow ? 15 : 2)
            }
        }
        XCTAssertEqual(estimate(model, questions[0]).seconds, 15.55, accuracy: 1)
        XCTAssertEqual(estimate(model, questions[10]).seconds, 2.55, accuracy: 1)
    }

    func testMixedPaceBudgetTracksWholeBatchAndBeatsFixedEightOnline() {
        var model = DurationModel()
        let questions = (0..<30).map { question("sense-\($0)") }
        for _ in 0..<10 {
            for (index, q) in questions.enumerated() {
                answer(&model, q, seconds: index.isMultiple(of: 3) ? 15 : 2)
            }
        }
        let total = questions.reduce(0.0) { $0 + estimate(model, $1).seconds }
        let actual = 10 * 15.55 + 20 * 2.55
        XCTAssertEqual(total, actual, accuracy: actual * 0.1)
        XCTAssertLessThan(model.errors.mae, model.errors.fixedMAE)
    }

    func testSameSpellingLearnsSeparateSensesAndDirections() {
        var model = DurationModel()
        let slow = question(), fast = question("bank-2"), reverse = question(direction: .chineseToEnglish)
        for _ in 0..<70 {
            answer(&model, slow, seconds: 15)
            answer(&model, fast, seconds: 2)
            answer(&model, reverse, seconds: 3)
        }
        for q in [fast, reverse] {
            XCTAssertGreaterThan(estimate(model, slow).seconds - estimate(model, q).seconds, 7)
        }
    }

    func testDisplayedTextAndFirstTeachingAffectColdStart() {
        let model = DurationModel(), card = question(mode: .card)
        let short = estimate(model, question()).seconds
        XCTAssertGreaterThan(estimate(model, question(prompt: "internationalization")).seconds, short)
        XCTAssertGreaterThan(estimate(model, question(option: "用來存款及辦理貸款的金融機構")).seconds, short)
        let full = CardDetail.usage(english: "I went to the bank.", translation: "我去了銀行。")
        XCTAssertGreaterThan(estimate(model, card, detail: full).seconds, estimate(model, card, detail: .answerOnly).seconds)
        XCTAssertGreaterThan(estimate(model, card, first: true).seconds, estimate(model, card).seconds)
    }

    func testEarlyRevealLearnsActualWaitAndFeedbackFollowsPolicy() {
        var early = DurationModel(), automatic = DurationModel()
        let q = question(mode: .delayed)
        for _ in 0..<80 {
            answer(&early, q, seconds: 3, wait: 0.4)
            answer(&automatic, q, seconds: 3, wait: 4)
        }
        let cost = estimate(early, q).seconds
        XCTAssertGreaterThan(estimate(automatic, q).seconds - cost, 2.5)
        XCTAssertGreaterThan(estimate(early, q, feedback: 1550).seconds - cost, 0.9)
    }

    func testFastErrorsBudgetForCorrectionAndRemediation() {
        var wrong = DurationModel(), right = DurationModel()
        let q = question()
        for _ in 0..<80 {
            answer(&wrong, q, seconds: 1, correction: 6)
            answer(&right, q, seconds: 3)
        }
        let cost = estimate(wrong, q)
        XCTAssertGreaterThan(cost.seconds, estimate(right, q).seconds + 2)
        XCTAssertGreaterThan(cost.remediationSeconds, estimate(right, q).remediationSeconds + 1)
    }

    func testSavedForecastScoresActiveSlicesAcrossDaysAgainstEightSeconds() throws {
        var model = DurationModel()
        let card = question(mode: .card)
        let data = try JSONEncoder().encode(estimate(model, card, first: true))
        let saved = try JSONDecoder().decode(DurationEstimate.self, from: data)
        let slices = [slice(.recall, 1), slice(.reading, 2, day: 86400), slice(.example, 1, day: 86400)]
        for _ in 0..<60 {
            model.observe(saved, slices: slices, manual: true, correct: nil)
        }
        let learned = estimate(model, card, first: true).seconds
        XCTAssertLessThan(learned, 6)
        model.observe(saved, slices: [slice(.reading, 600, idle: true)], manual: true, correct: nil)
        XCTAssertEqual(estimate(model, card, first: true).seconds, learned)
        XCTAssertEqual(model.errors.count, 60)
        XCTAssertEqual(model.errors.bias, saved.seconds - 4, accuracy: 0.001)
        XCTAssertEqual(model.errors.fixedMAE, 4, accuracy: 0.001)
        XCTAssertEqual(model.errors.mae, abs(saved.seconds - 4), accuracy: 0.001)
    }
}
