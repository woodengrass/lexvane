import XCTest
import SQLite3
@testable import Lexvane

final class StudyTests: XCTestCase {
    private let entry = StudyWord(id: "w1", word: "take", aliases: ["took"], partOfSpeech: "v.",
                                  meaning: "搭乘", example: "Take a bus.", translation: "搭公車。")

    func testDictionaryRankingAndSharedSpellingBatch() {
        let tool = StudyWord(id: "tool", word: "tool", aliases: ["café"], partOfSpeech: "n.",
                             meaning: "工具", example: "", translation: "")
        let took = StudyWord(id: "took", word: "took", aliases: ["café"], partOfSpeech: "v.",
                             meaning: "拿了", example: "", translation: "")
        let longer = StudyWord(id: "long", word: "took off", aliases: ["café"], partOfSpeech: "v.",
                               meaning: "起飛", example: "", translation: "")
        let catalog = Catalog(words: [longer, entry, tool, took], version: "test")
        XCTAssertEqual(catalog.search(" TOOK "), [took, entry, longer])
        XCTAssertEqual(catalog.search("café"), [longer, tool, took])
        XCTAssertEqual(catalog.suggestions("taek"), [entry])
        let neighbors = ["chase", "share", "chart"].map {
            StudyWord(id: $0, word: $0, aliases: [], partOfSpeech: "動詞", meaning: "測試", example: "", translation: "")
        }
        let spelling = Catalog(words: Catalog.preview.search("charge") + neighbors, version: "test")
        XCTAssertEqual(spelling.suggestions("chare").map(\.word), ["charge", "chase", "share"])
        let text = "\u{feff}TOOK\r\n cafe\u{301} \nCAFÉ\nTake\nunknown\nUNKNOWN"
        let batch = catalog.preview(text, enrolled: [entry.id])
        XCTAssertEqual(batch.newWords, [took, longer])
        XCTAssertEqual(batch.rows.first?.core, [took, entry])
        XCTAssertEqual(batch.rows.first?.selected, [took.id])
        XCTAssertEqual(batch.rows.first { $0.id == "café" }?.core, [longer, tool, took])
        XCTAssertEqual(batch.existing, [entry.id])
        XCTAssertEqual(batch.missing, ["unknown"])
        XCTAssertEqual(batch.repeated, ["CAFÉ", "UNKNOWN"])
        XCTAssertEqual(catalog.preview(text, enrolled: [entry.id], selections: ["café": [tool.id]]).newWords,
                       [took, tool])
    }

    func testAliasPrefixAndExactBatch() {
        let catalog = Catalog(words: [entry], version: "test")
        XCTAssertEqual(catalog.search(" TOo "), [entry])
        let batch = catalog.preview(" too\nTOOK\ntake\nXYZ\nxyz\n", enrolled: [])
        XCTAssertEqual(batch.newWords, [entry])
        XCTAssertEqual(batch.missing, ["too", "XYZ"])
        XCTAssertEqual(batch.repeated, ["take", "xyz"])
        XCTAssertEqual(catalog.preview("took", enrolled: ["w1"]).newWords, [])
    }

    func testCapitalizationRanksSharedSpellingsWithoutHidingEitherEntry() {
        let lead = StudyWord(id: "lead", word: "lead", aliases: ["led"], partOfSpeech: "動詞",
                             meaning: "帶領", example: "", translation: "")
        let led = StudyWord(id: "led", word: "LED", aliases: ["LEDs"], partOfSpeech: "名詞",
                            meaning: "發光二極體", example: "", translation: "")
        let catalog = Catalog(senses: [lead, led, entry].map { .init($0) }, version: "test",
                              preferredSenses: ["led": lead.id])

        XCTAssertEqual(catalog.search(" LED "), [led, lead])
        XCTAssertEqual(catalog.search("led"), [lead, led])
        XCTAssertEqual(catalog.search("Led"), [lead, led])
        XCTAssertEqual(catalog.search("leds"), [led])
        XCTAssertEqual(catalog.preview("TOOK\nLED\nled\nLed\nLEDs", enrolled: []).newWords, [entry, led, lead])
        XCTAssertEqual(catalog.preview("Led", enrolled: []).newWords, [lead])
        XCTAssertEqual(catalog.preview("LED", enrolled: [], selections: ["LED": [lead.id]]).newWords, [lead])
    }

    func testClockAbbreviationCanHaveAnExplicitCapitalizedDefault() {
        let be = StudyWord(id: "be", word: "be", aliases: ["am"], partOfSpeech: "動詞",
                           meaning: "是", example: "", translation: "")
        let am = StudyWord(id: "am", word: "am", aliases: ["a.m."], partOfSpeech: "副詞",
                           meaning: "上午", example: "", translation: "")
        let catalog = Catalog(senses: [be, am].map { .init($0) }, version: "test",
                              preferredSenses: ["am": be.id, "AM": am.id])
        XCTAssertEqual(catalog.preview("AM\nam\na.m.", enrolled: []).newWords, [am, be])
        XCTAssertEqual(catalog.search("AM"), [am, be])
    }

    func testDictionarySearchOrdersExactSpellingsByPreferredSense() {
        let be = StudyWord(id: "be", word: "be", aliases: ["am"], partOfSpeech: "動詞",
                           meaning: "是", example: "", translation: "")
        let am = StudyWord(id: "am", word: "am", aliases: ["a.m."], partOfSpeech: "副詞",
                           meaning: "上午", example: "", translation: "")
        let lead = StudyWord(id: "lead", word: "lead", aliases: ["led"], partOfSpeech: "動詞",
                             meaning: "帶領", example: "", translation: "")
        let led = StudyWord(id: "led", word: "LED", aliases: ["LEDs"], partOfSpeech: "名詞",
                            meaning: "發光二極體", example: "", translation: "")
        let catalog = Catalog(senses: [am, be, led, lead].map { .init($0) }, version: "test",
                              preferredSenses: ["am": be.id, "AM": am.id, "led": lead.id])
        XCTAssertEqual(catalog.search("am"), [be, am])
        XCTAssertEqual(catalog.search("AM"), [am, be])
        XCTAssertEqual(catalog.search("led"), [lead, led])
        XCTAssertEqual(catalog.search("LED"), [led, lead])
    }

    func testPreviewCatalogResolvesEveryFormAndDeduplicatesImports() throws {
        let catalog = Catalog.preview
        let original = StudyWord.previewWords + StudyWord.additionalPreviewWords
        let ids = original.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        for word in original {
            for form in [word.word] + word.aliases {
                XCTAssertTrue(catalog.search(form).contains(word), form)
                XCTAssertEqual(catalog.preview(form, enrolled: []).newWords.map(\.id), [word.id], form)
            }
        }
        let forms = original.flatMap { [$0.word] + $0.aliases }
        let batch = catalog.preview((forms + forms).joined(separator: "\n"), enrolled: [])
        XCTAssertEqual(batch.newWords.map(\.id), ids)
        XCTAssertEqual(batch.repeated.count, forms.count * 2 - ids.count)

        let irregular = catalog.preview("criteria\nran out of", enrolled: [])
        XCTAssertEqual(irregular.newWords.map(\.word), ["criterion", "run out of"])

        let senses = catalog.search("charge")
        XCTAssertEqual(senses.map(\.meaning), ["收費；索價", "充電", "費用"])
        XCTAssertEqual(catalog.preview("charged", enrolled: []).rows.first?.core, Array(senses.prefix(2)))
        let charging = try XCTUnwrap(senses.first { $0.meaning == "充電" })
        let selected = catalog.preview("charge\ncharged", enrolled: [],
                                       selections: ["charge": [charging.id], "charged": [charging.id]])
        XCTAssertEqual(selected.newWords, [charging])
        XCTAssertEqual(selected.repeated, ["charged"])
    }

    func testBatchSelectsOneCoreSenseAndNeverAutoSelectsAReplacement() throws {
        let senses = Catalog.preview.search("charge")
        let first = try XCTUnwrap(senses.first)
        let second = senses[1]
        let other = try XCTUnwrap(senses.last)
        let catalog = Catalog(senses: [.init(other, isFoundational: false), .init(first), .init(second),
                                      .init(entry, isFoundational: false)], version: "test")
        let initial = catalog.preview("charge\ntake", enrolled: [])
        XCTAssertEqual(initial.newWords, [first, entry])
        XCTAssertEqual(initial.rows.first?.core, [first, second])
        XCTAssertEqual(initial.rows.first?.other, [other])
        XCTAssertTrue(initial.missing.isEmpty)

        let existing = catalog.preview("charge", enrolled: [first.id])
        XCTAssertEqual(existing.existing, [first.id])
        XCTAssertTrue(existing.newWords.isEmpty)
        XCTAssertEqual(existing.rows.first?.selected, [])
        let edited = catalog.preview(" CHARGE\nunknown", enrolled: [first.id],
                                     selections: ["charge": [first.id, second.id, other.id]])
        XCTAssertEqual(edited.newWords, [second, other])
        XCTAssertEqual(edited.missing, ["unknown"])
        XCTAssertTrue(catalog.preview("charge", enrolled: [], selections: ["charge": []]).newWords.isEmpty)
    }

    func testContinuousPracticeStopsAtTargetAndResumesAfterBudgetChanges() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let words = Array(StudyWord.previewWords.prefix(2))
        let catalog = Catalog(words: words, version: "test")
        let session = try StudySession(catalog: catalog, url: url)
        try session.prepareNext()
        XCTAssertNil(session.current)
        XCTAssertEqual(session.todayTarget, 0)
        try session.add(words)
        let normalTarget = session.todayTarget
        try session.setDailyMinutes(1)
        let target = session.todayTarget
        XCTAssertLessThan(target, normalTarget)
        XCTAssertGreaterThan(target, words.count)
        for i in 0..<target {
            try session.prepareNext()
            let word = try XCTUnwrap(session.current)
            XCTAssertEqual(word, words[i % 2])
            try session.present(word)
            let id = try XCTUnwrap(session.presentation).id
            try session.reveal(true, for: id)
            try session.rate(i != 1, for: id)
        }
        try session.prepareNext()
        XCTAssertNil(session.current)
        let resumed = try StudySession(catalog: catalog, url: url)
        try resumed.prepareNext()
        XCTAssertEqual(resumed.todayCompleted, target)
        XCTAssertEqual(resumed.todayTarget, target)
        XCTAssertTrue(resumed.todayFinished)
        XCTAssertNil(resumed.current)
        try resumed.setDailyMinutes(2)
        try resumed.prepareNext()
        try resumed.present(XCTUnwrap(resumed.current))
        let id = try XCTUnwrap(resumed.presentation).id
        try resumed.setDailyMinutes(1)
        try resumed.prepareNext()
        XCTAssertEqual(resumed.presentation?.id, id)
        try resumed.reveal(true, for: id)
        try resumed.rate(true, for: id)
        try resumed.prepareNext(extraPractice: true)
        try resumed.present(XCTUnwrap(resumed.current))
        let extra = try XCTUnwrap(resumed.presentation).id
        try resumed.reveal(true, for: extra)
        try resumed.rate(true, for: extra, extraPractice: true)
        XCTAssertEqual(try StudySession(catalog: catalog, url: url).todayCompleted, target + 2)
    }

    func testUnfamiliarLastCardWaitsForThreeDistinctWordsAndCountsTowardTarget() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let words = Array(StudyWord.previewWords.prefix(4))
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let session = try StudySession(catalog: Catalog(words: words, version: "test"), url: url,
                                       policy: PracticePolicy(choiceCount: 5, choiceDelaySeconds: 4), now: { now })
        try session.add(words)
        try session.setDailyMinutes(2)
        try session.startActivity()
        var original: Exercise?
        var intervening = Set<StudyWord>()
        for i in 0..<7 {
            try session.prepareNext()
            let word = try XCTUnwrap(session.current)
            try session.present(word)
            let shown = try XCTUnwrap(session.presentation)
            if i == 3 { original = shown.exercise }
            if i > 3 { intervening.insert(word) }
            // Exhaust the two minutes after the third intervening word, regardless of the cost model.
            if i == 6 { now.addTimeInterval(60) }
            try session.reveal(true, for: shown.id)
            if i == 6 { now.addTimeInterval(60) }
            try session.rate(i != 3, for: shown.id)
        }
        XCTAssertEqual(intervening, Set(words.prefix(3)))
        try session.prepareNext()
        XCTAssertNil(session.current)
        try session.setDailyMinutes(3)
        try session.prepareNext()
        try session.present(XCTUnwrap(session.current))
        let retry = try XCTUnwrap(session.presentation)
        XCTAssertEqual(retry.exercise, original)
        try session.reveal(true, for: retry.id)
        try session.rate(true, for: retry.id)
        XCTAssertEqual(session.todayCompleted, 8)
    }

    func testFirstCardUsesSelectedUsageThenSimplifiesOnReview() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let words = StudyWord.previewWords
        let hesitate = try XCTUnwrap(words.first { $0.word == "hesitate" })
        let repair = try XCTUnwrap(words.first { $0.word == "repair" })
        let catalog = Catalog(words: [hesitate, repair], version: "test")
        let session = try StudySession(catalog: catalog, url: url)
        try session.open(hesitate)
        try session.add(catalog.words)
        try session.present(hesitate)
        let first = try XCTUnwrap(session.presentation)
        XCTAssertEqual(session.cardDetail, .standard)
        try session.reveal(true, for: first.id)
        XCTAssertEqual(session.cardDetail, .usage(english: "hesitate to ask", translation: "猶豫要不要開口問"))
        let resumed = try StudySession(catalog: catalog, url: url)
        XCTAssertEqual(resumed.cardDetail, session.cardDetail)
        try resumed.rate(false, for: first.id)
        try resumed.present(repair)
        let simple = try XCTUnwrap(resumed.presentation)
        try resumed.reveal(true, for: simple.id)
        XCTAssertEqual(resumed.cardDetail, .standard)
        try resumed.rate(true, for: simple.id)
        try resumed.restart()
        try resumed.present(hesitate)
        let retry = try XCTUnwrap(resumed.presentation)
        try resumed.reveal(true, for: retry.id)
        XCTAssertEqual(resumed.cardDetail, .standard)
        try resumed.rate(true, for: retry.id)
        try resumed.present(repair)
        try resumed.reveal(true, for: XCTUnwrap(resumed.presentation).id)
        XCTAssertEqual(resumed.cardDetail, .answerOnly)
        XCTAssertEqual(try StudySession(catalog: catalog, url: url).cardDetail, .answerOnly)
    }

    func testCardUsageNeedsTwoConsecutiveUnpausedErrors() throws {
        let words = [0, 1, 2, 4].map { StudyWord.previewWords[$0] }
        let word = words[0]
        let catalog = Catalog(words: words, version: "test")
        let usage = CardDetail.usage(english: word.example, translation: word.translation)
        for (firstCorrect, pauseSecond, expected) in [(false, false, usage), (true, false, .standard), (false, true, .standard)] {
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let session = try StudySession(catalog: catalog, url: url)
            try session.add([word])
            try session.record(.exposed(words.dropFirst().map(\.id), Date()))
            session.memory.practice(words[1].id, at: Date())
            try session.present(word)
            let card = try XCTUnwrap(session.presentation)
            try session.reveal(true, for: card.id)
            XCTAssertEqual(session.cardDetail, usage)
            try session.rate(true, for: card.id)
            for (correct, pause) in [(firstCorrect, false), (false, pauseSecond)] {
                try session.restart()
                try session.present(word)
                let question = try XCTUnwrap(session.presentation)
                try session.reveal(true, for: question.id)
                let wrong = try XCTUnwrap(question.exercise.options.first { $0.id != word.id })
                try session.answer(correct ? word.id : wrong.id, for: question.id)
                if pause { try session.pause(question.id) }
                try session.next(question.id)
            }
            let cards = PracticePolicy(choiceCount: 5, choiceDelaySeconds: 4)
            let review = try StudySession(catalog: catalog, url: url, policy: cards)
            try review.restart()
            try review.present(word)
            try review.reveal(true, for: XCTUnwrap(review.presentation).id)
            XCTAssertEqual(review.cardDetail, expected)
            XCTAssertEqual(try StudySession(catalog: catalog, url: url).cardDetail, expected)
        }
    }

    func testResumeFeedbackWithoutScoringTwiceAndReplay() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let words = StudyWord.previewWords
        let entry = words[0]
        let catalog = Catalog(words: words, version: "demo-2")
        let first = try StudySession(catalog: catalog, url: url)
        try first.open(entry)
        XCTAssertTrue(first.queue.isEmpty)
        try first.add([entry, entry])
        try first.record(.exposed([words[1].id, words[2].id, words[4].id], Date()))
        try first.present(entry)
        let card = try XCTUnwrap(first.presentation)
        XCTAssertEqual(card.exercise.mode, .card)
        try first.rate(false, for: card.id)
        try first.next(card.id)
        XCTAssertEqual(first.current, entry)
        try first.reveal(true, for: card.id)
        let back = try StudySession(catalog: catalog, url: url)
        XCTAssertTrue(back.revealed)
        try back.answer(entry.id, for: card.id)
        try back.next(card.id)
        XCTAssertEqual(back.presentation?.id, card.id)
        try back.rate(true, for: card.id)
        try back.rate(false, for: card.id)
        XCTAssertTrue(back.answers.isEmpty)
        XCTAssertNil(back.current)
        back.memory.practice(words[1].id, at: Date())
        try back.restart()
        try back.present(entry)
        let choice = try XCTUnwrap(back.presentation)
        XCTAssertEqual(choice.exercise.mode, .choice)
        XCTAssertEqual(choice.exercise.direction, .chineseToEnglish)
        let wrong = try XCTUnwrap(choice.exercise.options.first { $0.id != entry.id })
        try back.rate(true, for: choice.id)
        try back.answer(wrong.id, for: choice.id)
        let resumed = try StudySession(catalog: catalog, url: url)
        try resumed.answer(entry.id, for: choice.id)
        XCTAssertEqual(resumed.recent, [entry])
        XCTAssertEqual(resumed.queue, [entry])
        XCTAssertEqual(resumed.answers.map(\.choice), [wrong.word])
        XCTAssertEqual(resumed.feedback?.option, wrong)
        XCTAssertEqual(resumed.feedback?.correct, false)
        try resumed.prepareNext()
        XCTAssertEqual(resumed.todayCompleted, 1)
        XCTAssertEqual(resumed.presentation?.id, choice.id)
        XCTAssertNil(resumed.correctionTapID(studying: false))
        try resumed.next(XCTUnwrap(resumed.correctionTapID(studying: true)))
        XCTAssertEqual(resumed.todayCompleted, 2)
        XCTAssertNil(resumed.current)
        try resumed.restart()
        XCTAssertEqual(resumed.current, entry)
        XCTAssertNil(resumed.feedback)
        try resumed.present(entry)
        let delayed = try XCTUnwrap(resumed.presentation)
        XCTAssertEqual(delayed.exercise.mode, .delayed)
        XCTAssertEqual(delayed.exercise.direction, .englishToChinese)
        try resumed.reveal(true, for: card.id)
        try resumed.answer(entry.id, for: delayed.id)
        XCTAssertFalse(resumed.revealed)
        XCTAssertEqual(resumed.answers.map(\.choice), [wrong.word])
        XCTAssertNil(resumed.feedback)
        try resumed.reveal(false, for: delayed.id)
        try resumed.answer(entry.id, for: delayed.id)
        XCTAssertEqual(resumed.answers.map(\.correct), [false, true])
        XCTAssertEqual(resumed.feedback?.choice, entry.meaning)
        XCTAssertNil(resumed.correctionTapID(studying: true))
        XCTAssertEqual(resumed.feedback?.reveal.manual, false)
    }

    func testUnfamiliarCardReappearsOnceAfterThreeWordsAndCarriesOver() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let words = Array(StudyWord.previewWords.prefix(7))
        let catalog = Catalog(words: words, version: "demo-2")
        let session = try StudySession(catalog: catalog, url: url)
        try session.add(Array(words.prefix(4)))
        try session.present(words[0])
        let card = try XCTUnwrap(session.presentation)
        try session.reveal(true, for: card.id)
        try session.rate(false, for: card.id)
        try session.rate(false, for: card.id)
        try session.add([words[0]] + words[4...])
        XCTAssertEqual(session.index, 1)
        XCTAssertEqual(session.enrolledWords, words)
        XCTAssertEqual(session.queue, Array(words.prefix(4)) + [words[0]] + words[4...])
        for word in words[1...3] {
            XCTAssertFalse(session.isRetry)
            try session.present(word)
            let shown = try XCTUnwrap(session.presentation)
            try session.reveal(true, for: shown.id)
            try session.answer(word.id, for: shown.id)
            try session.next(shown.id)
        }
        let resumed = try StudySession(catalog: catalog, url: url)
        XCTAssertTrue(resumed.isRetry)
        try resumed.present(words[0])
        let retry = try XCTUnwrap(resumed.presentation)
        XCTAssertEqual(retry.exercise, card.exercise)
        XCTAssertNotEqual(retry.id, card.id)
        try resumed.reveal(true, for: retry.id)
        try resumed.rate(false, for: retry.id)
        XCTAssertFalse(resumed.isRetry)
        XCTAssertEqual(resumed.answers.map(\.option), Array(words[1...3]))
        for word in words[4...] {
            try resumed.present(word)
            let shown = try XCTUnwrap(resumed.presentation)
            try resumed.reveal(true, for: shown.id)
            if shown.exercise.mode == .card {
                try resumed.rate(true, for: shown.id)
            } else {
                try resumed.answer(word.id, for: shown.id)
                try resumed.next(shown.id)
            }
        }
        XCTAssertNil(resumed.current)
        try resumed.restart()
        XCTAssertEqual(resumed.queue.first, words[0])
        XCTAssertEqual(resumed.queue.count, words.count)
        XCTAssertEqual(Set(resumed.queue), Set(words))
        try resumed.present(words[0])
        XCTAssertEqual(resumed.presentation?.exercise, card.exercise)
    }

    func testConfiguredGapAndInsufficientSpacePrioritizeWithoutDroppingWords() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let words = Array(StudyWord.previewWords.prefix(3))
        let catalog = Catalog(words: words, version: "demo-2")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let json = #"{"choice_count":4,"choice_delay_seconds":4,"retry_gap_words":2,"correct_feedback_milliseconds":720}"#
        let policy = try decoder.decode(PracticePolicy.self, from: Data(json.utf8))
        let session = try StudySession(catalog: catalog, url: url, policy: policy)
        XCTAssertEqual(session.correctFeedbackMilliseconds, 720)
        try session.add(words)
        try session.present(words[0])
        let first = try XCTUnwrap(session.presentation)
        try session.reveal(true, for: first.id)
        try session.rate(false, for: first.id)
        let resumed = try StudySession(catalog: catalog, url: url)
        XCTAssertEqual(resumed.queue, words + [words[0]])
        for word in [words[1], words[2], words[0]] {
            try resumed.present(word)
            let shown = try XCTUnwrap(resumed.presentation)
            try resumed.reveal(true, for: shown.id)
            try resumed.rate(word != words[1], for: shown.id)
        }
        XCTAssertNil(resumed.current)
        let finished = try StudySession(catalog: catalog, url: url)
        try finished.restart()
        XCTAssertEqual(finished.queue, [words[1], words[0], words[2]])
        XCTAssertEqual(finished.enrolledWords, words)
        try finished.present(words[1])
        XCTAssertEqual(finished.presentation?.exercise.direction, .chineseToEnglish)
    }

    func testDailyOrderKeepsCurrentQuestionAndExcludesPausedErrors() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let words = [0, 1, 2, 4].map { StudyWord.previewWords[$0] }
        let catalog = Catalog(words: words, version: "demo-2")
        let session = try StudySession(catalog: catalog, url: url, now: { now })
        try session.add(words)
        try session.prepareToday()
        try session.present(words[0])
        let card = try XCTUnwrap(session.presentation)
        try session.reveal(true, for: card.id)
        try session.rate(true, for: card.id)
        for word in words[1...2] {
            try session.present(word)
            let shown = try XCTUnwrap(session.presentation)
            try session.reveal(true, for: shown.id)
            try session.answer(words[0].id, for: shown.id)
            if word == words[1] { try session.pause(shown.id) }
            try session.next(shown.id)
        }
        session.memory.practice(words[3].id, at: now)
        try session.present(words[3])
        let current = try XCTUnwrap(session.presentation)
        try session.prepareToday()
        XCTAssertEqual(session.queue, words)
        XCTAssertEqual(session.index, 3)
        now.addTimeInterval(86400)
        try session.prepareToday()
        XCTAssertEqual(session.presentation?.id, current.id)
        XCTAssertEqual(session.queue, [words[3], words[2], words[0], words[1]])
        try session.answer(words[3].id, for: current.id)
        try session.next(current.id)
        let resumed = try StudySession(catalog: catalog, url: url, now: { now })
        try resumed.prepareToday()
        XCTAssertEqual(resumed.current, words[2])
        XCTAssertEqual(resumed.queue, session.queue)
        XCTAssertEqual(resumed.answers.map(\.correct), [false, false, true])
        for word in [words[2], words[0], words[1]] {
            try resumed.present(word)
            let shown = try XCTUnwrap(resumed.presentation)
            try resumed.reveal(true, for: shown.id)
            if shown.exercise.mode == .card {
                try resumed.rate(true, for: shown.id)
            } else {
                try resumed.answer(word == words[2] ? words[3].id : word.id, for: shown.id)
                try resumed.next(shown.id)
            }
        }
        try resumed.restart()
        // Recent exposures wait their turn, including the ungraded question carried across days.
        XCTAssertEqual(resumed.queue, [words[3], words[2], words[0], words[1]])
        XCTAssertEqual(resumed.memory.status(words[2].id, direction: .englishToChinese, at: now).lastDelayedCorrect, false)
        XCTAssertNil(resumed.memory.status(words[1].id, direction: .chineseToEnglish, at: now).lastReview)
    }

    @MainActor
    func testShortDaysReachWordsBeyondACardOnlyEntry() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let words = StudyWord.previewWords
        let session = try StudySession(catalog: Catalog(words: words, version: "demo-2"), url: url, now: { now })
        try session.add(words)
        try session.setDailyMinutes(1)
        var counts: [String: Int] = [:]
        for _ in 0..<90 {
            try session.prepareToday()
            try session.startActivity()
            while !session.todayFinished {
                let word = try XCTUnwrap(session.current)
                counts[word.id, default: 0] += 1
                try session.present(word)
                let shown = try XCTUnwrap(session.presentation)
                now.addTimeInterval(27)
                try session.reveal(true, for: shown.id)
                if shown.exercise.mode == .card {
                    try session.rate(true, for: shown.id)
                } else {
                    try session.answer(word.id, for: shown.id)
                    try session.next(shown.id)
                }
            }
            try session.stopActivity()
            now.addTimeInterval(86400)
        }
        let exposures = words.map { counts[$0.id, default: 0] }
        XCTContext.runActivity(named: "90-day exposures: \(exposures)") { _ in
            XCTAssertFalse(exposures.contains(0), "\(exposures)")
        }
        XCTAssertEqual(Set(session.answers.map(\.exercise.entry.word)), Set(words.map(\.word)).subtracting(["look after"]))
    }

    func testExtraPracticeRetriesOnceAfterThreeOtherWordsWithoutExtendingBudget() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let words = StudyWord.previewWords
        let session = try StudySession(catalog: Catalog(words: words, version: "demo-2"), url: url, now: { now })
        try session.add(words)
        try session.setDailyMinutes(1)
        try session.startActivity()
        let target = words[5]
        let planned = min(session.todayTarget, 60 / 12)
        var seen: [StudyWord] = []
        while let word = session.current {
            let extra = seen.count >= planned
            XCTAssertEqual(session.todayFinished, extra)
            try session.prepareNext(extraPractice: extra)
            seen.append(word)
            try session.present(word)
            let shown = try XCTUnwrap(session.presentation)
            XCTAssertEqual(shown.extra, extra)
            now.addTimeInterval(12)
            try session.reveal(true, for: shown.id)
            if shown.exercise.mode == .card {
                try session.rate(word != target, for: shown.id, extraPractice: extra)
            } else {
                try session.answer(word.id, for: shown.id)
                try session.next(shown.id)
            }
        }
        XCTAssertEqual(seen.map(\.word), (words.prefix(9) + [target] + words.dropFirst(9)).map(\.word))
        XCTAssertEqual(session.dailyMinutes, 1)
        XCTAssertTrue(session.todayFinished)
    }

    func testActivityCheckpointsAndBudgetPersistWithoutCountingBackgroundOrIdleTime() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let words = [0, 1, 2, 4].map { StudyWord.previewWords[$0] }
        let catalog = Catalog(words: words, version: "demo-2")
        func reopen() throws -> StudySession { try StudySession(catalog: catalog, url: url, now: { now }) }
        let session = try reopen()
        try session.add(words)
        try session.prepareToday()
        try session.setDailyMinutes(1)
        try session.startActivity()
        now.addTimeInterval(10)
        try session.startActivity()
        try session.present(words[0])
        let card = try XCTUnwrap(session.presentation)
        try session.reveal(true, for: card.id)
        now.addTimeInterval(45)
        try session.rate(false, for: card.id)
        let checkpoint = try reopen()
        XCTAssertEqual(checkpoint.spentSeconds, 55)
        XCTAssertEqual(checkpoint.dailyMinutes, 1)
        XCTAssertTrue(checkpoint.todayFinished)
        XCTAssertEqual(checkpoint.queue, words)
        try checkpoint.prepareNext()
        XCTAssertNil(checkpoint.current)
        try session.stopActivity()
        now.addTimeInterval(600)
        try session.stopActivity()
        try session.startActivity()
        try session.present(words[1])
        let question = try XCTUnwrap(session.presentation)
        now.addTimeInterval(9)
        try session.answer(words[1].id, for: question.id)
        XCTAssertEqual(try reopen().spentSeconds, 64)
        now.addTimeInterval(2)
        try session.next(question.id)
        XCTAssertEqual(try reopen().spentSeconds, 66)
        try session.setDailyMinutes(15)
        XCTAssertFalse(session.todayFinished)
        now.addTimeInterval(3600)
        try session.stopActivity()
        XCTAssertLessThanOrEqual(try reopen().spentSeconds, 126)
        now.addTimeInterval(86400)
        try session.prepareToday()
        XCTAssertEqual(session.spentSeconds, 0)
        XCTAssertEqual(session.current, words[0])
        try session.present(words[0])
        XCTAssertEqual(session.presentation?.exercise, card.exercise)
    }

    func testOnlyActivityAfterFourAMCountsTowardNewDay() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        var now = try Date("2026-12-17T03:59:50Z", strategy: .iso8601)
        let catalog = Catalog(words: [entry], version: "demo-2")
        let session = try StudySession(catalog: catalog, url: url, calendar: calendar, now: { now })
        try session.add([entry])
        try session.prepareToday()
        try session.startActivity()
        try session.present(entry)
        let id = try XCTUnwrap(session.presentation).id
        try session.reveal(true, for: id)
        try session.rate(true, for: id)
        XCTAssertEqual(session.todayCompleted, 1)
        now.addTimeInterval(15)
        try session.stopActivity()
        let resumed = try StudySession(catalog: catalog, url: url, calendar: calendar, now: { now })
        try resumed.prepareToday()
        XCTAssertEqual(resumed.spentSeconds, 5)
        XCTAssertEqual(resumed.todayCompleted, 0)
    }

    func testSingleQuestionReport() {
        let exercise = Exercise(entry: entry, mode: .delayed, direction: .englishToChinese,
                                options: [StudyWord.previewWords[1], entry, StudyWord.previewWords[0], StudyWord.previewWords[2]])
        let report = ReportTarget.question(exercise).text(version: "test", issue: "選項或正解", note: "  請核對 ")
        XCTAssertEqual(report, "lexvane｜選項或正解\n題目：w1｜delayed｜englishToChinese\n選項：demo-02,w1,demo-01,demo-03\n詞庫版本：test\n備註：請核對")
    }
}

final class LexvaneTests: XCTestCase {
    func testCheckpointCannotSkipRecordedProgressOrReplaceTheSavedBudget() throws {
        try withTemporaryDatabase { url in
            let catalog = Catalog(words: StudyWord.previewWords, version: "test")
            var clock = try Date("2026-12-18T12:00:00+08:00", strategy: .iso8601)
            func reopen() throws -> StudySession {
                try StudySession(catalog: catalog, url: url, history: .recent, now: { clock })
            }
            let initial = try reopen()
            try initial.add(catalog.words)
            try initial.setTodayMinutes(1)
            try initial.prepareNext()
            try initial.present(XCTUnwrap(initial.current))
            let practice = try reopen()
            let id = try XCTUnwrap(practice.presentation?.id)
            try practice.startActivity()
            clock.addTimeInterval(60)
            try practice.reveal(true, for: id)
            try practice.rate(true, for: id)
            try rawExecute(url, sql: "UPDATE study_checkpoint SET event = (SELECT max(id) FROM events)")
            let resumed = try reopen()
            XCTAssertEqual(resumed.todayCompleted, 1)
            XCTAssertEqual(resumed.spentSeconds, 60)
            try rawExecute(url, sql: """
                UPDATE study_checkpoint SET state = json_set(CAST(state AS TEXT), '$.overrideMinutes', 9)
                """)
            XCTAssertEqual(try reopen().todayMinutes, 1)
            try rawExecute(url, sql: """
                UPDATE events SET data = json_set(CAST(data AS TEXT), '$.todayBudget.minutes', 2)
                WHERE json_type(CAST(data AS TEXT), '$.todayBudget') IS NOT NULL
                """)
            XCTAssertEqual(try reopen().todayMinutes, 2)
        }
    }

    func testResumeBeforeScoringAndPauseAfterFeedback() throws {
        try withTemporaryDatabase { url in
            let words = [0, 1, 2, 5].map { StudyWord.previewWords[$0] }
            let catalog = Catalog(words: words, version: "demo-2")
            let first = words[0]
            let policy = try PracticePolicy.bundled()
            let session = try StudySession(catalog: catalog, url: url, policy: policy)
            try session.add([first])
            try session.record(.exposed(words.dropFirst().map(\.id), Date()))
            session.memory.practice(words[1].id, at: Date())
            try session.present(first)
            let card = try XCTUnwrap(session.presentation)
            try session.reveal(true, for: card.id)
            try session.rate(true, for: card.id)
            try session.restart()
            try session.present(first)
            let shown = try XCTUnwrap(session.presentation)
            XCTAssertEqual(try rawScalar(url, sql: "SELECT count(*) FROM events WHERE json_array_length(CAST(data AS TEXT), '$.shown._0.exercise.options') = 4"), 1)
            let wrong = try XCTUnwrap(shown.exercise.options.first { $0.id != first.id })
            try session.answer(wrong.word, for: shown.id)
            XCTAssertNil(session.feedback)
            let resumed = try StudySession(catalog: catalog, url: url)
            try resumed.present(first)
            XCTAssertEqual(resumed.presentation?.id, shown.id)
            XCTAssertEqual(resumed.presentation?.exercise, shown.exercise)
            XCTAssertTrue(resumed.answers.isEmpty)
            let before = try rawScalar(url, sql: "SELECT count(*) FROM events")
            try resumed.answer(wrong.id, for: shown.id)
            XCTAssertEqual(try rawScalar(url, sql: "SELECT count(*) FROM events"), before + 1)
            try resumed.pause(shown.id)
            let review = try StudySession(catalog: catalog, url: url)
            XCTAssertEqual(review.feedback?.exercise.entry, first)
            XCTAssertEqual(review.feedback?.version, "demo-2")
            XCTAssertEqual(review.answers.map(\.correct), [false])
            XCTAssertTrue(review.paused.contains(shown.exercise.questionID))
            let reordered = Exercise(entry: first, mode: .delayed, direction: shown.exercise.direction,
                                     options: shown.exercise.options.reversed())
            XCTAssertTrue(review.paused.contains(reordered.questionID))
            let opposite = Exercise.make(entry: first, words: words, step: 2, paused: review.paused)
            XCTAssertEqual(opposite.direction, .englishToChinese)
            XCTAssertEqual(opposite.mode, .delayed)
            let differentOptions = Array(words.prefix(3)) + [StudyWord.previewWords[4]]
            XCTAssertEqual(Exercise.make(entry: first, words: differentOptions, step: 1, paused: review.paused).mode, .choice)
            XCTAssertEqual(Exercise.make(entry: words[1], words: words, step: 1, paused: review.paused).mode, .choice)
            try review.next(shown.id)
            XCTAssertNil(review.current)
            try review.add([first, words[1]])
            XCTAssertEqual(review.queue.map(\.id), [first.id, words[1].id])
            XCTAssertEqual(review.current, words[1])
            try review.present(words[1])
            let delayed = try XCTUnwrap(review.presentation)
            try review.reveal(true, for: delayed.id)
            try review.reveal(false, for: delayed.id)
            try review.answer(words[1].id, for: delayed.id)
            try review.next(delayed.id)
            let again = try StudySession(catalog: catalog, url: url)
            XCTAssertEqual(again.answers.last?.reveal.manual, true)
            try again.restart()
            XCTAssertEqual(again.current?.id, first.id)
            try again.present(first)
            let fallback = try XCTUnwrap(again.presentation)
            XCTAssertEqual(fallback.exercise.mode, .card)
            XCTAssertEqual(fallback.exercise.direction, shown.exercise.direction)
            XCTAssertTrue(fallback.exercise.options.isEmpty)
            try again.reveal(true, for: fallback.id)
            try again.rate(true, for: fallback.id)
            XCTAssertEqual(again.answers.map(\.exercise), [shown.exercise, delayed.exercise])
            XCTAssertEqual(again.current, words[1])
        }
    }

    func testPreviewCatalogSupportsFourChoicesInBothDirections() {
        let words = Catalog.preview.words
        for word in words {
            for direction in [Exercise.Direction.englishToChinese, .chineseToEnglish] {
                let question = Exercise.make(entry: word, words: words, step: 0, mode: .choice, direction: direction)
                let context = "\(word.word) \(direction)"
                guard question.mode == .choice else {
                    XCTFail("\(context): expected choice, got \(question.mode)")
                    continue
                }
                XCTAssertEqual(question.direction, direction, context)
                XCTAssertEqual(question.options.count, 4, context)
                XCTAssertEqual(Set(question.options.map(\.partOfSpeech)), [word.partOfSpeech], context)
                XCTAssertEqual(Set(question.options.map(question.label(for:))).count, 4, context)
                XCTAssertEqual(question.options.filter { $0.id == word.id }, [word], context)
            }
        }
    }

    func testChoicesKeepAbbreviationsAndOrdinaryWordsInSeparatePools() throws {
        let words = [
            ("3D", "立體的"), ("LED", "發光二極體"), ("GPS", "全球定位系統"), ("USB", "通用序列匯流排"),
            ("key", "鑰匙"), ("map", "地圖"), ("pen", "筆"), ("bag", "袋子")
        ].map { StudyWord(id: $0.0, word: $0.0, aliases: [], partOfSpeech: "名詞",
                          meaning: $0.1, example: "", translation: "") }
        let abbreviated = Array(words.prefix(4))
        let ordinary = Array(words.suffix(4))
        let catalog = Catalog(words: words, version: "test")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let memory = MemoryModel()
        for direction in [Exercise.Direction.chineseToEnglish, .englishToChinese] {
            for (group, others) in [(abbreviated, ordinary), (ordinary, abbreviated)] {
                let target = try XCTUnwrap(group.first)
                let familiar = Exercise.Candidates(catalog: catalog, enrolled: Set(words.map(\.id)),
                                                   exams: [], memory: memory, at: date)
                let choice = Exercise.make(entry: target, words: words, step: 0, mode: .choice, direction: direction,
                                           scope: familiar.snapshot(memory: memory, at: date))
                XCTAssertEqual(Set(choice.options.map(\.id)), Set(group.map(\.id)))
                let scarce = Exercise.Candidates(catalog: catalog, enrolled: Set(([target] + others).map(\.id)),
                                                 exams: [], memory: memory, at: date)
                let card = Exercise.make(entry: target, words: words, step: 0, mode: .choice, direction: direction,
                                         scope: scarce.snapshot(memory: memory, at: date))
                XCTAssertEqual(card.mode, .card)
                let saved = Exercise(entry: target, mode: .choice, direction: direction,
                                     options: [target] + Array(others.prefix(3)))
                XCTAssertFalse(saved.unambiguous(in: catalog))
            }
        }
    }

    func testChoicesUseTheSameInitialCaseInBothDirections() {
        let groups = [
            [("Monday", "星期一"), ("Friday", "星期五"), ("Sunday", "星期日"), ("Tuesday", "星期二")],
            [("motion", "動作"), ("fridge", "冰箱"), ("sandal", "涼鞋"), ("trumpet", "小號")],
            [("Mr.", "先生"), ("Capt.", "上尉"), ("Dr.", "博士"), ("Prof.", "教授")],
            [("am", "上午"), ("pm", "下午"), ("km", "公里"), ("cm", "公分")]
        ].map { group in
            group.map { StudyWord(id: $0.0, word: $0.0, aliases: [], partOfSpeech: "名詞",
                                  meaning: $0.1, example: "", translation: "") }
        }
        let words = groups.flatMap { $0 }
        let catalog = Catalog(words: words, version: "test")
        let weekdays = groups[0]
        let unseen = weekdays[3]
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var memory = MemoryModel()
        for word in words where word != unseen { memory.expose(word.id, at: date) }
        let candidates = Exercise.Candidates(catalog: catalog, enrolled: Set(words.map(\.id)),
                                             exams: [], memory: memory, at: date)
        let beforeExposure = candidates.snapshot(memory: memory, at: date)
        memory.expose(unseen.id, at: date)
        let afterExposure = candidates.snapshot(memory: memory, at: date)
        for direction in [Exercise.Direction.chineseToEnglish, .englishToChinese] {
            let firstCard = Exercise.make(entry: weekdays[0], words: words, step: 0, mode: .choice, direction: direction,
                                          scope: beforeExposure)
            XCTAssertEqual(firstCard.mode, .card, "Don't use unseen distractors for \(direction)")
            for group in groups {
                let target = group[0]
                let question = Exercise.make(entry: target, words: words, step: 0, mode: .choice, direction: direction,
                                             scope: afterExposure)
                XCTAssertEqual(Set(question.options.map(\.id)), Set(group.map(\.id)), "\(target.word) \(direction)")
                let enrolled = [target] + words.filter { !group.contains($0) }
                var sparseMemory = MemoryModel()
                for word in enrolled { sparseMemory.expose(word.id, at: date) }
                let sparse = Exercise.Candidates(catalog: catalog, enrolled: Set(enrolled.map(\.id)),
                                                 exams: [], memory: sparseMemory, at: date)
                let fallback = Exercise.make(entry: target, words: words, step: 0, mode: .choice, direction: direction,
                                              scope: sparse.snapshot(memory: sparseMemory, at: date))
                XCTAssertEqual(fallback.mode, .card, "\(target.word) \(direction)")
            }
        }
    }

    func testConfiguredChoicesFallBackToUnscoredCardWhenInsufficient() throws {
        try withTemporaryDatabase { url in
            let words = Array(StudyWord.previewWords.prefix(3))
            let catalog = Catalog(words: words, version: "test")
            let session = try StudySession(catalog: catalog, url: url, policy: PracticePolicy(choiceCount: 3, choiceDelaySeconds: 6))
            try session.add(words)
            try session.present(words[0])
            let card = try XCTUnwrap(session.presentation)
            try session.reveal(true, for: card.id)
            try session.rate(true, for: card.id)
            try session.present(words[1])
            let choice = try XCTUnwrap(session.presentation)
            XCTAssertEqual(choice.exercise.options.count, 3)
            try session.answer(words[1].id, for: choice.id)
            try session.next(choice.id)
            let reopened = try StudySession(catalog: catalog, url: url, policy: PracticePolicy.bundled())
            try reopened.present(words[2])
            let fallback = try XCTUnwrap(reopened.presentation)
            XCTAssertEqual(fallback.exercise.mode, .card)
            try reopened.reveal(true, for: fallback.id)
            try reopened.rate(true, for: fallback.id)
            XCTAssertEqual(reopened.answers.map(\.option), [words[1]])
        }
    }

    func testLookupWindowIsPerWordAcrossReopen() throws {
        try withTemporaryDatabase { url in
            let words = StudyWord.previewWords
            let catalog = Catalog(words: words, version: "demo-1")
            let session = try StudySession(catalog: catalog, url: url)
            let start = Date()
            try session.open(words[0], at: start)
            try session.open(words[1], at: start)
            let reopened = try StudySession(catalog: catalog, url: url)
            try reopened.open(words[0], at: start.addingTimeInterval(59))
            XCTAssertEqual(try rawScalar(url, sql: "SELECT count(*) FROM events WHERE boundary IS NULL"), 2)
            XCTAssertEqual(reopened.recent.map(\.id), [words[0].id, words[1].id])
            let repeatRead = try StudySession(catalog: catalog, url: url)
            XCTAssertEqual(repeatRead.recent.map(\.id), [words[0].id, words[1].id])
            try reopened.open(words[0], at: start.addingTimeInterval(60))
            XCTAssertEqual(try rawScalar(url, sql: "SELECT count(*) FROM events WHERE boundary IS NULL"), 3)
            try reopened.open(words[1], at: start.addingTimeInterval(61))
            let later = try StudySession(catalog: catalog, url: url)
            XCTAssertEqual(later.recent.map(\.id), [words[1].id, words[0].id])
        }
    }

    func testAppIdentity() {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "app.lexvane")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, "lexvane")
    }

    func testPersistenceSaveReopenReadAndDelete() throws {
        try withTemporaryDatabase { url in
            let writer = SQLiteProbeStore(fileURL: url)
            XCTAssertNil(try writer.value(forKey: 7))
            try writer.save(key: 7, value: 42)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

            // A different helper and connection must read committed on-disk data.
            let reader = SQLiteProbeStore(fileURL: url)
            XCTAssertEqual(try reader.value(forKey: 7), 42)
            XCTAssertEqual(try rawScalar(url, sql: "PRAGMA user_version"), 1)
            try reader.save(key: 7, value: -99)
            XCTAssertEqual(try writer.value(forKey: 7), -99)
            try reader.delete(key: 7)
            XCTAssertNil(try SQLiteProbeStore(fileURL: url).value(forKey: 7))
            print("Simulator SQLite \(String(cString: sqlite3_libversion())); source ID: \(String(cString: sqlite3_sourceid()))")
        }
    }

    func testPersistenceFailedMigrationPreservesExistingData() throws {
        try withTemporaryDatabase { url in
            // A conflicting unversioned table must fail, not reset existing data.
            try rawExecute(url, sql: "CREATE TABLE probe_values (key INTEGER PRIMARY KEY, value INTEGER NOT NULL); INSERT INTO probe_values VALUES (7, 42)")
            XCTAssertThrowsError(try SQLiteProbeStore(fileURL: url).save(key: 7, value: 99)) { error in
                guard case SQLiteProbeStore.Failure.sqlite = error else {
                    return XCTFail("Expected SQLite migration error, got \(error)")
                }
            }
            XCTAssertEqual(try rawScalar(url, sql: "PRAGMA user_version"), 0)
            XCTAssertEqual(try rawScalar(url, sql: "SELECT value FROM probe_values WHERE key = 7"), 42)
        }
    }

    func testPersistenceRejectsNewerSchemaWithoutDowngrading() throws {
        try withTemporaryDatabase { url in
            try rawExecute(url, sql: "PRAGMA user_version = 2")
            XCTAssertThrowsError(try SQLiteProbeStore(fileURL: url).save(key: 7, value: 42)) { error in
                XCTAssertEqual(error as? SQLiteProbeStore.Failure, .unsupportedSchema(2))
            }
            XCTAssertEqual(try rawScalar(url, sql: "PRAGMA user_version"), 2)
            XCTAssertEqual(try rawScalar(url, sql: "SELECT count(*) FROM sqlite_master WHERE name = 'probe_values'"), 0)
        }
    }

    private func withTemporaryDatabase(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Lexvane-T002-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                XCTFail("Could not clean persistence fixture: \(error)")
            }
        }
        try body(directory.appendingPathComponent("probe.sqlite"))
    }

    private func withRawDatabase<T>(_ url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        let result = sqlite3_open(url.path, &handle)
        let database = try XCTUnwrap(handle)
        defer { sqlite3_close(database) }
        XCTAssertEqual(result, SQLITE_OK)
        return try body(database)
    }

    private func rawExecute(_ url: URL, sql: String) throws {
        try withRawDatabase(url) { database in
            XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(database)))
        }
    }

    private func rawScalar(_ url: URL, sql: String) throws -> Int64 {
        try withRawDatabase(url) { database in
            var handle: OpaquePointer?
            let result = sqlite3_prepare_v2(database, sql, -1, &handle, nil)
            defer { sqlite3_finalize(handle) }
            XCTAssertEqual(result, SQLITE_OK)
            let statement = try XCTUnwrap(handle)
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            return sqlite3_column_int64(statement, 0)
        }
    }
}

final class ReportInputTests: XCTestCase {
    @MainActor
    func testReceiptsExpireAfterNinetyDays() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var clock = Date(timeIntervalSince1970: 2_000_000_000)
        let reports = MissingReports(folder: folder, channel: "本機", now: { clock }, deliver: { _ in .result(.received) })
        reports.enqueue(["old word"], version: "v1")
        await reports.waitForIdle()
        let old = try XCTUnwrap(reports.receipts(for: "old word").first)
        clock.addTimeInterval(90 * 24 * 60 * 60 - 1)
        reports.enqueue(["new word"], version: "v1")
        await reports.waitForIdle()
        let new = try XCTUnwrap(reports.receipts(for: "new word").first)
        XCTAssertEqual(reports.receipts().map(\.id), [new.id, old.id])

        clock.addTimeInterval(1)
        XCTAssertEqual(reports.receipts().map(\.id), [new.id])
        XCTAssertEqual(reports.status("old word"), .unreported)
        let reopened = MissingReports(folder: folder, channel: "本機", now: { clock })
        XCTAssertEqual(reopened.receipts().map(\.id), [new.id])
        let data = try Data(contentsOf: folder.appending(path: "MissingReports/receipts.json"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(old.id))
    }

    @MainActor
    func testConfirmedFormsKeepOnlyReceiptMetadataForAllKinds() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let date = Date(timeIntervalSince1970: 2_000_000_000)
        let reports = MissingReports(folder: folder, channel: "本機", now: { date })
        let words = StudyWord.previewWords
        let word = words[0]
        let choice = Exercise(entry: word, mode: .choice, direction: .englishToChinese, options: Array(words.prefix(2)))
        let cases: [(ReportTarget, MissingReports.Kind, String)] = [
            (.missing(" missing word "), .missing, "missing word"),
            (.entry(word), .entry, word.word),
            (.question(choice), .question, word.word),
            (.prompt(choice), .prompt, word.word),
        ]
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:8787/v1/reports"))
        let note = "learner's private explanation"
        var expected = [MissingReports.Receipt]()
        for (target, kind, label) in cases {
            let post = try XCTUnwrap(ReportPost(target, version: "v1", issue: target.issues[0], note: note))
            let details = target.receiptDetails
            let result = await reports.send(post, to: endpoint, kind: details.kind, label: details.label, transport: Self.confirm)
            XCTAssertEqual(result, .received)
            expected.append(.init(kind: kind, label: label, id: post.id, channel: "本機", date: date))
        }
        let device = BugReportDevice(appVersion: "1", appBuild: "2", osVersion: "27.0", deviceModel: "iPhone")
        let screen = BugReportScreen.dictionary
        let photo = Data([0xff, 0xd8, 0xff, 0xe0, 0xff, 0xd9])
        let bug = try XCTUnwrap(ReportPost(bug: screen, device: device, description: note, screenshot: photo))
        let bugResult = await reports.send(bug, to: endpoint, kind: .bug, label: screen.receiptLabel, transport: Self.confirm)
        XCTAssertEqual(bugResult, .received)
        expected.append(.init(kind: .bug, label: "字典", id: bug.id, channel: "本機", date: date))

        let reopened = MissingReports(folder: folder, channel: "本機", now: { date })
        XCTAssertEqual(reopened.receipts(), expected.sorted { $0.id < $1.id })
        XCTAssertEqual(reopened.receipts(for: "MISSING WORD"), [expected[0]])
        XCTAssertEqual(reopened.status(word.word), .unreported)
        let data = try Data(contentsOf: folder.appending(path: "MissingReports/receipts.json"))
        let stored = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(stored.contains(note))
        XCTAssertFalse(stored.contains("screenshotJPEG"))
        XCTAssertFalse(stored.contains(photo.base64EncodedString()))
        let resources = try folder.appending(path: "MissingReports").resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resources.isExcludedFromBackup, true)
        try reopened.erase()
        XCTAssertTrue(MissingReports(folder: folder, channel: "本機", now: { date }).receipts().isEmpty)
    }

    private static func confirm(_ request: URLRequest) async throws -> (Data, URLResponse) {
        struct Post: Decodable { let id: String }
        let post = try JSONDecoder().decode(Post.self, from: XCTUnwrap(request.httpBody))
        let url = try XCTUnwrap(request.url)
        return (Data("{\"id\":\"\(post.id)\"}".utf8),
                try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)))
    }

    @MainActor
    func testExistingMissingReceiptRemainsAvailableWithoutInventingATimestamp() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let directory = folder.appending(path: "MissingReports")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "receipts.json")
        let legacy = """
            {"channel":"測試區","receipts":{"old word":[{"term":"old word","id":"old-id","channel":"測試區"}]},
             "pending":{},"queue":[],"attempts":[]}
            """
        try Data(legacy.utf8).write(to: file)
        let date = Date(timeIntervalSince1970: 2_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)

        let reports = MissingReports(folder: folder, channel: "正式區", now: { date })
        XCTAssertEqual(reports.status("old word"), .reported)
        let receipt = try XCTUnwrap(reports.receipts().first)
        XCTAssertEqual(receipt.id, "old-id")
        XCTAssertEqual(receipt.kind, .missing)
        XCTAssertEqual(receipt.channel, "測試區")
        XCTAssertNil(receipt.date)
    }

    @MainActor
    func testOneTapMissingReportSurvivesRelaunchAndClearsOnErase() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var requests: [ReportPost] = []
        let reports = MissingReports(folder: folder, channel: "本機", deliver: { post in
            requests.append(post)
            return .result(.received)
        })
        reports.enqueue([" new word "], version: "v1")
        XCTAssertEqual(reports.status("new word"), .queued)
        await reports.waitForIdle()
        let sent = try XCTUnwrap(requests.first)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? [String: String])
        XCTAssertEqual(fields, ["id": sent.id, "kind": "missing", "issue": "未收錄", "term": "new word", "version": "v1"])
        XCTAssertEqual(reports.status("new word"), .reported)
        XCTAssertEqual(reports.receipts(for: "new word").map(\.id), [sent.id])

        let reopened = MissingReports(folder: folder, channel: "本機", deliver: { _ in
            XCTFail("A receipt must not cause another request.")
            return .result(.failed)
        })
        XCTAssertEqual(reopened.status("NEW WORD"), .reported)
        XCTAssertEqual(reopened.receipts(), reports.receipts())
        try reopened.erase()
        XCTAssertEqual(reopened.status("new word"), .unreported)
        let afterErase = MissingReports(folder: folder, channel: "本機")
        XCTAssertEqual(afterErase.status("new word"), .unreported)
        XCTAssertEqual(afterErase.receipts(), [])
    }

    @MainActor
    func testFailedMissingReportRetriesTheIdenticalRequestAfterRelaunch() async {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var attempts: [Data] = []
        let reports = MissingReports(folder: folder, deliver: { post in
            attempts.append(post.body)
            return .result(.offline)
        })
        reports.enqueue(["Look Back"], version: "v1")
        await reports.waitForIdle()
        XCTAssertEqual(reports.status("look back"), .failed)
        XCTAssertTrue(reports.receipts().isEmpty)
        let reopened = MissingReports(folder: folder, deliver: { post in
            attempts.append(post.body)
            return .result(.received)
        })
        reopened.resume()
        await reopened.waitForIdle()
        XCTAssertEqual(attempts.count, 1)
        XCTAssertEqual(reopened.status("look back"), .failed)
        reopened.enqueue(["look back"], version: "v2")
        await reopened.waitForIdle()
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first, attempts.last)
        XCTAssertEqual(reopened.status("look back"), .reported)
    }

    @MainActor
    func testMissingReportAllSkipsReceiptsAndPacesMoreThanThirtyRequests() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        var requests: [(Date, ReportPost)] = []
        let terms = "abcdefghijklmnopqrstuvwxyz".map { "lexvane \($0)" } + "abcdefghij".map { "missing \($0)" }
        let reports = MissingReports(folder: folder, now: { clock }, wait: { clock.addTimeInterval($0) }, deliver: { post in
            requests.append((clock, post))
            return requests.count == 31 ? .rateLimited : .result(.received)
        })
        let first = try XCTUnwrap(terms.first)
        reports.enqueue([first], version: "v1")
        await reports.waitForIdle()
        reports.enqueue(terms + [first.uppercased(), "bad123"], version: "v1")
        // A second surface can offer the same words while the first batch is queued.
        reports.enqueue(terms, version: "v1")
        await reports.waitForIdle()
        let requested = try requests.map { request in
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: request.1.body) as? [String: String])
            return try XCTUnwrap(fields["term"])
        }
        var expected = terms
        expected.insert(terms[30], at: 30)
        XCTAssertEqual(requested, expected)
        let firstAttempt = try XCTUnwrap(requests.first)
        let limited = try XCTUnwrap(requests.dropFirst(30).first)
        let retried = try XCTUnwrap(requests.dropFirst(31).first)
        XCTAssertEqual(limited.1.id, retried.1.id)
        XCTAssertGreaterThan(limited.0.timeIntervalSince(firstAttempt.0), 60)
        XCTAssertGreaterThan(retried.0.timeIntervalSince(limited.0), 60)
        XCTAssertEqual(Set(reports.receipts().map(\.label)), Set(terms))
    }

    func testBugReportRequestOmitsRemovedScreenshotAndKeepsRetryIdentity() throws {
        let screen = BugReportScreen.studyQuestion(4)
        let device = BugReportDevice(appVersion: "1.2", appBuild: "32", osVersion: "27.0", deviceModel: "iPhone18,1")
        let photo = Data([0xff, 0xd8, 0xff, 0xe0, 0xff, 0xd9])
        let withPhoto = try XCTUnwrap(ReportPost(bug: screen, device: device, description: " 畫面卡住 ", screenshot: photo))
        let removed = try XCTUnwrap(ReportPost(bug: screen, device: device, description: "畫面卡住", screenshot: nil, retry: withPhoto))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: withPhoto.body) as? [String: String])
        let without = try XCTUnwrap(JSONSerialization.jsonObject(with: removed.body) as? [String: String])
        XCTAssertEqual(fields, [
            "id": withPhoto.id, "kind": "bug", "appVersion": "1.2", "appBuild": "32",
            "osVersion": "27.0", "deviceModel": "iPhone18,1", "screen": "study-question:4",
            "description": "畫面卡住", "screenshotJPEG": photo.base64EncodedString(),
        ])
        XCTAssertEqual(without, fields.merging(["id": removed.id]) { _, new in new }.filter { $0.key != "screenshotJPEG" })
        XCTAssertNotEqual(withPhoto.id, removed.id)
        XCTAssertEqual(ReportPost(bug: screen, device: device, description: "畫面卡住", screenshot: nil, retry: removed)?.id, removed.id)
    }

    func testSendMatchesWorkerReports() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "services/reports/valid-reports.json"))
        let cases = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        let words = StudyWord.previewWords
        let options = [words[1], words[0]]
        let choice = Exercise(entry: words[0], mode: .choice, direction: .englishToChinese, options: options)
        let delayed = Exercise(entry: words[0], mode: .delayed, direction: .chineseToEnglish, options: options)
        let card = Exercise(entry: words[0], mode: .card, direction: .chineseToEnglish, options: [])
        let targets: [String: ReportTarget] = [
            "entry": .entry(words[0]), "missing": .missing(" don't look-back "),
            "choiceQuestion": .question(choice), "choicePrompt": .prompt(choice),
            "delayedQuestion": .question(delayed), "delayedPrompt": .prompt(delayed), "card": .prompt(card)
        ]
        XCTAssertEqual(Set(targets.keys), Set(cases.keys))
        for (name, target) in targets {
            var expected = try XCTUnwrap(cases[name])
            let version = try XCTUnwrap(expected["version"] as? String)
            let issue = try XCTUnwrap(expected["issue"] as? String)
            let post = try XCTUnwrap(ReportPost(target, version: version, issue: issue,
                                                note: name == "missing" ? " 請核對\n" : " "))
            expected["id"] = post.id
            if ReportPost.endpoint == nil {
                XCTAssertEqual(try JSONSerialization.jsonObject(with: post.body) as? NSDictionary, expected as NSDictionary, name)
                continue
            }
            let result = await post.send { request in
                XCTAssertEqual(request.url, ReportPost.endpoint)
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                let body = try XCTUnwrap(request.httpBody, name)
                XCTAssertEqual(try JSONSerialization.jsonObject(with: body) as? NSDictionary, expected as NSDictionary, name)
                let url = try XCTUnwrap(request.url)
                return (Data("{\"id\":\"\(post.id)\"}".utf8),
                        try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)))
            }
            XCTAssertEqual(result, .received, name)
        }
    }

    func testRetryUsesSameIDOnlyForSamePayload() throws {
        func post(_ note: String, retry: ReportPost? = nil) throws -> ReportPost {
            try XCTUnwrap(ReportPost(.missing("take"), version: "v", issue: "其他", note: note, retry: retry))
        }
        let first = try post("核對")
        XCTAssertEqual(try post(" 核對 ", retry: first).body, first.body)
        XCTAssertNotEqual(try post("拼字", retry: first).id, first.id)
        XCTAssertNotEqual(try post("核對").id, first.id)
        let huge = "a" + String(repeating: "\u{301}", count: 4096)
        XCTAssertNil(ReportPost(.missing("take"), version: "v", issue: "其他", note: huge))
    }

    func testReceiptRequiresSuccessfulStatusAndMatchingID() throws {
        let post = try XCTUnwrap(ReportPost(.missing("take"), version: "v", issue: "其他", note: ""))
        let receipt = Data("{\"id\":\"\(post.id)\"}".utf8)
        XCTAssertEqual(post.result(status: 200, data: receipt), .received)
        XCTAssertEqual(post.result(status: 201, data: receipt), .received)
        XCTAssertEqual(post.result(status: 201, data: Data()), .failed)
        XCTAssertEqual(post.result(status: 200, data: Data("{\"id\":\"\(UUID())\"}".utf8)), .failed)
        for status in [202, 307, 400, 404, 405, 409, 413, 415, 429, 503] {
            XCTAssertEqual(post.result(status: status, data: receipt), .failed)
        }
        XCTAssertEqual(ReportResult(error: URLError(.notConnectedToInternet)), .offline)
        XCTAssertEqual(ReportResult(error: URLError(.timedOut)), .failed)
    }

    func testReportChannelForCurrentBuild() {
        #if DEBUG && targetEnvironment(simulator) && LEXVANE_LOCAL_REPORTS
        XCTAssertEqual(ReportPost.endpoint?.absoluteString, "http://127.0.0.1:8787/v1/reports")
        #elseif DEBUG
        XCTAssertEqual(ReportPost.endpoint?.absoluteString, "https://reports.lexvane.app/beta/v1/reports")
        #elseif LEXVANE_PRODUCTION_REPORTS
        XCTAssertEqual(ReportPost.endpoint?.absoluteString, "https://reports.lexvane.app/v1/reports")
        #else
        XCTAssertNil(ReportPost.endpoint)
        #endif
    }

    func testCambridgeSearchOnlyIncludesOneValidatedQuery() {
        XCTAssertEqual(ReportTarget.missing("  don't look-back  ").cambridgeURL?.absoluteString,
                       "https://dictionary.cambridge.org/search/english-chinese-traditional/direct/?q=don't%20look-back")
        XCTAssertNil(ReportTarget.missing("one&other=two").cambridgeURL)
    }

    func testInvalidMissingTermsProduceNoReport() {
        for term in ["borrow, abandon, clarify, look after, repair", "one;two", "one/two", "zero\n",
                     "one\ttwo", "one two three four five", "  ", "---", String(repeating: "a", count: 61)] {
            let target = ReportTarget.missing(term)
            XCTAssertNil(target.text(version: "v", issue: "未收錄", note: ""), term)
            XCTAssertNil(ReportPost(target, version: "v", issue: "未收錄", note: ""), term)
            XCTAssertNil(target.cambridgeURL, term)
        }
    }

    func testMissingAbbreviationsKeepTheirPunctuationInReports() throws {
        for term in ["B&B", "a.m.", "Wi-Fi", "Ph.D.", "U.S."] {
            let target = ReportTarget.missing(term)
            let post = try XCTUnwrap(ReportPost(target, version: "v", issue: "未收錄", note: ""), term)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: post.body) as? [String: String])
            XCTAssertEqual(body["term"], term)
            let url = try XCTUnwrap(target.cambridgeURL)
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                           [URLQueryItem(name: "q", value: term)])
        }
    }

    func testMissingAlphanumericAbbreviationsCanBeSharedWithoutPosting() throws {
        for term in ["3D", "3-D", "COVID-19"] {
            let target = ReportTarget.missing(term)
            XCTAssertEqual(target.text(version: "v", issue: "未收錄", note: ""), "lexvane｜未收錄\n缺詞：\(term)\n詞庫版本：v")
            let url = try XCTUnwrap(target.cambridgeURL)
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                           [URLQueryItem(name: "q", value: term)])
            XCTAssertNil(ReportPost(target, version: "v", issue: "未收錄", note: ""))
        }
    }

    func testNoteLimitRejectsInsteadOfTruncating() {
        let target = ReportTarget.missing("look after")
        let note = String(repeating: "字", count: 300)
        XCTAssertEqual(target.text(version: "v", issue: "未收錄", note: note),
                       "lexvane｜未收錄\n缺詞：look after\n詞庫版本：v\n備註：\(note)")
        for excess in [note + "字", String(repeating: "字", count: 100_000)] {
            XCTAssertTrue(target.text(version: "v", issue: "未收錄", note: excess) == nil)
            XCTAssertNil(ReportPost(target, version: "v", issue: "未收錄", note: excess))
        }
    }
}
