import Foundation
import Synchronization
#if !LEARNING_SIMULATION
@testable import Lexvane
#endif

/// Paired counterfactuals. Only the student is synthetic; neither scheduler sees the student's traces.
struct LearningSimulation {
    struct Direction: Equatable {
        var total = 0, checked = 0, correct = 0
        var retained: Double { Double(correct) / Double(total) }
        var accuracy: Double? { checked == 0 ? nil : Double(correct) / Double(checked) }

        mutating func record(_ result: Bool?) {
            total += 1
            if let result {
                checked += 1
                if result { correct += 1 }
            }
        }
    }

    struct Score: Equatable {
        var english = Direction(), chinese = Direction(), both = 0

        mutating func record(english: Bool?, chinese: Bool?) {
            self.english.record(english)
            self.chinese.record(chinese)
            if english != nil && chinese != nil { both += 1 }
        }
    }

    struct Check: Equatable {
        var known = 0
        let day: Int, name: String
        let missing: Int, reached: Int, evidence: Int, bothEvidence: Int, atRisk: Int
        let durationMAE: Double, fixedMAE: Double, durationBias: Double
        var score = Score(), hard = Score()
        var predictions = 0, squaredError = 0.0
        var brier: Double? { predictions == 0 ? nil : squaredError / Double(predictions) }
    }

    struct Day: Equatable {
        var retentionReason = MemoryDecision.insufficientData
        var comparedDays = 0
        let budget: Double, available: Double
        var seconds = 0.0, naturalSeconds = 0.0
        var planned = 0, completed = 0, graded = 0, reviews = 0, retries = 0
        var cards = 0, delayed = 0, guesses = 0, peeks = 0, skips = 0, exits = 0
        var fit = false, dynamic = false
        var calibrated = false
        var decisions: UInt64 = 14695981039346656037

        mutating func record(_ exercise: Exercise) {
            for part in [exercise.entry.id, exercise.mode.rawValue, exercise.direction.rawValue] + exercise.options.map(\.id) {
                for byte in part.utf8 { decisions = (decisions ^ UInt64(byte)) &* 1099511628211 }
                decisions = decisions &* 1099511628211
            }
        }
    }

    struct Result: Equatable {
        var days: [Day] = []
        var checks: [Check] = []
    }

    struct Pair: Equatable {
        var basic = Result()
        var fixed = Result(), personalized = Result()
    }

    // Exponential forgetting with direction-dependent spacing gains and incidental transfer.
    // FSRS predictions and the scheduler's choice of target never enter the response generator.
    private struct Trace {
        var last: Date?
        var forward = 0.0, reverse = 0.0

        func recall(_ direction: Exercise.Direction, at date: Date) -> Double {
            guard let last else { return 0.04 }
            let halfLife = direction == .englishToChinese ? forward : reverse
            return 0.96 * exp2(-date.timeIntervalSince(last) / (86400 * halfLife))
        }

        mutating func learn(_ direction: Exercise.Direction?, at date: Date, speed: Double) {
            let spaced = last.map { date.timeIntervalSince($0) >= 86400 } ?? true
            let gain = speed * (spaced ? 1 : 0.12)
            forward += gain * (direction == .chineseToEnglish ? 0.45 : 1.8) * sqrt(1 + forward)
            reverse += gain * (direction == .englishToChinese ? 0.35 : 1.3) * sqrt(1 + reverse)
            last = date
        }
    }

    private struct Student {
        var basic = false
        var planner = LearningPlanner(explain: false)
        var memory = MemoryModel()
        var durations = DurationModel()
        var traces: [Trace]
        var step = 0
        var seen: [String: Int] = [:]
        var retry: [String: Exercise.Direction] = [:]
        var diagnostics: Set<String> = []

        init(count: Int, fixed: Bool) {
            traces = Array(repeating: Trace(), count: count)
            planner.fixedTarget = fixed
            memory.simulation = fixed
        }
    }

    private let seed: UInt64
    private let days: Int, minutes: Int
    private let interrupted: Bool
    private let ability: Double
    private let responseTime: Double
    private let mixedCosts: Bool
    private let catalog: Catalog
    private let plan: DailyPlan
    private let policy = PracticePolicy(choiceCount: 4, choiceDelaySeconds: 3)
    private let horizons: [Int]
    private let exams: [StudyExam]
    private let scope: [ExamItem]

    init(seed: UInt64, days: Int, count: Int, minutes: Int, interrupted: Bool = false,
         ability: Double? = nil, responseTime: Double = 1, examCount: Int? = nil, mixedCosts: Bool = false) {
        self.ability = ability ?? (interrupted ? 0.72 : 1.2)
        self.responseTime = responseTime
        self.mixedCosts = mixedCosts
        self.seed = seed
        self.days = days
        self.minutes = minutes
        self.interrupted = interrupted
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        plan = DailyPlan(calendar: calendar)
        let words = (0..<count).map { i in
            StudyWord(id: String(i), word: "term\(i)", aliases: [], partOfSpeech: i == 0 ? "v" : "n",
                      meaning: "詞義\(i)", example: "", translation: "")
        }
        catalog = Catalog(words: words, version: "synthetic-1")
        let items = words.map { ExamItem(term: $0.word, wordID: $0.id) }
        let missing = interrupted ? [ExamItem(term: "unlisted", wordID: nil)] : []
        scope = items + missing
        horizons = [30, 90, 180].filter { $0 < days } + [days]
        let early = days >= 30 ? [1, 7] : [1]
        let deadlines = Array(Set(early + horizons)).sorted()
        exams = deadlines.suffix(examCount ?? (interrupted ? deadlines.count : 0)).enumerated().map { index, day in
            let subset = index.isMultiple(of: 2) ? items.prefix(count * 3 / 4) : items.suffix(count * 3 / 4)
            return StudyExam(id: Self.identifier(index), name: "exam\(day)", deadline: Self.midnight(day),
                             timeZoneID: "GMT", items: Array(subset) + missing)
        }
    }

    private static func midnight(_ day: Int) -> Date {
        Date(timeIntervalSince1970: 1_735_689_600 + Double(day) * 86400)
    }

    private static func identifier(_ number: Int) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(number >> 24),
                    UInt8(truncatingIfNeeded: number >> 16), UInt8(truncatingIfNeeded: number >> 8),
                    UInt8(truncatingIfNeeded: number)))
    }

    // Key SplitMix64 by calendar day, item and event so reordering a queue doesn't shift every later draw.
    private func draw(_ day: Int, _ item: Int, _ event: Int) -> Double {
        let key = (UInt64(day) << 40) | (UInt64(item) << 8) | UInt64(event)
        var x = seed &+ (key &* 0x9e3779b97f4a7c15)
        x = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9
        x = (x ^ (x >> 27)) &* 0x94d049bb133111eb
        return Double((x ^ (x >> 31)) >> 11) * 0x1.0p-53
    }

    private func hard(_ i: Int) -> Bool { i % 4 == 1 }

    private func speed(_ i: Int) -> Double {
        ability * (hard(i) ? 0.45 : 1) * (0.75 + draw(0, i, 1) / 2)
    }

    func run(includeBasic: Bool = false, history: (inout MemoryModel, Date) -> Void = { _, _ in }) -> Pair {
        var fixed = Student(count: catalog.words.count, fixed: true)
        var personalized = Student(count: catalog.words.count, fixed: false)
        let start = Self.midnight(0).addingTimeInterval(18 * 3600)
        history(&fixed.memory, start)
        history(&personalized.memory, start)
        let candidates = Exercise.Candidates(catalog: catalog, enrolled: Set(catalog.words.map(\.id)),
                                             exams: exams, memory: personalized.memory, at: start)
        fixed.planner.candidates = candidates
        personalized.planner.candidates = candidates
        var basic = fixed
        basic.basic = true
        var result = Pair()
        for day in 0..<days {
            let beforeFixed = fixed, beforePersonalized = personalized
            var a = practice(day, student: &fixed)
            var b = practice(day, student: &personalized)
            // Replay only the longer day to the same actual second. The uncensored finish
            // measures overrun independently. No action after the common exit can affect tomorrow.
            let beforeBasic = basic
            var c = includeBasic ? practice(day, student: &basic) : a
            let end = min(a.seconds, b.seconds, c.seconds)
            if includeBasic {
                let natural = c
                if c.seconds > end {
                    basic = beforeBasic
                    c = practice(day, student: &basic, until: end)
                }
                c.naturalSeconds = natural.seconds
                c.exits = natural.exits
                result.basic.days.append(c)
            }
            let naturalA = a, naturalB = b
            if a.seconds > end {
                fixed = beforeFixed
                a = practice(day, student: &fixed, until: end)
            }
            if b.seconds > end {
                personalized = beforePersonalized
                b = practice(day, student: &personalized, until: end)
            }
            a.naturalSeconds = naturalA.seconds
            b.naturalSeconds = naturalB.seconds
            a.exits = naturalA.exits
            b.exits = naturalB.exits
            result.fixed.days.append(a)
            result.personalized.days.append(b)
            let tomorrow = Self.midnight(day + 1)
            var checks = exams.filter { $0.deadline == tomorrow }
            if horizons.contains(day + 1) {
                checks.append(StudyExam(id: Self.identifier(day + 100), name: "after7d",
                                        deadline: tomorrow.addingTimeInterval(7 * 86400), timeZoneID: "GMT", items: scope))
            }
            for check in checks {
                if includeBasic { result.basic.checks.append(assess(check, day: day + 1, student: basic)) }
                result.fixed.checks.append(assess(check, day: day + 1, student: fixed))
                result.personalized.checks.append(assess(check, day: day + 1, student: personalized))
            }
        }
        return result
    }

    // Same cost model and exercises, independent ordering. Unverified directions are due the next day.
    static func basicOrder(_ ids: [String], memory: MemoryModel, at date: Date) -> [String] {
        var due: [(String, Date)] = [], fresh: [String] = [], later: [(String, Date)] = []
        for id in ids {
            let forward = memory.status(id, direction: .englishToChinese, at: date)
            guard let exposure = forward.lastExposure else { fresh.append(id); continue }
            let reverse = memory.status(id, direction: .chineseToEnglish, at: date)
            let next = exposure.addingTimeInterval(86400)
            let deadline = min(forward.due ?? next, reverse.due ?? next)
            if deadline <= date { due.append((id, deadline)) } else { later.append((id, deadline)) }
        }
        return due.sorted { $0.1 < $1.1 }.map(\.0) + fresh + later.sorted { $0.1 < $1.1 }.map(\.0)
    }

    private func practice(_ day: Int, student: inout Student, until: Double = .infinity) -> Day {
        let start = Self.midnight(day).addingTimeInterval(18 * 3600)
        let studyDay = plan.day(containing: start)
        let normal = Double(minutes * 60)
        // Rotate missed days and the one-day override within each week.
        let weekday = day % 7
        let slot = weekday == 0 ? 0 : 1 + (weekday - 1 + Int(draw(day / 7, 0, 2) * 6)) % 6
        let budget = interrupted && slot == 3 ? normal / 2 : normal
        let partial = interrupted && (slot == 0 || slot == 4)
        let available = partial ? (slot == 0 ? normal / 4 : normal / 2) : budget
        var result = Day(budget: budget, available: available)
        let outside = Int(draw(day, 0, 3) * Double(catalog.words.count))
        student.traces[outside].learn(nil, at: studyDay, speed: speed(outside))
        if interrupted && (slot == 1 || slot == 2) { return result }
        let stop = partial ? min(until, available) : until

        func predict(_ question: Exercise, first: Bool) -> DurationEstimate {
            student.durations.predict(question, first: first, detail: .standard, delay: policy.choiceDelaySeconds,
                                      feedbackMS: policy.correctFeedbackMilliseconds)
        }
        func exercise(_ entry: StudyWord, _ step: Int, _ at: Date) -> Exercise {
            if let retry = student.retry[entry.id] {
                return Exercise(entry: entry, mode: .card, direction: retry, options: [])
            }
            return student.planner.exercise(entry: entry, catalog: catalog, step: step, policy: policy,
                                            paused: [], memory: student.memory, at: at,
                                            diagnostic: student.diagnostics.contains(entry.id))
        }
        var deadlines: [String: Int] = [:]
        for exam in exams where exam.isActive(at: start) {
            let left = Int(ceil(exam.deadline.timeIntervalSince(start) / 86400))
            for id in exam.items.compactMap(\.wordID) where deadlines[id] == nil { deadlines[id] = left }
        }
        let costs = PlanningCosts(words: catalog.words, minimum: 0) {
            [planner = student.planner, memory = student.memory, durations = student.durations,
             retry = student.retry, diagnostics = student.diagnostics, step = student.step, seen = student.seen] index, word in
            if let direction = retry[word.id] {
                let question = Exercise(entry: word, mode: .card, direction: direction, options: [])
                return durations.predict(question, first: seen[word.id] == nil, detail: .standard,
                    delay: policy.choiceDelaySeconds, feedbackMS: policy.correctFeedbackMilliseconds).seconds
            }
            return planner.estimatedSeconds(entry: word, catalog: catalog, step: step + index, policy: policy,
                paused: [], memory: memory, at: start, diagnostic: diagnostics.contains(word.id),
                durations: durations, first: seen[word.id] == nil, cardDetail: .standard)
        }
        let seen = student.seen.mapValues { student.step - $0 }
        let decisions = student.basic ? [] : student.planner.decisions(words: catalog.words, memory: student.memory, exams: exams,
                                                  diagnostics: student.diagnostics, seen: seen,
                                                  at: start, budget: result.budget, estimates: costs)
        let load = decisions.first?.load ?? 0
        let personalized = !student.planner.fixedTarget
        if personalized {
            let comparison = RetentionPlan.make(words: catalog.words, memory: student.memory, exams: exams,
                                                diagnostics: student.diagnostics, seen: seen,
                                                at: start, budget: result.budget, estimates: costs)
            student.memory.beginComparison(comparison, day: studyDay)
        }
        var order = student.basic ? Self.basicOrder(catalog.words.map(\.id), memory: student.memory, at: start) : decisions.map(\.id)
        if !student.retry.isEmpty {
            let pending = catalog.words.map(\.id).filter { student.retry[$0] != nil }
            order = pending + order.filter { student.retry[$0] == nil }
        }
        // Freeze the planned mix in queue order. The actual mix can change on skips and retries.
        var remaining = result.budget
        for id in order {
            let question = exercise(catalog.words[Int(id)!], student.step + result.planned, start)
            let cost = predict(question, first: student.seen[id] == nil).seconds
            guard plan.canBegin(remainingSeconds: remaining, estimatedSeconds: cost) else { break }
            result.planned += 1
            remaining -= cost
        }
        var index = 0
        while index < order.count && result.completed < result.planned && result.seconds < stop {
            let id = order[index]
            let i = Int(id)!
            let first = student.seen[id] == nil
            let retry = student.retry[id]
            let now = start.addingTimeInterval(result.seconds)
            let question = exercise(catalog.words[i], student.step, now)
            let estimate = predict(question, first: first)
            guard plan.canBegin(remainingSeconds: result.budget - result.seconds, estimatedSeconds: estimate.seconds) else { break }
            index += 1
            student.step += 1
            result.record(question)
            let card = question.mode == .card
            let delayed = question.mode == .delayed
            // Assume a 30% chance of revealing at one second, with no direct effect on recall.
            let manual = delayed && draw(day, i, 4) < 0.3
            let wait = delayed ? (manual ? 1.0 : Double(policy.choiceDelaySeconds)) : 0
            let known = draw(day, i, 5) < student.traces[i].recall(question.direction, at: now)
            // Persistent item-to-item reading time, independent of memory difficulty.
            let reading = mixedCosts ? (draw(0, i, 33) < 0.25 ? 2.5 : 0.5) : 1
            let pace = reading * responseTime * (hard(i) ? 1.3 : 1) * (0.55 + draw(day, i, retry == nil ? 6 : 7))
            let work = pace * (card ? 3.0 : (known ? 5 : 9))
            let submitted = result.seconds + wait + work
            let behavior = draw(day, i, 8)
            let struggling = !card && !known
            if submitted > stop || (interrupted && struggling && hard(i) && behavior < 0.025) {
                result.seconds = min(submitted, stop)
                result.exits += 1
                break
            }
            if struggling && behavior < 0.065 {
                result.seconds = submitted
                result.skips += 1
                continue
            }
            let peek = struggling && behavior < 0.16
            let correct = known || peek || draw(day, i, 9) < 1 / Double(policy.choiceCount)
            let at = start.addingTimeInterval(submitted)
            if !first { result.reviews += 1 }
            if retry == nil { student.seen[id] = student.step } else { result.retries += 1 }
            if card {
                student.memory.practice(id, at: at)
                result.cards += 1
            } else {
                let before = student.memory.status(id, direction: question.direction, at: at)
                student.memory.review(id, direction: question.direction, correct: correct, at: at,
                                      day: studyDay, eligible: !peek, seconds: wait + work,
                                      daysLeft: deadlines[id], budget: result.budget, presentedAt: now,
                                      scopeCount: scope.count, load: load, choices: student.basic ? 0 : question.options.count)
                if peek {
                    student.diagnostics.insert(id)
                    result.peeks += 1
                } else {
                    student.diagnostics.remove(id)
                    if !known { result.guesses += 1 }
                    let after = student.memory.status(id, direction: question.direction, at: at)
                    if before.lastReview != after.lastReview { result.graded += 1 }
                }
                if delayed { result.delayed += 1 }
            }
            student.traces[i].learn(card || peek ? nil : question.direction, at: at, speed: speed(i))
            let feedback = correct ? Double(policy.correctFeedbackMilliseconds) / 1000 : 6 * pace
            let tail = card ? (first ? 10 : 4) * pace : feedback
            if submitted + tail > stop {
                // Already submitted: keep the exposure/grade, but don't fit a censored duration.
                result.seconds = stop
                result.exits += 1
                break
            }
            result.seconds = submitted + tail
            result.completed += 1
            let uuid = Self.identifier(student.step)
            func slice(_ phase: StudyPhase, _ seconds: Double) -> TimeSlice {
                TimeSlice(id: uuid, day: studyDay, phase: phase, seconds: seconds, uncertain: false)
            }
            var slices = delayed ? [slice(.waiting, wait)] : []
            slices.append(slice(card ? .recall : .choosing, work))
            slices.append(slice(card ? .reading : (correct ? .feedback : .correction), tail))
            student.durations.observe(estimate, slices: slices, manual: manual, correct: card || peek ? nil : correct)
            if personalized {
                student.memory.finishActivity(id, direction: question.direction, at: start.addingTimeInterval(result.seconds),
                                              day: studyDay, seconds: wait + work + tail)
            }
            if card {
                student.retry[id] = nil
                if !known && draw(day, i, retry == nil ? 10 : 11) < 0.45 {
                    student.retry[id] = question.direction
                    let gap = policy.retryGapWords
                    if retry == nil, index + gap <= order.count {
                        order.insert(id, at: index + gap)
                    }
                }
            }
        }
        result.fit = student.memory.snapshot.fit.reason == .adopted
        result.dynamic = student.memory.snapshot.retention.reason == .adopted
        result.calibrated = student.memory.calibrationOffset(at: start) != 0
        result.retentionReason = student.memory.snapshot.retention.reason
        result.comparedDays = student.memory.snapshot.retention.days
        return result
    }

    private func assess(_ check: StudyExam, day: Int, student: Student) -> Check {
        let progress = check.progress(memory: student.memory, at: check.deadline)
        let errors = student.durations.errors
        var result = Check(day: day, name: check.name, missing: progress.missing.count, reached: progress.reached,
                           evidence: progress.english.checked + progress.chinese.checked - progress.both,
                           bothEvidence: progress.both, atRisk: progress.atRisk.count,
                           durationMAE: errors.mae, fixedMAE: errors.fixedMAE, durationBias: errors.bias)
        for item in check.items {
            guard let id = item.wordID else {
                result.score.record(english: nil, chinese: nil)
                continue
            }
            let i = Int(id)!
            // Independent branches: neither held-out answer teaches the other direction or future sessions.
            func probe(_ direction: Exercise.Direction, event: Int) -> Bool? {
                let status = student.memory.status(id, direction: direction, at: check.deadline)
                guard status.lastReview != nil, let exposure = status.lastExposure, let last = student.traces[i].last,
                      check.deadline.timeIntervalSince(max(exposure, last)) >= 86400 else { return nil }
                let recall = student.traces[i].recall(direction, at: check.deadline)
                if draw(day, i, event) < (1 - recall) * 0.1 { return nil }
                let known = draw(day, i, event + 1) < recall
                if known { result.known += 1 }
                let correct = known || draw(day, i, event + 2) < 1 / Double(policy.choiceCount)
                if let p = status.probability {
                    result.predictions += 1
                    let prediction = p + (1 - p) / Double(policy.choiceCount)
                    result.squaredError += pow(prediction - (correct ? 1 : 0), 2)
                }
                return correct
            }
            let english = probe(.englishToChinese, event: 20)
            let chinese = probe(.chineseToEnglish, event: 23)
            result.score.record(english: english, chinese: chinese)
            if hard(i) { result.hard.record(english: english, chinese: chinese) }
        }
        return result
    }
}

extension LearningSimulation {
    private static func number(_ value: Double?) -> String {
        value.map { String(format: "%.4f", $0) } ?? "NA"
    }

    private static func describe(_ direction: Direction) -> String {
        "\(direction.correct)/\(direction.total)=\(number(direction.retained)),checked:\(direction.checked),accuracy:\(number(direction.accuracy))"
    }

    private static func report(_ label: String, _ result: Result) {
        for check in result.checks {
            let days = result.days.prefix(check.day)
            let active = days.filter { $0.seconds > 0 }
            let overtime = active.map { $0.naturalSeconds - $0.budget }.filter { $0 > 0 }.sorted()
            let p95 = overtime.isEmpty ? 0 : overtime[Int(ceil(Double(overtime.count) * 0.95)) - 1]
            let hash = days.reduce(UInt64(0)) { $0 &* 1099511628211 ^ $1.decisions }
            func sum(_ field: KeyPath<Day, Int>) -> Int { days.reduce(0) { $0 + $1[keyPath: field] } }
            let seconds = days.reduce(0.0) { $0 + $1.seconds }
            let total = check.score.english.total
            print("day=\(check.day) check=\(check.name) arm=\(label) schedule=\(String(hash, radix: 16))",
                  "seconds=\(number(seconds)) active=\(active.count) planned=\(sum(\.planned)) completed=\(sum(\.completed))",
                  "reviews=\(sum(\.reviews)) retries=\(sum(\.retries)) graded=\(sum(\.graded))",
                  "cards=\(sum(\.cards)) delayedChoice=\(sum(\.delayed)) guesses=\(sum(\.guesses))",
                  "peeks=\(sum(\.peeks)) skips=\(sum(\.skips)) exits=\(sum(\.exits)) matchedCuts=\(active.filter { $0.naturalSeconds > $0.seconds }.count)",
                  "fitDays=\(active.filter(\.fit).count) dynamicDays=\(active.filter(\.dynamic).count)",
                  "calibrationDays=\(active.filter(\.calibrated).count)")
            print("  known=\(check.known)/\(2 * total) missing=\(check.missing) unseen=\(total - check.reached - check.missing) reached=\(check.reached)",
                  "delayedEvidence=\(check.evidence) bothEvidence=\(check.bothEvidence) atRisk=\(check.atRisk)",
                  "enToZh=\(describe(check.score.english)) zhToEn=\(describe(check.score.chinese)) both=\(check.score.both)/\(total)")
            print("  hardEnToZh=\(describe(check.hard.english)) hardZhToEn=\(describe(check.hard.chinese))",
                  "hardBoth=\(check.hard.both)/\(check.hard.english.total)",
                  "brier=\(number(check.brier)) n=\(check.predictions)",
                  "durationMAE=\(number(check.durationMAE)) fixedMAE=\(number(check.fixedMAE))",
                  "bias(predicted-actual)=\(number(check.durationBias)) overrunDays=\(overtime.count)/\(active.count)",
                  "overrunP95=\(number(p95)) overrunMax=\(number(overtime.last ?? 0))")
        }
        let groups = Dictionary(grouping: result.days.filter { $0.seconds > 0 }, by: \.available)
        for limit in groups.keys.sorted() {
            let days = groups[limit]!
            print("arm=\(label) availableMinutes=\(number(limit / 60)) active=\(days.count)",
                  "seconds=\(number(days.reduce(0) { $0 + $1.seconds })) graded=\(days.reduce(0) { $0 + $1.graded })",
                  "reviews=\(days.reduce(0) { $0 + $1.reviews }) completed=\(days.reduce(0) { $0 + $1.completed })")
        }
    }

    private enum Failure: Error {
        case unequalTime(Int)
        case invalidProgress(String, Int)
        case lostCoverage(Int)
    }

    static func runLong(seeds: [UInt64] = [7855, 734, 123]) throws {
        print("Synthetic engineering checks, policy 1.12.1, fixed 3-second delayed-choice baseline. No estimate of human outcomes.",
              "Each day includes outside study of one item. Exam probes occur at midnight; after7d is a read-only delayed probe.",
              "Overrun is measured before matching actual seconds. Fixed = default FSRS + 0.90; both learn durations.")
        let profiles: [(Int, Int, Bool, Double, Double, Int, Bool)] = [
            (960, 15, false, 1.2, 1, 0, false), (960, 20, true, 0.72, 1, 6, false),
            (360, 5, false, 0.72, 1.3, 1, false), (360, 5, true, 1.2, 0.8, 3, false),
            (960, 15, false, 1.2, 1, 0, true)
        ]
        // Independent students can run concurrently. Keep output and failures
        // in input order and bound the number of retained yearly histories.
        let width = max(profiles.count, ProcessInfo.processInfo.activeProcessorCount * 2)
        for first in stride(from: 0, to: seeds.count * profiles.count, by: width) {
          let size = min(width, seeds.count * profiles.count - first)
          let results = Mutex(Array<Pair?>(repeating: nil, count: size))
          let scenarios = (first..<(first + size)).map { i in
              let (count, minutes, interrupted, ability, pace, exams, mixed) = profiles[i % profiles.count]
              return LearningSimulation(seed: seeds[i / profiles.count], days: 365, count: count, minutes: minutes,
                  interrupted: interrupted, ability: ability, responseTime: pace, examCount: exams, mixedCosts: mixed)
          }
          DispatchQueue.concurrentPerform(iterations: size) { i in
              let pair = scenarios[i].run(includeBasic: true)
              results.withLock { $0[i] = pair }
          }
          for i in 0..<size {
            let scenario = scenarios[i]
            let seed = scenario.seed
            let (count, minutes, interrupted, ability, pace, exams, mixed) = profiles[(first + i) % profiles.count]
            print("seed=\(seed) count=\(count) normalMinutes=\(minutes) interrupted=\(interrupted) ability=\(ability) pace=\(pace) exams=\(exams) mixed=\(mixed)")
            let pair = results.withLock { $0[i]! }
            report("basic", pair.basic)
            report("fixed", pair.fixed)
            report("personalized", pair.personalized)
            let days = pair.personalized.days.filter { $0.seconds > 0 }
            let reasons = Dictionary(grouping: days, by: { $0.retentionReason.rawValue })
            print("retention", reasons.keys.sorted().map { "\($0)=\(reasons[$0]!.count)" }, "maxComparedDays=\(days.map(\.comparedDays).max() ?? 0)")
            for (i, daily) in zip(pair.fixed.days, pair.personalized.days).enumerated() {
                guard daily.0.seconds == daily.1.seconds,
                      daily.0.seconds == pair.basic.days[i].seconds,
                      daily.0.seconds == min(daily.0.naturalSeconds, daily.1.naturalSeconds, pair.basic.days[i].naturalSeconds) else {
                    throw Failure.unequalTime(i + 1)
                }
            }
            for (index, a) in pair.fixed.checks.enumerated() {
                let b = pair.personalized.checks[index]
                print("delta(personalized-fixed) day=\(a.day) check=\(a.name)",
                      "enToZh=\(number(b.score.english.retained - a.score.english.retained))",
                      "zhToEn=\(number(b.score.chinese.retained - a.score.chinese.retained))",
                      "reached=\(b.reached - a.reached) evidence=\(b.evidence - a.evidence)",
                      "both=\(b.score.both - a.score.both) hardBoth=\(b.hard.both - a.hard.both) atRisk=\(b.atRisk - a.atRisk)")
                let count = scenario.exams.first { $0.name == a.name }?.items.count ?? scenario.scope.count
                // A due-first queue can legitimately miss an entire late enrollment block.
                let basic = pair.basic.checks[index]
                guard basic.score.english.total == count, basic.score.chinese.total == count,
                      basic.reached + basic.missing <= count, basic.evidence <= basic.reached else {
                    throw Failure.invalidProgress(basic.name, basic.day)
                }
                for check in [a, b] {
                    guard check.score.english.total == count, check.score.chinese.total == count,
                          check.reached + check.missing <= count, check.evidence <= check.reached,
                          check.day < 30 || (check.score.english.correct > 0 && check.score.chinese.correct > 0
                            && check.hard.both > 0 && check.predictions > 0) else {
                        throw Failure.invalidProgress(check.name, check.day)
                    }
                }
                // Flag gross starvation relative to the paired baseline, never demand a synthetic win.
                if a.day >= 30 && (b.reached * 4 < a.reached * 3 || b.evidence * 4 < a.evidence * 3
                    || b.hard.both * 4 < a.hard.both * 3 || b.score.both * 4 < a.score.both * 3) {
                    throw Failure.lostCoverage(a.day)
                }
            }
          }
        }
    }
}
