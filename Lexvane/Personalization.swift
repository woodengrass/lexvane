import Foundation

struct MemorySnapshot: Codable, Equatable, Sendable {
    static let validationHorizon: TimeInterval = 90 * 86400
    var modelVersion = "FSRS-6/fsrs-rs-6.6.2"
    var mappingVersion = "recognition-2"
    var policyVersion = "local-fit-2/retention-6"
    var calibration: ChoiceCalibration.Result?
    let parameters: [Double]
    let fit: MemoryFit.Comparison
    let retention: DynamicRetention.Comparison
}

// Estimate systematic recall error separately from validation of a new queue.
struct ChoiceCalibration: Codable, Equatable, Sendable {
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

struct MemoryFit: Codable, Equatable, Sendable {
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

struct RetentionPlan: Codable, Equatable, Sendable {
    let at: Date
    let budget: Double
    private(set) var fixed: [String] = []
    private(set) var candidate: [String] = []
    private(set) var scopeCount = 0
    private(set) var load = 0.0
    fileprivate var calibrated: Bool?
    fileprivate var change = ScheduleChange()
    fileprivate var ratios: [String: Ratios] = [:]

    // Serialize the two orders and both ratios against the same sequence
    // of original IDs. A later merge can change which direction is observed.
    mutating func takeOrders() -> (fixed: [String], candidate: [String], ratios: [String: Ratios]) {
        defer { fixed = []; candidate = []; ratios = [:] }
        return (fixed, candidate, ratios)
    }

    mutating func restoreOrders(fixed: [String], candidate: [String], ratios: [String: Ratios]) {
        self.fixed = fixed
        self.candidate = candidate
        self.ratios = ratios
    }

    mutating func resolveSenses(_ replacements: [String: String]) {
        func distinct(_ ids: [String]) -> [String] {
            var seen = Set<String>()
            return ids.map { replacements[$0] ?? $0 }.filter { seen.insert($0).inserted }
        }
        fixed = distinct(fixed)
        candidate = distinct(candidate)
        for id in ratios.keys.sorted() {
            if let current = replacements[id], let value = ratios.removeValue(forKey: id), ratios[current] == nil {
                ratios[current] = value
            }
        }
    }

    struct Ratios: Codable, Equatable, Sendable {
        let forward: Double
        let reverse: Double
    }

    static func make(words: [StudyWord], memory: MemoryModel, exams: [StudyExam], diagnostics: Set<String>,
                     seen: [String: Int], at date: Date, budget: Double, costs: [String: Double]) -> RetentionPlan {
        make(words: words, memory: memory, exams: exams, diagnostics: diagnostics, seen: seen, at: date,
             budget: budget, estimates: PlanningCosts(costs, budget: budget, words: words))
    }

    static func make(words: [StudyWord], memory: MemoryModel, exams: [StudyExam], diagnostics: Set<String>,
                     seen: [String: Int], at date: Date, budget: Double, estimates: PlanningCosts) -> RetentionPlan {
        var result = RetentionPlan(at: date, budget: budget)
        guard budget > 0, !words.isEmpty, memory.hasReviews else { return result }
        func order(fixed: Bool) -> ([String], Double) {
            var planner = LearningPlanner(explain: false)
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

struct DynamicRetention: Codable, Equatable, Sendable {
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

    private struct Activity: Codable, Equatable, Sendable {
        let key: MemoryKey
        let seconds: Double
        let stability: Double
    }

    private struct Prefix: Codable, Equatable, Sendable {
        var keys = Set<MemoryKey>()
        var metrics = Metrics()
    }

    private struct Session: Codable, Equatable, Sendable {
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

    private struct FollowUp: Codable, Equatable, Sendable {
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

        init?(_ session: Session) {
            let plan = session.plan
            calibrated = plan.calibrated
            var cutoff = min(session.seconds, plan.budget) / 2
            // Always start at the head of each real queue. In sparse rotations
            // shorten the observation horizon before seeing any later answers.
            if plan.scopeCount > 14 * session.activities.count / 2, !session.activities.isEmpty {
                cutoff = min(cutoff, 4 * session.seconds / Double(session.activities.count))
            }
            guard let fixed = session.prefix(plan.fixed[...], dynamic: false, cutoff: cutoff),
                  let dynamic = session.prefix(plan.candidate[...], dynamic: true, cutoff: cutoff) else { return nil }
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
        followUps.removeAll { !$0.awaiting.isEmpty && day.timeIntervalSince($0.day) > 14 * 86400 }
        settle(day)
        if let session, day > session.day {
            if day.timeIntervalSince(session.day) <= 14 * 86400, let pair = FollowUp(session),
               followUps.allSatisfy({ $0.awaiting.isDisjoint(with: pair.awaiting) }) {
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
        settle(day)
    }

    // Commit whole study days in planning order, regardless of probe arrival order.
    private mutating func settle(_ day: Date) {
        while followUps.first?.awaiting.isEmpty == true {
            let pair = followUps.removeFirst()
            include(pair, day: day)
        }
    }

    private mutating func include(_ pair: FollowUp, day: Date) {
        if trial.calibrated != pair.calibrated {
            trial = Comparison()
            trial.calibrated = pair.calibrated
            wins = 0
            losses = 0
        }
        trial.scope += pair.scope
        trial.load = pair.load
        trial.change.include(pair.change)
        trial.fixed.include(pair.fixed.metrics)
        trial.dynamic.include(pair.dynamic.metrics)
        wins += pair.wins
        losses += pair.losses
        trial.days += 1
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
        wins = 0
        losses = 0
    }
}

struct ChoiceDelayExperiment: Codable, Equatable, Sendable {
    static let version = 1
    private static let followUp: ClosedRange<TimeInterval> = 86400...(14 * 86400)

    private struct Sample: Codable, Equatable, Sendable {
        var count = 0
        var mean = 0.0
        var squaredDeviations = 0.0

        mutating func add(_ value: Double) {
            count += 1
            let delta = value - mean
            mean += delta / Double(count)
            squaredDeviations += delta * (value - mean)
        }

        var standardError: Double { sqrt(squaredDeviations / Double(count * (count - 1))) }
    }

    private struct Group: Codable, Equatable, Sendable {
        var assigned = 0
        var seconds = Sample()
        var recall = Sample()

        var coverage: Double { Double(recall.count) / Double(assigned) }
        var sufficient: Bool {
            recall.count >= 16 && coverage >= 0.25 && Double(seconds.count) / Double(assigned) >= 0.9
        }

        // Equal follow-up rates can still hide opposite outcomes. An unseen
        // probe's corrected score lies between a binary miss (-1) and a hit.
        var recallBounds: ClosedRange<Double> {
            let observed = recall.mean * coverage
            let missing = 1 - coverage
            return (observed - missing)...(observed + missing)
        }

        // Upper bound on the first-order error of the ratio: time and recall
        // can be correlated. Allow one answer's worth of uncertainty even
        // when a small group has a perfect record.
        var error: Double {
            let uncertainty = max(recall.standardError, 1 / Double(recall.count))
            let efficiency = max(0, recallBounds.upperBound) / seconds.mean
            return (uncertainty + efficiency * seconds.standardError) / seconds.mean
        }
    }

    private struct Pending: Codable, Equatable, Sendable {
        let direction: Exercise.Direction
        let date: Date
        let delay: Int
    }

    private struct Batch: Codable, Equatable, Sendable {
        let start: Date
        var count = 0
        var groups: [Int: Group] = [:]
        var pending: [String: Pending] = [:]

        // Allow two enrollment windows and the last 14-day follow-up within
        // the 90-day horizon. Neither cutoff depends on which probes arrive.
        func closed(at date: Date) -> Bool {
            count >= 480 || date.timeIntervalSince(start) >= 28 * 86400
        }

        func ready(at date: Date) -> Bool {
            closed(at: date) && pending.values.allSatisfy {
                date.timeIntervalSince($0.date) > ChoiceDelayExperiment.followUp.upperBound
            }
        }

        func winner() -> Int {
            let rates = groups.values.map(\.coverage)
            guard groups.count == 3, let baseline = groups[3], groups.values.allSatisfy(\.sufficient),
                  let low = rates.min(), let high = rates.max(), low >= 0.8 * high else { return 3 }
            let reference = baseline.recallBounds.upperBound
            let target = max(0, reference) / baseline.seconds.mean
            var best = (delay: 3, efficiency: target)
            for delay in [2, 4] {
                guard let group = groups[delay], group.recallBounds.lowerBound >= reference else { continue }
                let efficiency = group.recallBounds.lowerBound / group.seconds.mean
                guard efficiency > 1.05 * target + 1.96 * hypot(group.error, baseline.error),
                      efficiency > best.efficiency else { continue }
                best = (delay, efficiency)
            }
            return best.delay
        }
    }

    // Checkpoints without this validation must replay their original assignments:
    // the old winner alone cannot establish robustness to missing probes.
    private struct Validation: Codable, Equatable, Sendable {
        var candidate = 3
        var previousStart: Date?
        var confirmedAt: Date?

        mutating func record(_ winner: Int, start: Date, at date: Date) {
            confirmedAt = nil
            if winner != 3, winner == candidate, let previousStart,
               start.timeIntervalSince(previousStart) >= 86400,
               date.timeIntervalSince(previousStart) <= MemorySnapshot.validationHorizon {
                confirmedAt = date
            }
            previousStart = start
            candidate = winner
        }
    }

    private var warmUpRemaining = 20
    private var batches: [Batch] = []
    private var validation = Validation()

    func preferred(at date: Date) -> Int {
        guard let confirmedAt = validation.confirmedAt,
              (0...MemorySnapshot.validationHorizon).contains(date.timeIntervalSince(confirmedAt)) else { return 3 }
        return validation.candidate
    }

    func assigned(at date: Date, id: UUID) -> Int {
        guard warmUpRemaining == 0 else { return 3 }
        let main = preferred(at: date)
        // Random UUID tail, independent of Swift's per-process hash seed.
        let bytes = id.uuid
        let draw = Int(bytes.12) << 24 | Int(bytes.13) << 16 | Int(bytes.14) << 8 | Int(bytes.15)
        switch draw % 10 {
        case 0: return main == 2 ? 3 : 2
        case 1: return main == 4 ? 3 : 4
        default: return main
        }
    }

    private mutating func consume(_ id: String) -> (Int, Pending)? {
        for i in batches.indices {
            if let pending = batches[i].pending.removeValue(forKey: id) { return (i, pending) }
        }
        return nil
    }

    mutating func expose(_ id: String) {
        _ = consume(id)
    }

    mutating func observe(id: String, direction: Exercise.Direction, at date: Date, assigned: Int?,
                          correct: Bool, choices: Int, seconds: Double?, early _: Bool, eligible: Bool) {
        if let (i, prior) = consume(id), eligible, choices > 1, direction == prior.direction,
           Self.followUp.contains(date.timeIntervalSince(prior.date)) {
            // (observed - chance) / (1 - chance); keep negative contributions until averaging.
            batches[i].groups[prior.delay]?.recall.add(correct ? 1 : -1 / Double(choices - 1))
        }
        settle(at: date)
        guard let assigned, (2...4).contains(assigned), choices > 1 else { return }
        if warmUpRemaining > 0 {
            warmUpRemaining -= 1
            return
        }

        // Early reveals stay in their assigned group. Include elapsed time
        // even if a lookup or a different direction later prevents a probe.
        if batches.isEmpty || batches.last?.closed(at: date) == true {
            // At capacity keep observing outstanding probes, pausing only enrollment.
            guard batches.count < 3 else { return }
            batches.append(Batch(start: date))
        }
        let i = batches.count - 1
        batches[i].count += 1
        batches[i].groups[assigned, default: Group()].assigned += 1
        if let seconds, seconds.isFinite, seconds > 0 { batches[i].groups[assigned]?.seconds.add(seconds) }
        batches[i].pending[id] = Pending(direction: direction, date: date, delay: assigned)
    }

    // Compare disjoint batches in enrollment order, even if later probes arrive first.
    private mutating func settle(at date: Date) {
        while let batch = batches.first {
            let stale = date.timeIntervalSince(batch.start) > MemorySnapshot.validationHorizon
            guard stale || batch.ready(at: date) else { return }
            batches.removeFirst()
            validation.record(stale ? 3 : batch.winner(), start: batch.start, at: date)
        }
    }
}
