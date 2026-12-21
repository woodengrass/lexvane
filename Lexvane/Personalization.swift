import Foundation

struct MemorySnapshot: Codable, Equatable, Sendable {
    static let validationHorizon: TimeInterval = 90 * 86400
    var modelVersion = "FSRS-6/fsrs-rs-6.6.2"
    var mappingVersion = "recognition-2"
    var policyVersion = "local-fit-2/retention-5"
    var calibration: ChoiceCalibration.Result?
    let parameters: [Double]
    let fit: MemoryFit.Comparison
    let retention: DynamicRetention.Comparison
}

// Estimate systematic recall error separately from validation of a new queue.
struct ChoiceCalibration: Codable, Sendable {
    struct Result: Codable, Equatable, Sendable {
        let adjustment: Double
        let expires: Date
    }

    private var start: Date?
    private var frozen: Date?
    private var ids = Set<String>()
    private var count = 0
    private var sum = 0.0
    private var squares = 0.0
    private var offset = 0.0
    private(set) var accepted: Result?

    func result(at date: Date) -> Result? {
        guard let accepted, date <= accepted.expires else { return nil }
        return accepted
    }

    mutating func observe(id: String, day: Date, predicted: Double, chance: Double, correct: Bool) {
        if let start, day.timeIntervalSince(start) > MemorySnapshot.validationHorizon { self = Self() }
        if let frozen, day <= frozen { return }
        if start == nil { start = day }
        guard ids.insert(id).inserted else { return }
        let actual = correct ? 1.0 : 0.0
        let expected = predicted + (1 - predicted) * chance
        count += 1
        if frozen == nil {
            sum += (expected - actual) / (1 - chance)
            guard count >= 64, day != start else { return }
            offset = min(0.006, max(-0.006, sum / Double(count)))
            frozen = day
            ids.removeAll(keepingCapacity: true)
            count = 0
            sum = 0
            return
        }
        let adjusted = min(1, max(0, predicted - offset))
        let error = adjusted + (1 - adjusted) * chance - actual
        let gain = (expected - actual) * (expected - actual) - error * error
        sum += gain
        squares += gain * gain
        guard count >= 64 else { return }
        let n = Double(count), mean = sum / n
        let standardError = sqrt(max(0, squares / n - mean * mean) / (n - 1))
        let adjustment = offset
        self = Self()
        if mean > 0.00005 + 1.645 * standardError {
            accepted = Result(adjustment: adjustment, expires: day.addingTimeInterval(MemorySnapshot.validationHorizon))
        }
    }
}

enum MemoryDecision: String, Codable, Sendable {
    case insufficientData, awaitingValidation, noGain, unstable, adopted
}

struct ScheduleChange: Codable, Equatable, Sendable {
    private var count = 0
    private var total = 0.0
    private(set) var maximum = 0.0
    var mean: Double { count == 0 ? 0 : total / (1e9 * Double(count)) }
    var stable: Bool { count > 0 && mean <= 0.1 && maximum <= 0.2 }

    mutating func add(old: Double, proposed: Double) {
        let change = abs(proposed - old) / old
        // Integer billionths keep the sum independent of dictionary iteration order.
        total += (change * 1e9).rounded()
        maximum = max(maximum, change)
        count += 1
    }

    mutating func include(_ other: ScheduleChange) {
        total += other.total
        count += other.count
        maximum = max(maximum, other.maximum)
    }
}

struct MemoryFit: Codable, Sendable {
    struct Comparison: Codable, Equatable, Sendable {
        var reason = MemoryDecision.insufficientData
        var candidate = 0
        var frozenAt: Date?
        var validUntil: Date?
        var trainingCount = 0
        var validationCount = 0
        var baselineError = 0.0
        var candidateError = 0.0
        var change = ScheduleChange()
    }

    private(set) var active = 0
    private(set) var summary = Comparison()
    private(set) var pendingDecision: Int?
    private var trial = Comparison()
    private var losses = Array(repeating: 0.0, count: FSRS6.models.count)
    private var ids = Set<String>()
    private var firstDay: Date?
    private var frozenDay: Date?
    private var gainSquares = 0.0

    func model(at: Date) -> Int {
        if let until = summary.validUntil, at > until { return 0 }
        return active
    }

    mutating func expire(at: Date) {
        if let until = summary.validUntil, at > until { self = MemoryFit() }
    }

    // Every candidate carries its own FSRS history. Only training-window
    // predictions choose the weights; the next window is used exactly once.
    mutating func observe(id: String, at: Date, day: Date, predictions: [Double], correct: Bool) {
        if let frozenDay, day <= frozenDay { return }
        if let frozenAt = trial.frozenAt, at <= frozenAt { return }
        ids.insert(id)
        if firstDay == nil { firstDay = day }
        func loss(_ index: Int) -> Double {
            let error = predictions[index] - (correct ? 1 : 0)
            return error * error
        }
        if frozenDay == nil {
            trial.trainingCount += 1
            for index in losses.indices { losses[index] += loss(index) }
            guard trial.trainingCount >= 64, ids.count >= 8, day != firstDay else { return }
            trial.candidate = losses.indices.min { losses[$0] < losses[$1] }!
            frozenDay = day
            trial.frozenAt = at
            trial.validUntil = at.addingTimeInterval(MemorySnapshot.validationHorizon)
            trial.reason = .awaitingValidation
            firstDay = nil
            ids.removeAll(keepingCapacity: true)
        } else {
            let baseline = loss(0), candidate = loss(trial.candidate)
            trial.validationCount += 1
            let n = Double(trial.validationCount)
            trial.baselineError += (baseline - trial.baselineError) / n
            trial.candidateError += (candidate - trial.candidateError) / n
            gainSquares += (baseline - candidate) * (baseline - candidate)
            if n >= 32, ids.count >= 8, day != firstDay {
                trial.validUntil = at.addingTimeInterval(MemorySnapshot.validationHorizon)
                pendingDecision = trial.candidate
            }
        }
        if active == 0 { summary = trial }
    }

    mutating func decide(_ change: ScheduleChange) {
        let n = Double(trial.validationCount)
        let gain = trial.baselineError - trial.candidateError
        let standardError = sqrt(max(0, gainSquares / n - gain * gain) / (n - 1))
        trial.change = change
        if gain <= 0.00005 + 1.645 * standardError {
            trial.reason = .noGain
        } else {
            trial.reason = change.stable ? .adopted : .unstable
        }
        let result = trial
        self = MemoryFit()
        summary = result
        active = result.reason == .adopted ? result.candidate : 0
    }
}

struct RetentionPlan: Codable, Sendable {
    let at: Date
    let budget: Double
    private(set) var fixed: [String] = []
    private(set) var candidate: [String] = []
    private(set) var scopeCount = 0
    private(set) var load = 0.0
    fileprivate var calibrated: Bool?
    fileprivate var change = ScheduleChange()
    fileprivate var ratios: [String: Ratios] = [:]

    fileprivate struct Ratios: Codable, Sendable {
        let forward: Double
        let reverse: Double
    }

    static func make(words: [StudyWord], memory: MemoryModel, exams: [StudyExam], diagnostics: Set<String>,
                     seen: [String: Int], at date: Date, budget: Double, costs: [String: Double]) -> RetentionPlan {
        make(words: words, memory: memory, exams: exams, diagnostics: diagnostics, seen: seen, at: date,
             budget: budget, estimates: PlanningCosts(costs, budget: budget, count: words.count))
    }

    static func make(words: [StudyWord], memory: MemoryModel, exams: [StudyExam], diagnostics: Set<String>,
                     seen: [String: Int], at date: Date, budget: Double, estimates: PlanningCosts) -> RetentionPlan {
        var result = RetentionPlan(at: date, budget: budget)
        guard budget > 0, !words.isEmpty, memory.hasReviews else { return result }
        func order(fixed: Bool) -> ([String], Double) {
            var planner = LearningPlanner()
            planner.fixedTarget = fixed
            planner.candidateTarget = !fixed
            let decisions = planner.decisions(words: words, memory: memory, exams: exams, diagnostics: diagnostics,
                                              seen: seen, at: date, budget: budget, estimates: estimates)
            var remaining = budget
            let prefix = decisions.prefix { decision in
                remaining -= estimates.cost(decision.id)
                return remaining >= 0
            }
            return (prefix.map(\.id), decisions.first?.load ?? 0)
        }
        result.fixed = order(fixed: true).0
        (result.candidate, result.load) = order(fixed: false)

        var deadlines: [String: Int] = [:]
        let ids = Set(words.map(\.id))
        var missing = Set<String>()
        for exam in exams where exam.deadline > date {
            let days = Int(ceil(exam.deadline.timeIntervalSince(date) / 86400))
            for item in exam.items {
                if let id = item.wordID, ids.contains(id) {
                    deadlines[id] = min(days, deadlines[id] ?? days)
                } else {
                    missing.insert(item.term.trimmingCharacters(in: .whitespacesAndNewlines)
                        .precomposedStringWithCanonicalMapping.lowercased())
                }
            }
        }
        result.scopeCount = ids.count + missing.count
        result.calibrated = memory.canCompareBoundedTargets
        let scheduled = Set(result.fixed).union(result.candidate)
        for id in ids {
            func ratio(_ direction: Exercise.Direction) -> Double {
                let status = memory.status(id, direction: direction, at: date)
                guard let p = status.probability else { return 1 }
                let target = DynamicRetention.proposal(probability: p, successes: status.delayedSuccesses,
                                                       daysLeft: deadlines[id], load: result.load,
                                                       calibrated: result.calibrated == true)
                let ratio = FSRS6.baseline.interval(stability: 1, target: target)!
                result.change.add(old: 1, proposed: ratio)
                return ratio
            }
            let ratios = Ratios(forward: ratio(.englishToChinese), reverse: ratio(.chineseToEnglish))
            if scheduled.contains(id) { result.ratios[id] = ratios }
        }
        return result
    }
}

struct DynamicRetention: Codable, Sendable {
    // A winning plan must be deployable for every direction. Keep the raw
    // interval changes in the comparison so a rejected policy is auditable.
    private static let maximumIntervalChange = 0.1

    struct Metrics: Codable, Equatable, Sendable {
        var seconds = 0.0
        var englishCovered = 0
        var englishCorrect = 0
        var chineseCovered = 0
        var chineseCorrect = 0
        var covered: Int { englishCovered + chineseCovered }
        var correct: Int { englishCorrect + chineseCorrect }
        var dailyLoad = 0.0

        mutating func record(_ direction: Exercise.Direction, correct: Bool) {
            if direction == .englishToChinese {
                englishCovered += 1
                if correct { englishCorrect += 1 }
            } else {
                chineseCovered += 1
                if correct { chineseCorrect += 1 }
            }
        }

        mutating func include(_ other: Metrics) {
            seconds += other.seconds
            englishCovered += other.englishCovered
            englishCorrect += other.englishCorrect
            chineseCovered += other.chineseCovered
            chineseCorrect += other.chineseCorrect
            dailyLoad += other.dailyLoad
        }
    }

    struct Comparison: Codable, Equatable, Sendable {
        var reason = MemoryDecision.insufficientData
        var validUntil: Date?
        var scope = 0
        var days = 0
        var load = 0.0
        var fixed = Metrics()
        var dynamic = Metrics()
        var change = ScheduleChange()
        var calibrated: Bool?
    }

    private struct Activity: Codable, Sendable {
        let key: MemoryKey
        let seconds: Double
        let stability: Double
    }

    private struct Prefix: Codable, Sendable {
        var keys = Set<MemoryKey>()
        var metrics = Metrics()
    }

    private struct Session: Codable, Sendable {
        let plan: RetentionPlan
        let day: Date
        var activities: [String: Activity] = [:]
        var seconds = 0.0

        // Compare the same actual seconds on both sides, including feedback.
        func prefix(_ ids: ArraySlice<String>, dynamic: Bool, cutoff: Double) -> Prefix? {
            var prefix = Prefix()
            for id in ids {
                guard let activity = activities[id], let ratios = plan.ratios[id] else { return nil }
                let remaining = cutoff - prefix.metrics.seconds
                prefix.metrics.seconds += min(remaining, activity.seconds)
                if activity.seconds <= remaining {
                    prefix.keys.insert(activity.key)
                    let ratio = activity.key.direction == .englishToChinese ? ratios.forward : ratios.reverse
                    let interval = activity.stability * (dynamic ? ratio : 1)
                    prefix.metrics.dailyLoad += activity.seconds / max(1, interval)
                }
                if activity.seconds >= remaining { return prefix.keys.isEmpty ? nil : prefix }
            }
            return nil
        }
    }

    private struct FollowUp: Codable, Sendable {
        let day: Date
        let scope: Int
        let load: Double
        let change: ScheduleChange
        var fixed: Prefix
        var dynamic: Prefix
        var awaiting: Set<MemoryKey>
        var wins = 0
        var losses = 0
        let calibrated: Bool?

        init?(_ session: Session, fixedOrder: ArraySlice<String>, candidateOrder: ArraySlice<String>) {
            let plan = session.plan
            calibrated = plan.calibrated
            var cutoff = min(session.seconds, plan.budget) / 2
            var offset = 0
            // In a sparse rotation, requiring every shared item to be retested in
            // 14 days discards whole cohorts. Sample at the first disagreement,
            // before seeing any outcomes. Missing observations still invalidate both arms.
            if calibrated == true {
                guard let first = fixedOrder.first, let second = candidateOrder.first, first != second,
                      let a = session.activities[first], let b = session.activities[second] else { return nil }
                cutoff = min(cutoff, max(a.seconds, b.seconds))
            } else if plan.scopeCount > 14 * session.activities.count / 2, !session.activities.isEmpty {
                let shared = zip(plan.fixed, plan.candidate).prefix { $0 == $1 }.count
                if shared < min(plan.fixed.count, plan.candidate.count) { offset = shared }
                cutoff = min(cutoff, 4 * session.seconds / Double(session.activities.count))
            }
            guard let fixed = session.prefix(fixedOrder.dropFirst(offset), dynamic: false, cutoff: cutoff),
                  let dynamic = session.prefix(candidateOrder.dropFirst(offset), dynamic: true, cutoff: cutoff) else { return nil }
            day = session.day
            scope = session.plan.scopeCount
            load = session.plan.load
            change = session.plan.change
            self.fixed = fixed
            self.dynamic = dynamic
            awaiting = fixed.keys.union(dynamic.keys)
        }

        mutating func record(_ key: MemoryKey, correct: Bool) {
            guard awaiting.remove(key) != nil else { return }
            let a = fixed.keys.contains(key), b = dynamic.keys.contains(key)
            if a { fixed.metrics.record(key.direction, correct: correct) }
            if b { dynamic.metrics.record(key.direction, correct: correct) }
            if correct && a && !b { losses += 1 }
            if correct && b && !a { wins += 1 }
        }
    }

    private(set) var summary = Comparison()
    private var trial = Comparison()
    private var session: Session?
    private var followUps: [FollowUp] = []
    private var trialDays = Set<Date>()
    private var wins = 0
    private var losses = 0

    static func proposal(probability: Double?, successes: Int, daysLeft: Int?, load: Double,
                         calibrated: Bool = false) -> Double {
        guard let probability, load.isFinite, load >= 0 else { return 0.9 }
        let urgency = daysLeft.map { 7 / (7 + Double(max(0, $0))) } ?? 0
        let risk = min(1, max(0, (0.9 - probability) / 0.1))
        let pressure = min(10, max(0, load - 1))
        let relief = successes >= 2 ? pressure * (1 - urgency) * (1 - risk) : 0
        let proposed = 0.9 + 0.003 * urgency + 0.001 * risk - 0.003 * relief
        return calibrated ? max(0.894, proposed) : proposed
    }

    func appliedTarget(at: Date, probability: Double?, successes: Int, daysLeft: Int?, load: Double) -> Double {
        guard summary.reason == .adopted, let until = summary.validUntil, at <= until else { return 0.9 }
        let target = Self.proposal(probability: probability, successes: successes, daysLeft: daysLeft, load: load,
                                   calibrated: summary.calibrated == true)
        // A new budget can be very different from the one that was validated.
        let ratio = FSRS6.baseline.interval(stability: 1, target: target)!
        return abs(ratio - 1) <= Self.maximumIntervalChange ? target : 0.9
    }

    mutating func expire(at date: Date) {
        if let until = summary.validUntil, date > until { self = DynamicRetention() }
    }

    private mutating func advance(to day: Date) {
        expire(at: day)
        followUps.removeAll { day.timeIntervalSince($0.day) > 14 * 86400 }
        if let session, day > session.day {
            let plan = session.plan
            if plan.calibrated == true, day.timeIntervalSince(session.day) <= 14 * 86400 {
                // Partition the shared scope before any delayed outcomes arrive.
                // Compare each block in its two planned orders, never reusing a
                // question or drawing an estimated duration for a missing slot.
                let ranks = Dictionary(plan.candidate.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
                var reserved = Set(followUps.flatMap(\.awaiting))
                for direction in [Exercise.Direction.englishToChinese, .chineseToEnglish] {
                    let observed = plan.fixed.filter { session.activities[$0]?.key.direction == direction && ranks[$0] != nil }
                    for start in stride(from: 0, to: observed.count, by: 4) {
                        let block = observed[start...].prefix(4)
                        let alternative = block.sorted { ranks[$0]! < ranks[$1]! }
                        guard let pair = FollowUp(session, fixedOrder: block, candidateOrder: alternative[...]),
                              reserved.isDisjoint(with: pair.awaiting) else { continue }
                        reserved.formUnion(pair.awaiting)
                        followUps.append(pair)
                    }
                }
            } else if let pair = FollowUp(session, fixedOrder: plan.fixed[...], candidateOrder: plan.candidate[...]),
                      day.timeIntervalSince(pair.day) <= 14 * 86400, followUps.isEmpty {
                followUps.append(pair)
            }
            self.session = nil
        }
    }

    mutating func begin(_ plan: RetentionPlan, day: Date) {
        advance(to: day)
        // Disjoint cohorts: one probe cannot validate several policies or dates.
        guard followUps.isEmpty || plan.calibrated == true else { return }
        if session?.day == day && session?.plan.budget == plan.budget { return }
        session = plan.fixed.isEmpty || plan.candidate.isEmpty ? nil : Session(plan: plan, day: day)
    }

    mutating func cancel(on day: Date) {
        if session?.day == day { session = nil }
    }

    mutating func complete(_ key: MemoryKey, at: Date, day: Date, seconds: Double, stability: Double) {
        guard let plan = session?.plan, session?.day == day, at >= plan.at,
              plan.ratios[key.id] != nil, session?.activities[key.id] == nil,
              seconds.isFinite, seconds > 0 else { return }
        session?.activities[key.id] = Activity(key: key, seconds: seconds, stability: stability)
        session?.seconds += seconds
    }

    mutating func observe(_ key: MemoryKey, day: Date, correct: Bool) {
        advance(to: day)
        guard let index = followUps.firstIndex(where: { day > $0.day && $0.awaiting.contains(key) }) else { return }
        followUps[index].record(key, correct: correct)
        guard followUps[index].awaiting.isEmpty else { return }
        let pair = followUps.remove(at: index)
        if trial.calibrated != pair.calibrated {
            trial = Comparison()
            trialDays.removeAll()
            trial.calibrated = pair.calibrated
            wins = 0
            losses = 0
        }
        if trialDays.insert(pair.day).inserted { trial.scope += pair.scope }
        trial.load = pair.load
        trial.change.include(pair.change)
        trial.fixed.include(pair.fixed.metrics)
        trial.dynamic.include(pair.dynamic.metrics)
        wins += pair.wins
        losses += pair.losses
        trial.days = trialDays.count
        if summary.reason == .insufficientData { summary = trial }
        guard trial.days >= 2 else { return }
        let gain = Double(wins - losses)
        if !trial.change.stable || trial.change.maximum > Self.maximumIntervalChange {
            trial.reason = .unstable
        } else if min(trial.fixed.covered, trial.dynamic.covered) < 24 {
            return
        } else if gain <= 1.645 * sqrt(Double(wins + losses))
                    || trial.dynamic.englishCovered < trial.fixed.englishCovered
                    || trial.dynamic.chineseCovered < trial.fixed.chineseCovered
                    || trial.dynamic.englishCorrect < trial.fixed.englishCorrect
                    || trial.dynamic.chineseCorrect < trial.fixed.chineseCorrect
                    || trial.dynamic.dailyLoad > 1.1 * trial.fixed.dailyLoad {
            trial.reason = .noGain
        } else {
            trial.reason = .adopted
        }
        trial.validUntil = day.addingTimeInterval(MemorySnapshot.validationHorizon)
        summary = trial
        trial = Comparison()
        trialDays.removeAll()
        wins = 0
        losses = 0
    }
}
