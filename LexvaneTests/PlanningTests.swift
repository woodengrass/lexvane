import XCTest
import SQLite3
@testable import Lexvane

final class PlanningTests: XCTestCase {
    func testTimeLimitedReviewsFavorHigherReturnButEventuallyServeExpensiveWords() {
        var memory = MemoryModel()
        let start = now.addingTimeInterval(-7 * 86400)
        let ids = words.prefix(2).map(\.id)
        for id in ids {
            memory.review(id, direction: .englishToChinese, correct: false, at: start, day: start, eligible: true)
        }
        func first(_ wait: Int) -> String? {
            planner.decisions(words: Array(words.prefix(2)), memory: memory, exams: [], diagnostics: [],
                              seen: [ids[0]: wait, ids[1]: 0], at: now, budget: 30,
                              costs: [ids[0]: 30, ids[1]: 5]).first?.id
        }
        XCTAssertEqual(first(1), ids[1])
        XCTAssertEqual(first(100), ids[0])
    }
    private let planner = LearningPlanner()
    private let words = Array(StudyWord.previewWords.prefix(6))
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let policy = PracticePolicy(choiceCount: 4, choiceDelaySeconds: 4)

    private func exam(_ indices: [Int], days: Int) -> StudyExam {
        StudyExam(id: UUID(), name: "期末", deadline: now.addingTimeInterval(Double(days) * 86400),
                  timeZoneID: "Asia/Taipei", items: indices.map { ExamItem(term: words[$0].word, wordID: words[$0].id) })
    }

    private func question(_ memory: MemoryModel, step: Int = 0, diagnostic: Bool = false,
                          paused: Set<Exercise.QuestionID> = []) -> Exercise {
        planner.exercise(entry: words[step], catalog: Catalog(words: words, version: "test"), step: step,
                         policy: policy, paused: paused, memory: memory, at: now, diagnostic: diagnostic)
    }

    func testColdStartKeepsEnrollmentAndInitialMix() {
        let memory = MemoryModel()
        let plan = planner.decisions(words: words.reversed(), memory: memory, exams: [], diagnostics: [],
                                     seen: [:], at: now, budget: 20, costs: [words[0].id: 1, words[5].id: 12])
        XCTAssertEqual(plan.map(\.id), words.reversed().map(\.id))
        XCTAssertEqual((0...2).map { question(memory, step: $0).mode }, [.card, .choice, .delayed])
    }

    @MainActor
    func testBudgetEditsKeepTheFullReviewOrderWithoutAppendingItToHistory() async throws {
        func edit(count: Int) async throws -> Int {
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let words = (0..<count).map {
                StudyWord(id: "w\($0)", word: "term\($0)", aliases: [], partOfSpeech: "n.",
                          meaning: "詞義\($0)", example: "", translation: "")
            }
            let catalog = Catalog(words: words, version: "review")
            let study = try StudySession(catalog: catalog, url: url, now: { self.now })
            try study.add(words)
            for word in words { study.memory.expose(word.id, at: now.addingTimeInterval(-2 * 86400)) }
            try study.prepareToday()
            try await study.updateBudget(.normal(20))
            let resumed = try StudySession(catalog: catalog, url: url, now: { self.now })
            XCTAssertEqual(resumed.queue, study.queue)
            XCTAssertEqual(resumed.todayTarget, study.todayTarget)
            XCTAssertEqual(resumed.normalMinutes, 20)
            return try SQLiteFile(fileURL: url, schema: "").read { db in
                try withStatement(db, sql: "SELECT length(data) FROM events ORDER BY id DESC LIMIT 1") { row in
                    try check(sqlite3_step(row), expected: SQLITE_ROW, database: db)
                    return Int(sqlite3_column_int(row, 0))
                }
            }
        }
        let small = try await edit(count: 150)
        let large = try await edit(count: 1500)
        XCTAssertLessThan(large, 2 * small)
    }

    func testSharedExamScopePrioritizesAffordableNearGapAndReleasesExpiredPressure() {
        let near = exam([3, 4], days: 1)
        let later = exam([1, 3], days: 10)
        let costs = [words[3].id: 50.0, words[4].id: 9.0]
        func order(_ exams: [StudyExam], _ budget: Double) -> [String] {
            planner.decisions(words: words, memory: MemoryModel(), exams: exams, diagnostics: [],
                              seen: [:], at: now, budget: budget, costs: costs).map(\.id)
        }
        let constrained = order([later, near], 10)
        XCTAssertEqual(constrained.first, words[4].id)
        XCTAssertEqual(constrained.sorted(), words.map(\.id).sorted())
        XCTAssertEqual(constrained, order([near, later], 10))
        XCTAssertEqual(order([exam([3], days: -1)], 60), words.map(\.id))
        XCTAssertEqual(order([exam([3], days: 1)], 60).first, words[3].id)
        var important = exam([5], days: 1)
        important.important = true
        XCTAssertEqual(order([exam([0], days: 1), important], 50).first, words[5].id)
        var expired = exam([5], days: -1)
        expired.important = true
        XCTAssertEqual(order([expired], 60), words.map(\.id))
    }

    func testOverdueFailuresShareEarlyBudgetWithNewExamCoverage() {
        var memory = MemoryModel()
        let old = now.addingTimeInterval(-7 * 86400)
        for word in words.prefix(3) {
            memory.review(word.id, direction: .chineseToEnglish, correct: false, at: old, day: old, eligible: true)
        }
        let costs = Dictionary(uniqueKeysWithValues: words.map { ($0.id, 10.0) })
        let plan = planner.decisions(words: words, memory: memory, exams: [exam([3, 4, 5], days: 1)],
                                     diagnostics: [], seen: [:], at: now, budget: 20, costs: costs)
        XCTAssertEqual(Set(plan.prefix(2).map(\.id)), [words[0].id, words[3].id])
        XCTAssertTrue(plan.last?.reason.contains("延後") == true)
        XCTAssertTrue(plan.first?.reason.contains("延後") == true)
        let review = question(memory)
        XCTAssertEqual(review.direction, .chineseToEnglish)
        XCTAssertEqual(review.mode, .delayed)
        XCTAssertEqual(review.options.count, 4)
        XCTAssertEqual(question(memory, paused: [review.questionID]).mode, .card)
    }

    func testWeakDirectionSurvivesOppositeSuccessAndOnlyStrongPairsWaitBehindNewWords() {
        let strong = words[0], oneWay = words[1], weak = words[2]
        var memory = MemoryModel()
        for word in [strong, oneWay, weak] {
            memory.expose(word.id, at: now.addingTimeInterval(-5 * 86400))
            for day in 1...4 {
                let reverse = day.isMultiple(of: 2)
                if reverse && word.id == oneWay.id { continue }
                let at = now.addingTimeInterval(Double(day - 5) * 86400)
                memory.review(word.id, direction: reverse ? .chineseToEnglish : .englishToChinese,
                              correct: word.id != weak.id || reverse, at: at, day: at, eligible: true)
            }
        }
        let plan = planner.decisions(words: words + [words[3]], memory: memory, exams: [], diagnostics: [],
                                     seen: [:], at: now, budget: 120, costs: [weak.id: 5])
        XCTAssertEqual(plan.map(\.id), [weak.id, words[3].id, oneWay.id, words[4].id, words[5].id, strong.id])
        XCTAssertEqual(question(memory, step: 2).direction, .englishToChinese)
    }

    func testDiagnosticChecksUntestedDirectionAfterExposureHasAged() {
        var memory = MemoryModel()
        let old = now.addingTimeInterval(-2 * 86400)
        memory.review(words[0].id, direction: .englishToChinese, correct: true, at: old, day: old, eligible: true)
        let check = question(memory, diagnostic: true)
        XCTAssertEqual(check.direction, .chineseToEnglish)
        XCTAssertEqual(check.options.count, 4)
        memory.expose(words[0].id, at: now)
        XCTAssertEqual(question(memory, diagnostic: true).mode, .card)
    }

    func testAffordableDiagnosisGetsOneShortSessionSlotAndSharesLongerBudgets() {
        let scope = (0..<1000).map { i in
            StudyWord(id: "\(i)", word: "word \(i)", aliases: [], partOfSpeech: "名詞",
                      meaning: "詞 \(i)", example: "", translation: "")
        }
        let diagnostics = Set(scope.suffix(10).map(\.id))
        var memory = MemoryModel()
        for id in diagnostics { memory.expose(id, at: now) }
        let costs = Dictionary(uniqueKeysWithValues: scope.map { ($0.id, 10.0) })
        func order(_ budget: Double) -> [String] {
            planner.decisions(words: scope, memory: memory, exams: [], diagnostics: diagnostics, seen: [:],
                              at: now.addingTimeInterval(86400), budget: budget, costs: costs).map(\.id)
        }
        XCTAssertEqual(order(60).prefix(6).filter(diagnostics.contains).count, 1)
        XCTAssertEqual(order(300).prefix(30).filter(diagnostics.contains).count, 3)
        let expensive = [scope[0].id: 55.0, scope[1].id: 70.0, scope[2].id: 12.0]
        memory.expose(scope[1].id, at: now)
        memory.expose(scope[2].id, at: now)
        let tight = planner.decisions(words: Array(scope.prefix(3)), memory: memory, exams: [],
                                      diagnostics: [scope[1].id, scope[2].id], seen: [scope[1].id: 10],
                                      at: now.addingTimeInterval(86400), budget: 60, costs: expensive)
        XCTAssertEqual(tight.first?.id, scope[2].id)
    }

    func testPersistentFailureGetsRemediationAndACrossDayCheckOfTheOtherDirection() {
        let catalog = Catalog(words: words, version: "test")
        let id = words[0].id
        var memory = MemoryModel()
        memory.review(id, direction: .englishToChinese, correct: false, at: now, day: now, eligible: true)
        var directions: [Exercise.Direction] = []
        for day in 1...30 {
            let date = now.addingTimeInterval(Double(day) * 86400)
            let exercise = planner.exercise(entry: words[0], catalog: catalog, step: day, policy: policy, paused: [],
                                            memory: memory, at: date, diagnostic: false)
            guard exercise.mode != .card else { continue }
            directions.append(exercise.direction)
            memory.review(id, direction: exercise.direction, correct: exercise.direction == .chineseToEnglish,
                          at: date, day: date, eligible: true)
        }
        XCTAssertEqual(directions.first, .englishToChinese)
        XCTAssertGreaterThan(directions.filter { $0 == .englishToChinese }.count, 15)
        XCTAssertGreaterThan(directions.filter { $0 == .chineseToEnglish }.count, 0)
    }

    func testCandidateUsesActualReviewLoadBeforeAdoptionWhileDefaultKeepsFixedOrder() throws {
        let id = words[0].id
        var memory = MemoryModel()
        for word in words { memory.expose(word.id, at: now) }
        for day in 1...4 {
            let date = now.addingTimeInterval(Double(day) * 86400)
            memory.review(id, direction: day.isMultiple(of: 2) ? .chineseToEnglish : .englishToChinese,
                          correct: true, at: date, day: date, eligible: true)
        }
        let last = now.addingTimeInterval(4 * 86400)
        let due = try XCTUnwrap(memory.status(id, direction: .englishToChinese, at: last).due)
        let costs = Dictionary(uniqueKeysWithValues: words.map { ($0.id, 10.0) })
        func plan(_ engine: LearningPlanner, _ model: MemoryModel) -> [LearningPlanner.Decision] {
            engine.decisions(words: words, memory: model, exams: [], diagnostics: [], seen: [:],
                             at: due.addingTimeInterval(60), budget: 10, costs: costs)
        }
        var fixed = planner
        fixed.fixedTarget = true
        var candidate = planner
        candidate.candidateTarget = true
        let baseline = plan(fixed, memory)
        XCTAssertEqual(baseline.first?.id, id)
        XCTAssertEqual(plan(planner, memory).map(\.id), baseline.map(\.id))
        let proposal = plan(candidate, memory)
        XCTAssertEqual(proposal.last?.id, id)
        XCTAssertEqual(Set(proposal.map(\.load)), [11])
        XCTAssertEqual(Set(plan(candidate, MemoryModel()).map(\.load)), [0])
    }

    func testTomorrowLoadReducesNewAdmissionsWithoutStarvingThem() {
        let catalog = StudyWord.previewWords
        let costs = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, 10.0) })
        let new = Set(catalog[4..<8].map(\.id))
        func admissions(_ recent: ArraySlice<StudyWord>) -> Int {
            var memory = MemoryModel()
            let old = now.addingTimeInterval(-7 * 86400)
            for word in catalog.prefix(4) { memory.expose(word.id, at: old) }
            for word in recent { memory.expose(word.id, at: now) }
            let plan = planner.decisions(words: Array(catalog.prefix(8)) + recent, memory: memory, exams: [],
                                         diagnostics: [], seen: [:], at: now, budget: 40, costs: costs)
            return plan.prefix(4).filter { new.contains($0.id) }.count
        }
        let busy = admissions(catalog.suffix(4))
        XCTAssertGreaterThan(busy, 0)
        XCTAssertLessThan(busy, admissions(catalog.prefix(0)))
        var memory = MemoryModel()
        for word in catalog.prefix(6) { memory.expose(word.id, at: now) }
        let ranked = planner.decisions(words: Array(catalog.prefix(18)), memory: memory, exams: [],
                                       diagnostics: [], seen: [:], at: now, budget: 60, costs: costs)
        let recent = Set(catalog.prefix(6).map(\.id))
        XCTAssertEqual(ranked.prefix(6).filter { !recent.contains($0.id) }.count, 1)
    }

    private func option(_ word: String, _ meaning: String) -> StudyWord {
        StudyWord(id: "\(word):\(meaning)", word: word, aliases: [], partOfSpeech: "名詞",
                  meaning: meaning, example: "", translation: "")
    }

    func testChoicesMatchRecallInTheAskedDirectionAndRotateAmongPeers() {
        let pool = (10...22).map { option("term\($0)", "釋義\($0)") }
        let catalog = Catalog(words: pool, version: "recall")
        let target = pool[0]
        let directions = [Exercise.Direction.englishToChinese, .chineseToEnglish]
        var memory = MemoryModel()
        for (index, word) in pool.enumerated() {
            for (day, direction) in directions.enumerated() {
                let date = now.addingTimeInterval(Double(day - 15) * 86400)
                let strong = direction == .englishToChinese ? index > 6 : (1...6).contains(index)
                memory.review(word.id, direction: direction, correct: strong, at: date, day: date,
                              eligible: true, choices: 4)
            }
        }
        let candidates = Exercise.Candidates(catalog: catalog, enrolled: Set(pool.map(\.id)), exams: [],
                                             memory: memory, at: now)
        let scope = candidates.snapshot(memory: memory, at: now)
        for direction in directions {
            let peers = direction == .englishToChinese ? pool[1...6] : pool[7...12]
            var groups = Set<Exercise.QuestionID>()
            for step in 0..<8 {
                let q = Exercise.make(entry: target, words: pool, step: step, mode: .choice,
                                      direction: direction, scope: scope)
                XCTAssertEqual(q.options.filter(peers.contains).count, 3, "\(direction): \(q.options.map(\.word))")
                groups.insert(q.questionID)
            }
            XCTAssertGreaterThan(groups.count, 1)
        }
    }

    func testCardPracticeMatchesRecencyAndAmountBeforeTheFirstScoredReview() {
        let pool = (10...23).map { option("term\($0)", "釋義\($0)") }
        let catalog = Catalog(words: pool, version: "cards")
        var memory = MemoryModel()
        for (i, word) in pool.enumerated() {
            let age = i < 10 ? 1 : 40
            let practices = (6..<10).contains(i) ? 8 : 1
            for day in (0..<practices).reversed() {
                memory.practice(word.id, at: now.addingTimeInterval(-Double(age + day) * 86400))
            }
        }
        let candidates = Exercise.Candidates(catalog: catalog, enrolled: Set(pool.map(\.id)), exams: [],
                                             memory: memory, at: now)
        for step in 0..<8 {
            let q = Exercise.make(entry: pool[0], words: pool, step: step, mode: .choice,
                                  direction: .englishToChinese, scope: candidates.snapshot(memory: memory, at: now))
            XCTAssertEqual(q.options.filter(pool[1...5].contains).count, 3, "\(q.options.map(\.word))")
        }
    }

    func testLoneRecentlyPracticedWordDoesNotIdentifyTheAnswer() {
        let pool = ["bird", "fox", "deer", "goat", "hare", "lion", "mole", "wolf"].enumerated().map {
            option($1, "釋義\($0)")
        }
        let target = pool[0]
        let catalog = Catalog(words: pool, version: "recent practice")
        var memory = MemoryModel()
        for word in pool.dropFirst(2) {
            for daysAgo in [16, 12, 8, 4] {
                let date = now.addingTimeInterval(-Double(daysAgo) * 86400)
                memory.review(word.id, direction: .chineseToEnglish, correct: true, at: date, day: date,
                              eligible: true, choices: 4)
            }
        }
        memory.practice(target.id, at: now.addingTimeInterval(-86400))
        let candidates = Exercise.Candidates(catalog: catalog, enrolled: Set(pool.dropFirst(2).map(\.id) + [target.id]), exams: [],
                                             memory: memory, at: now)
        let planner = LearningPlanner(candidates: candidates)
        for step in 0..<8 {
            let question = planner.exercise(entry: target, catalog: catalog, step: step, policy: policy,
                                            paused: [], memory: memory, at: now, diagnostic: true)
            XCTAssertEqual(question.mode, .card, "\(question.options.map(\.word))")
            let estimate = planner.estimatedQuestion(entry: target, catalog: catalog, step: step, policy: policy,
                                                      paused: [], memory: memory, at: now, diagnostic: true,
                                                      durations: DurationModel(), first: false, cardDetail: .standard)
            XCTAssertEqual(estimate.mode, question.mode)
        }
        let peer = pool[3]
        let question = Exercise.make(entry: peer, words: pool, step: 1, mode: .choice, direction: .chineseToEnglish,
                                     scope: candidates.snapshot(memory: memory, at: now))
        XCTAssertEqual(question.mode, .choice)
        XCTAssertFalse(question.options.contains(target))

        memory.practice(pool[1].id, at: now.addingTimeInterval(-86400))
        let expanded = Exercise.Candidates(catalog: catalog, enrolled: Set(pool.map(\.id)), exams: [],
                                           memory: memory, at: now)
        let viable = Exercise.make(entry: target, words: pool, step: 1, mode: .choice, direction: .chineseToEnglish,
                                   scope: expanded.snapshot(memory: memory, at: now))
        XCTAssertEqual(viable.mode, .choice)
        XCTAssertTrue(viable.options.contains(pool[1]))
    }

    func testComparableMixedInitialsOutrankWellKnownSameInitialOptions() {
        let spellings = ["bark", "dove", "fire", "gold", "kite", "lamp", "nest", "rain",
                         "ball", "bird", "boat", "book", "belt", "boot", "bull", "bear"]
        let pool = spellings.enumerated().map { option($1, "釋義\($0)") }
        let catalog = Catalog(words: pool, version: "initials")
        var memory = MemoryModel()
        for (i, word) in pool.enumerated() {
            let date = now.addingTimeInterval(-14 * 86400)
            memory.review(word.id, direction: .chineseToEnglish, correct: i >= 8,
                          at: date, day: date, eligible: true, choices: 4)
        }
        let candidates = Exercise.Candidates(catalog: catalog, enrolled: Set(pool.map(\.id)), exams: [],
                                             memory: memory, at: now)
        let scope = candidates.snapshot(memory: memory, at: now)
        for step in 0..<8 {
            let q = Exercise.make(entry: pool[0], words: pool, step: step, mode: .choice,
                                  direction: .chineseToEnglish, scope: scope)
            XCTAssertEqual(Set(q.options.map { $0.word.first }).count, 4, "\(q.options.map(\.word))")
        }
    }

    func testComparableOptionsCanRotateBeyondFourExactLengthLabels() {
        let pool = (0..<16).map { i in
            let suffix = i < 4 ? "" : "er"
            return option("term\(10 + i)\(suffix)", "釋義\(10 + i)\(suffix)")
        }
        let catalog = Catalog(words: pool, version: "lengths")
        var memory = MemoryModel()
        for word in pool {
            let date = now.addingTimeInterval(-7 * 86400)
            memory.review(word.id, direction: .englishToChinese, correct: false, at: date, day: date, eligible: true)
        }
        let candidates = Exercise.Candidates(catalog: catalog, enrolled: Set(pool.map(\.id)), exams: [],
                                             memory: memory, at: now)
        let scope = candidates.snapshot(memory: memory, at: now)
        let groups = (0..<8).map { step in
            Exercise.make(entry: pool[0], words: pool, step: step, mode: .choice,
                          direction: .englishToChinese, scope: scope).questionID
        }
        XCTAssertGreaterThan(Set(groups).count, 1)
    }

    func testChoicesKeepTheGlossAfterAQualifierAndUseTheHeadwordsPart() {
        let act = option("act", "（戲劇的）一幕")
        let other = [option("book", "書"), option("cat", "貓"), option("desk", "書桌")]
        let merged = StudyWord(id: "a", word: "adjust", aliases: ["adjustment"], partOfSpeech: "動詞・名詞（adjustment）",
                               meaning: "調整", example: "", translation: "")
        let verbs = ["book", "cut", "dance"].map {
            StudyWord(id: $0, word: $0, aliases: [], partOfSpeech: "動詞", meaning: "義\($0)", example: "", translation: "")
        }
        for (target, peers) in [(act, other), (merged, verbs)] {
            let catalog = Catalog(words: [target] + peers, version: "parts")
            let candidates = Exercise.Candidates(catalog: catalog, enrolled: Set(catalog.words.map(\.id)), exams: [],
                                                 memory: MemoryModel(), at: now)
            for direction in [Exercise.Direction.englishToChinese, .chineseToEnglish] {
                let question = Exercise.make(entry: target, words: catalog.words, step: 0, mode: .choice, direction: direction,
                                             scope: candidates.snapshot(memory: MemoryModel(), at: now))
                XCTAssertEqual(Set(question.options.map(\.id)), Set(catalog.words.map(\.id)))
            }
        }
    }

    func testEquivalentChineseOptionsConflictInBothDirections() {
        for (left, right) in [("短", "短的"), ("會傳染的", "有傳染性的"), ("（電話）占線的", "占線"),
                              ("當……時、每當……", "每當、每次……時"), ("在…之後", "在...之後")] {
            let target = option("a", left)
            let group = [target, option("b", right), option("c", "明亮"), option("d", "紅色")]
            let catalog = Catalog(words: group, version: "equivalent options")
            for direction in [Exercise.Direction.englishToChinese, .chineseToEnglish] {
                let question = Exercise.make(entry: target, words: group, step: 0, mode: .choice, direction: direction)
                XCTAssertEqual(question.mode, .card, "\(left) / \(right)")
                let saved = Exercise(entry: target, mode: .choice, direction: direction, options: group)
                XCTAssertFalse(saved.unambiguous(in: catalog), "\(left) / \(right)")
            }
        }
    }

    func testIntrinsicLettersThatRevealTheAnswerUseCardsInBothDirections() {
        let shirt = option("T-shirt", "T 恤")
        let pool = [shirt, option("China", "中國"), option("Japan", "日本"), option("Korea", "韓國")]
        let catalog = Catalog(words: pool, version: "intrinsic letter")
        for direction in [Exercise.Direction.englishToChinese, .chineseToEnglish] {
            let saved = Exercise(entry: shirt, mode: .choice, direction: direction, options: pool)
            XCTAssertFalse(saved.unambiguous(in: catalog))
            XCTAssertEqual(Exercise.make(entry: shirt, words: pool, step: 0, mode: .choice, direction: direction).mode, .card)
            XCTAssertEqual(Exercise.make(entry: pool[1], words: pool, step: 0, mode: .choice, direction: direction).mode, .choice)
        }
    }

    func testEnglishOptionsShareInitialAndLengthWhenPossible() {
        let entry = option("delta", "三角洲")
        let peers = ["dance", "debut", "delay", "depth", "diary", "doubt", "draft", "dream"]
        let others = ["cable", "camel", "cargo", "chair", "cloud", "day", "development"]
        let catalog = (others + peers).map { option($0, "義\($0)") } + [entry]
        let cache = Exercise.OptionCache()
        for step in 0..<12 {
            let question = Exercise.make(entry: entry, words: catalog, step: step, mode: .choice,
                                         direction: .chineseToEnglish, cache: cache)
            let labels = question.options.map(\.word)
            XCTAssertEqual(Set(labels).intersection(peers).count, 3, "\(labels)")
        }
    }

    func testScarceInitialDoesNotSingleOutTheAnswer() {
        let entry = option("desk", "書桌")
        let others = ["cake", "camp", "card", "cart", "case", "coat", "apple", "bone", "fish"]
        let catalog = [entry] + others.map { option($0, "義\($0)") }
        for (pool, distinct) in [(catalog, 4), (Array(catalog.dropLast(2)), 3)] {
            let cache = Exercise.OptionCache()
            for step in 0..<12 {
                let question = Exercise.make(entry: entry, words: pool, step: step, mode: .choice,
                                             direction: .chineseToEnglish)
                let labels = question.options.map(\.word)
                XCTAssertEqual(Set(labels.map(\.first)).count, distinct, "\(labels)")
                XCTAssertEqual(Exercise.choiceLength(entry: entry, words: pool, step: step, choiceCount: 4,
                                                     direction: .chineseToEnglish, cache: cache),
                               labels.reduce(0) { $0 + $1.count })
            }
        }
    }

    func testSparseInitialsAppearAsDistractorsInEachOthersQuestions() {
        let sparse = ["queer", "quick", "quiet", "ivory", "jolly", "young"]
        let nearby = ["inside", "immune", "insect", "junior", "joyous", "joyful", "yearly", "yellow", "yogurt"]
        let dense = ["a", "b", "c", "d"].flatMap { initial in (10..<25).map { "\(initial)rd\($0)" } }
        let pool = (sparse + nearby + dense).enumerated().map { option($1, "義\($0)") }
        let cache = Exercise.OptionCache()
        for entry in pool.prefix(sparse.count) {
            let q = Exercise.make(entry: entry, words: pool, step: 0, mode: .choice,
                                  direction: .chineseToEnglish, cache: cache)
            let labels = q.options.map(\.word)
            XCTAssertEqual(Set(labels.compactMap(\.first)), ["q", "i", "j", "y"], "\(entry.word): \(labels)")
            XCTAssertEqual(Set(labels.map(\.count)), [5])
        }
    }

    func testMixedQuestionsCanChangeOptionsAfterPausingAGroup() {
        let sparse = ["nice", "sure", "true", "very"].enumerated().map { option($1, "義\($0)") }
        let dense = ["a", "b", "c", "d"].flatMap { initial in
            (10..<20).map { option("\(initial)x\($0)", "義\(initial)・\($0)") }
        }
        let pool = sparse + dense
        let cache = Exercise.OptionCache()
        for entry in sparse {
            func question(_ step: Int, paused: Set<Exercise.QuestionID> = []) -> Exercise {
                Exercise.make(entry: entry, words: pool, step: step, paused: paused, mode: .choice,
                              direction: .chineseToEnglish, cache: cache)
            }
            let first = question(0)
            XCTAssertEqual(first.mode, .choice, entry.word)
            let remaining = (0..<8).map { question($0, paused: [first.questionID]) }
            XCTAssertTrue(remaining.contains {
                $0.mode == .choice && Set($0.options.map(\.word)) != Set(first.options.map(\.word))
            }, "\(entry.word): \(remaining.map(\.mode))")
        }
    }

    func testEnglishDistractorsCannotHideOverlappingSenses() {
        let entry = option("yearly", "每年的")
        let others = ["bright", "gentle", "lovely"].flatMap { prefix in
            (1...5).map { option("\(prefix)\($0)", "\(prefix)義\($0)") }
        }
        let pool = [entry, option("yellow", "黃色的"), option("young", "年輕的、年幼的"),
                    option("young", "剛起步的"), option("youthful", "年輕的、充滿青春活力的"),
                    option("yielding", "柔軟的")] + others
        // Keep a second pair inside a single length so length matching alone cannot pass.
        let short = [option("cute", "可愛的"), option("cold", "寒冷的"), option("core", "核心的"),
                     option("cool", "涼爽的"), option("cool", "冷靜的"),
                     option("calm", "冷靜的"), option("calm", "風平浪靜的")]
        for (words, first, second) in [(pool, "young", "youthful"), (short, "cool", "calm")] {
            let cache = Exercise.OptionCache()
            for step in 0..<16 {
                let q = Exercise.make(entry: words[0], words: words, step: step, mode: .choice,
                                      direction: .chineseToEnglish, cache: cache)
                let labels = q.options.map(\.word)
                XCTAssertEqual(labels.count, 4)
                XCTAssertFalse(labels.contains(first) && labels.contains(second), "\(labels)")
            }
        }
    }

    func testEnglishAnswerCannotHideAnOverlapWithADistractor() {
        let entry = option("cool", "涼爽的")
        let pool = [entry, option("cool", "冷靜的"), option("calm", "冷靜的"), option("calm", "風平浪靜的"),
                    option("cold", "寒冷的"), option("cute", "可愛的"), option("clean", "乾淨的")]
        let cache = Exercise.OptionCache()
        for step in 0..<16 {
            let q = Exercise.make(entry: entry, words: pool, step: step, mode: .choice,
                                  direction: .chineseToEnglish, cache: cache)
            XCTAssertEqual(Set(q.options.map(\.word)), ["cool", "cold", "cute", "clean"])
        }
    }

    func testConflictingInitialGroupSharesMixedQuestionsWithItsDistractors() {
        let sparse = [option("yearly", "每年的"), option("yellow", "黃色的"),
                      option("young", "年輕的"), option("younger", "年輕的、年紀較小的")]
        let others = ["br", "gr", "lo", "ma", "no", "po", "re", "su"].flatMap { prefix in
            (1...5).map { option("\(prefix)ght\($0)", "\(prefix)義\($0)") }
        }
        let pool = sparse + others
        let cache = Exercise.OptionCache()
        var mixed = 0, correct = 0
        for step in 0..<8 {
            for entry in pool {
                let q = Exercise.make(entry: entry, words: pool, step: step, mode: .choice,
                                      direction: .chineseToEnglish, cache: cache)
                let initials = q.options.map { $0.word.first }
                if initials.contains("y") && Set(initials).count == 4 {
                    mixed += 1
                    if entry.word.first == "y" { correct += 1 }
                }
            }
        }
        XCTAssertEqual(correct, 8 * sparse.count)
        XCTAssertEqual(mixed, 4 * correct)
    }

    func testBothDirectionsMixTheWholeSetIndependentlyOfCatalogOrder() {
        let catalog = (10..<50).map { option("term\($0)", "釋義\($0)") }
        let entry = catalog[0]
        let cache = Exercise.OptionCache()
        for direction in [Exercise.Direction.chineseToEnglish, .englishToChinese] {
            var groups = Set<Exercise.QuestionID>()
            var orders = Set<[Int]>()
            var separated = 0
            for step in 0..<64 {
                let q = Exercise.make(entry: entry, words: catalog, step: step, mode: .delayed,
                                      direction: direction, cache: cache)
                let wrong = q.options.filter { $0 != entry }.map { catalog.firstIndex(of: $0)! }
                let sorted = wrong.sorted()
                orders.insert(wrong.map { sorted.firstIndex(of: $0)! })
                if zip(sorted, sorted.dropFirst()).allSatisfy({ $1 - $0 > 1 }) { separated += 1 }
                groups.insert(q.questionID)
            }
            XCTAssertEqual(orders.count, 6, "\(direction)")
            XCTAssertGreaterThan(separated, 32, "\(direction)")
            XCTAssertGreaterThan(groups.count, 40, "\(direction)")
            XCTAssertEqual(Exercise.make(entry: entry, words: catalog, step: 7, seed: 19, mode: .choice,
                                         direction: direction, cache: cache),
                           Exercise.make(entry: entry, words: catalog, step: 7, seed: 19, mode: .choice,
                                         direction: direction))
        }
    }

    func testEnglishOptionsSampleSpellingsAcrossSenses() {
        let catalog = (10..<22).map { option("term\($0)", "釋義\($0)") }
            + (1...24).map { option("target", "常見義\($0)") }
        let cache = Exercise.OptionCache()
        let appearances = (0..<128).filter { step in
            Exercise.make(entry: catalog[0], words: catalog, step: step, mode: .choice,
                          direction: .chineseToEnglish, cache: cache).options.contains { $0.word == "target" }
        }
        XCTAssertLessThan(appearances.count, 64)
    }

    func testChineseOptionsShareTheAnswerFormatWhenPossible() {
        let catalog = Catalog.preview.words
        for step in [32, 120, 17] {
            let entry = catalog[step / 4]
            let question = Exercise.make(entry: entry, words: catalog, step: step, seed: 20261219,
                                         mode: step == 17 ? .delayed : .choice, direction: .englishToChinese)
            XCTAssertTrue(question.options.contains {
                $0.id != entry.id && $0.meaning.contains("；") == entry.meaning.contains("；")
            }, "\(entry.word): \(question.options.map(\.meaning))")
        }
        let entry = option("desk", "書桌；桌子")
        let peers = ["剪刀；剪子", "現金;現款", "小艇；小船", "相片；照片", "燈具；電燈"]
        let others = ["窗簾", "鉛筆", "牆上的時鐘", "停在路邊的車輛；汽車"]
        let pool = [entry] + (others + peers).enumerated().map { option("term\($0)", $1) }
        let question = Exercise.make(entry: entry, words: pool, step: 0, mode: .choice, direction: .englishToChinese)
        XCTAssertEqual(Set(question.options.map(\.meaning)).intersection(peers).count, 3)
    }

    func testOneSidedExclusionAppliesToEitherAnswerAndItsOtherSenses() {
        var pool = Array(words.prefix(4))
        pool[0].excludedOptionIDs = [pool[1].id]
        let other = StudyWord(id: "other", word: pool[0].word, aliases: [], partOfSpeech: "動詞",
                              meaning: "捨去", example: "", translation: "")
        for direction in [Exercise.Direction.englishToChinese, .chineseToEnglish] {
            for entry in [pool[0], pool[1], other, pool[2]] {
                let q = Exercise.make(entry: entry, words: pool + [other], step: 1, mode: .choice, direction: direction)
                XCTAssertEqual(q.mode, .card, "\(entry.id) \(direction)")
            }
            let q = Exercise.make(entry: other, words: pool + [other, words[4]], step: 1,
                                  mode: .choice, direction: direction)
            XCTAssertEqual(Set(q.options.map(\.id)), [other.id, pool[2].id, pool[3].id, words[4].id])
        }
    }

    func testAnotherSenseBlocksItsSynonymEvenWhenCatalogVersionIsReused() {
        let ambiguous = StudyWord(id: "other", word: words[1].word, aliases: [], partOfSpeech: "動詞",
                                  meaning: words[2].meaning, example: "", translation: "")
        func mode(_ entries: [StudyWord]) -> Exercise.Mode {
            planner.exercise(entry: words[1], catalog: Catalog(words: entries, version: "same"), step: 1,
                             policy: policy, paused: [], memory: MemoryModel(), at: now, diagnostic: false).mode
        }
        XCTAssertEqual(mode(Array(words.prefix(5))), .choice)
        XCTAssertEqual(mode(Array(words.prefix(4)) + [ambiguous]), .card)
    }
}
