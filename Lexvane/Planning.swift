import Foundation

// The live plan and its two comparisons use the same step and cost for each word.
final class PlanningCosts {
    struct Prepared: Sendable {
        let recall: LearningPlanner.Recall?
        let seconds: Double
    }

    struct Scope {
        let ids: [String]
        let positions: [String: Int]

        init(_ words: [StudyWord]) {
            var ids = [String]()
            var positions = Dictionary<String, Int>(minimumCapacity: words.count)
            ids.reserveCapacity(words.count)
            for word in words where positions[word.id] == nil {
                positions[word.id] = ids.count
                ids.append(word.id)
            }
            self.ids = ids
            self.positions = positions
        }
    }
    let scope: Scope
    private let prepared: [Prepared?]
    private var values: [Double?]
    private let estimate: (Int, LearningPlanner.Recall?) -> Double
    let minimum: Double

    init(_ costs: [String: Double], budget: Double, words: [StudyWord]) {
        scope = Scope(words)
        prepared = []
        values = scope.ids.map { costs[$0] }
        minimum = 0
        let fallback = costs.values.max() ?? budget / Double(max(words.count, 1))
        estimate = { _, _ in fallback }
    }

    convenience init(words: [StudyWord], scope: Scope? = nil, minimum: Double,
                     predict: @escaping (Int, StudyWord) -> Double) {
        self.init(words: words, scope: scope, minimum: minimum) { position, word, _ in predict(position, word) }
    }

    init(words: [StudyWord], scope: Scope? = nil, minimum: Double, prepared: [Prepared?] = [],
         predict: @escaping (Int, StudyWord, LearningPlanner.Recall?) -> Double) {
        self.minimum = minimum
        self.scope = scope ?? Scope(words)
        precondition(self.scope.ids.count == words.count)
        self.prepared = prepared
        values = Array(repeating: nil, count: words.count)
        estimate = { predict($0, words[$0], $1) }
    }

    func cost(_ id: String) -> Double {
        cost(at: scope.positions[id]!)
    }

    func cost(at position: Int, recall: LearningPlanner.Recall? = nil) -> Double {
        if let value = prepared(at: position) { return value.seconds }
        if let value = values[position] { return value }
        let value = estimate(position, recall)
        values[position] = value
        return value
    }

    func prepared(at position: Int) -> Prepared? {
        prepared.isEmpty ? nil : prepared[position]
    }
}

struct LearningPlanner: Sendable {
    private static let firstScorePracticeLimit = 4

    var fixedTarget = false
    var candidateTarget = false
    var explain = true
    var candidates: Exercise.Candidates?

    struct Decision {
        let id: String
        let reason: String
        let load: Double
    }

    struct ExamScope {
        let deadline: Date
        let important: Bool
        let positions: [Int]

        init(_ exam: StudyExam, scope: PlanningCosts.Scope) {
            deadline = exam.deadline
            important = exam.important == true
            positions = exam.items.compactMap { $0.wordID.flatMap { scope.positions[$0] } }
        }
    }

    struct Recall: Sendable {
        let forward: MemoryStatus
        let reverse: MemoryStatus

        init(_ id: String, memory: borrowing MemoryModel, at date: Date) {
            (forward, reverse) = memory.directionStatuses(id, at: date)
        }

        init?(known id: String, seen: Bool, diagnostics: Set<String>, memory: borrowing MemoryModel, at date: Date) {
            if !seen, memory.lastExposure(id) == nil, !diagnostics.contains(id) { return nil }
            self.init(id, memory: memory, at: date)
        }

        var gaps: Int {
            (forward.lastDelayedCorrect == true ? 0 : 1) + (reverse.lastDelayedCorrect == true ? 0 : 1)
        }

        func recent(at date: Date) -> Bool {
            guard let exposure = forward.lastExposure else { return false }
            return date.timeIntervalSince(exposure) < 86400
        }

        func weaker(tie: Exercise.Direction) -> Exercise.Direction {
            // After a delayed miss, obtain the missing independent check before
            // returning to remediation. A first miss still gets its own retry.
            if forward.lastDelayedCorrect == false && reverse.lastDelayedCorrect == nil { return .chineseToEnglish }
            if reverse.lastDelayedCorrect == false && forward.lastDelayedCorrect == nil { return .englishToChinese }
            func priority(_ status: MemoryStatus) -> Double {
                if status.lastDelayedCorrect == false { return 3 }
                guard let p = status.probability else { return 2 }
                if p < 0.8 { return 3 - p }
                return (status.lastDelayedCorrect == nil ? 1 : 0) + 1 - p
            }
            let a = priority(forward), b = priority(reverse)
            if a != b { return a > b ? .englishToChinese : .chineseToEnglish }
            if forward.lastReview != reverse.lastReview {
                return (forward.lastReview ?? .distantPast) < (reverse.lastReview ?? .distantPast)
                    ? .englishToChinese : .chineseToEnglish
            }
            return tie
        }
    }

    func exercise(entry: StudyWord, catalog: Catalog, step: Int, policy: PracticePolicy,
                  paused: Set<Exercise.QuestionID>, memory: borrowing MemoryModel, at date: Date,
                  diagnostic: Bool) -> Exercise {
        let (mode, direction) = mix(entry: entry, step: step, memory: memory, at: date, diagnostic: diagnostic)
        return Exercise.make(entry: entry, words: catalog.words, step: step, choiceCount: policy.choiceCount,
                             paused: paused, mode: mode, direction: direction, cache: catalog.optionCache,
                             scope: candidates?.snapshot(memory: memory, at: date))
    }

    private func mix(entry: StudyWord, step: Int, memory: borrowing MemoryModel, at date: Date,
                     diagnostic: Bool, scheduledRecall: Recall? = nil) -> (Exercise.Mode, Exercise.Direction) {
        var (mode, direction) = Exercise.initialMix(step: step)
        let exposure = if let scheduledRecall { scheduledRecall.forward.lastExposure } else { memory.lastExposure(entry.id) }
        if let exposure, date.timeIntervalSince(exposure) < 86400 {
            if diagnostic { mode = .card }
        } else if diagnostic || exposure != nil {
            let recall = if let scheduledRecall { scheduledRecall } else { Recall(entry.id, memory: memory, at: date) }
            direction = recall.weaker(tie: direction)
            // A new word gets short-term remediation first. After a week,
            // spend its next spaced question on the missing initial score.
            if (1...Self.firstScorePracticeLimit).contains(memory.practiceCounts[entry.id, default: 0]) {
                let week: TimeInterval = 7 * 86400
                if recall.forward.lastReview == nil, let review = recall.reverse.lastReview,
                   date.timeIntervalSince(review) > week { direction = .englishToChinese }
                if recall.reverse.lastReview == nil, let review = recall.forward.lastReview,
                   date.timeIntervalSince(review) > week { direction = .chineseToEnglish }
            }
            let status = direction == .englishToChinese ? recall.forward : recall.reverse
            if diagnostic || status.probability == nil {
                mode = .choice
            } else if status.lastDelayedCorrect == false || (status.probability ?? 1) < 0.8 {
                // If delayed tests consistently fall short of predictions, use
                // shorter checks for remediation while retaining retrieval practice.
                let struggling = fixedTarget ? false : memory.calibrationOffset(at: date) > 0
                mode = struggling && !step.isMultiple(of: 4) ? .choice : .delayed
            } else if status.delayedSuccesses < 2 || (status.due ?? .distantFuture) <= date {
                mode = mode == .delayed ? .delayed : .choice
            }
        }
        return (mode, direction)
    }

    func estimatedSeconds(entry: StudyWord, catalog: Catalog, step: Int, policy: PracticePolicy,
                          paused: Set<Exercise.QuestionID>, memory: borrowing MemoryModel, at date: Date,
                          diagnostic: Bool, durations: DurationModel, first: Bool,
                          scheduledRecall: Recall? = nil,
                          cardDetail: @autoclosure () -> CardDetail) -> Double {
        estimatedQuestion(entry: entry, catalog: catalog, step: step, policy: policy, paused: paused,
                          memory: memory, at: date, diagnostic: diagnostic, durations: durations, first: first,
                          scheduledRecall: scheduledRecall, cardDetail: cardDetail()).seconds
    }

    struct EstimatedQuestion {
        let mode: Exercise.Mode
        let direction: Exercise.Direction
        let choiceCount: Int
        let seconds: Double
    }

    struct TextLengths: Sendable {
        let english: Int
        let chinese: Int

        init(_ word: StudyWord) {
            english = word.word.count
            chinese = word.meaning.count
        }
    }

    func estimatedQuestion(entry: StudyWord, catalog: Catalog, step: Int, policy: PracticePolicy,
                           paused: Set<Exercise.QuestionID>, memory: borrowing MemoryModel, at date: Date,
                           diagnostic: Bool, durations: DurationModel, first: Bool,
                           scheduledRecall: Recall? = nil, textLengths: TextLengths? = nil,
                           cardDetail: @autoclosure () -> CardDetail) -> EstimatedQuestion {
        let (mode, direction) = mix(entry: entry, step: step, memory: memory, at: date, diagnostic: diagnostic,
                                    scheduledRecall: scheduledRecall)
        let scope = candidates?.snapshot(memory: memory, at: date)
        if !paused.isEmpty {
            let question = Exercise.make(entry: entry, words: catalog.words, step: step, choiceCount: policy.choiceCount,
                                         paused: paused, mode: mode, direction: direction, cache: catalog.optionCache, scope: scope)
            let estimate = durations.predict(question, first: first, detail: question.mode == .card ? cardDetail() : .standard,
                                             delay: policy.choiceDelaySeconds, feedbackMS: policy.correctFeedbackMilliseconds)
            return EstimatedQuestion(mode: question.mode, direction: question.direction,
                                     choiceCount: question.options.count, seconds: estimate.seconds)
        }
        let answer = mode == .card ? nil : Exercise.choiceLength(entry: entry, words: catalog.words, step: step,
            choiceCount: policy.choiceCount, direction: direction, cache: catalog.optionCache, scope: scope)
        let actualMode: Exercise.Mode = answer == nil ? .card : mode
        let forward = direction == .englishToChinese
        let prompt = forward ? (textLengths?.english ?? entry.word.count) : (textLengths?.chinese ?? entry.meaning.count)
        let estimate = durations.predict(entryID: entry.id, mode: actualMode, direction: direction, prompt: prompt,
            answer: answer ?? (forward ? (textLengths?.chinese ?? entry.meaning.count) : (textLengths?.english ?? entry.word.count)),
            first: first,
            detail: answer == nil ? cardDetail() : .standard, delay: policy.choiceDelaySeconds,
            feedbackMS: policy.correctFeedbackMilliseconds)
        return EstimatedQuestion(mode: actualMode, direction: direction,
                                 choiceCount: answer == nil ? 0 : policy.choiceCount, seconds: estimate.seconds)
    }

    private enum Goal: Int, CaseIterable {
        case examReview, examNew, review, new, diagnostic, later

        var name: String {
            switch self {
            case .examReview: "考前維持"
            case .examNew: "考前新字"
            case .review: "一般複習"
            case .new: "一般新字"
            case .diagnostic: "查詢診斷"
            case .later: "間隔檢查"
            }
        }
    }

    private struct Candidate {
        let position: Int
        let cost: Double
        let score: Double
        let reason: String
    }

    /// The tail stays available for a changed budget or voluntary extra practice.
    func decisions(words: [StudyWord], memory: MemoryModel, exams: [StudyExam], diagnostics: Set<String>,
                   seen: [String: Int], at date: Date, budget: Double, costs: [String: Double]) -> [Decision] {
        decisions(words: words, memory: memory, exams: exams, diagnostics: diagnostics, seen: seen, at: date,
                  budget: budget, estimates: PlanningCosts(costs, budget: budget, words: words))
    }

    func decisions(words: [StudyWord], memory: MemoryModel, exams: [StudyExam], diagnostics: Set<String>,
                   seen: [String: Int], at date: Date, budget: Double, estimates: PlanningCosts) -> [Decision] {
        let active = exams.lazy.filter { $0.deadline > date }.map { ExamScope($0, scope: estimates.scope) }
        return decisions(memory: memory, examScopes: Array(active), diagnostics: diagnostics, seen: seen,
                         at: date, budget: budget, estimates: estimates)
    }

    func decisions(memory: MemoryModel, examScopes: [ExamScope], diagnostics: Set<String>, seen: [String: Int],
                   step: Int? = nil, at date: Date, budget: Double, estimates: PlanningCosts) -> [Decision] {
        let active = examScopes.filter { $0.deadline > date }
        var recall = [Recall?]()
        var totalCost = 0.0, reviewed = 0, failures = 0
        var load = Array(repeating: 0.0, count: 15)
        let ids = estimates.scope.ids
        var secondsByPosition = [Double]()
        recall.reserveCapacity(ids.count)
        secondsByPosition.reserveCapacity(ids.count)
        for (i, id) in ids.enumerated() {
            let prepared = estimates.prepared(at: i)
            let state = if let prepared { prepared.recall } else {
                Recall(known: id, seen: seen[id] != nil, diagnostics: diagnostics, memory: memory, at: date)
            }
            recall.append(state)
            guard let state else {
                secondsByPosition.append(0)
                continue
            }
            if state.forward.lastDelayedCorrect == false || state.reverse.lastDelayedCorrect == false { failures += 1 }
            reviewed += 1
            let duration = prepared?.seconds ?? estimates.cost(at: i, recall: state)
            totalCost += duration
            secondsByPosition.append(duration)
            // Count one presentation per direction, not one per presentation mode.
            func count(_ status: MemoryStatus) {
                let due = status.due ?? status.lastExposure?.addingTimeInterval(86400) ?? date
                let day = max(0, ceil(due.timeIntervalSince(date) / 86400))
                if day < Double(load.count) { load[Int(day)] += duration }
            }
            count(state.forward)
            count(state.reverse)
        }
        // Moving a cheaper later word into the first pass would change its mode
        // and invalidate the cost that made it fit.
        if active.isEmpty && reviewed == 0 {
            var remaining = budget
            return ids.enumerated().map { i, id in
                if remaining >= 0 { remaining -= estimates.cost(at: i) }
                return Decision(id: id, reason: remaining >= 0 ? "依加入順序學新字" : "時間不足，延後新字", load: 0)
            }
        }

        var deadlines = [Int?](repeating: nil, count: ids.count)
        var pressure = [Double](repeating: 0, count: ids.count)
        var important = [Bool](repeating: false, count: ids.count)
        let capacity = max(budget, 1)
        for exam in active {
            let days = Int(ceil(exam.deadline.timeIntervalSince(date) / 86400))
            var gap = 0.0
            for i in exam.positions {
                if secondsByPosition[i] == 0 { secondsByPosition[i] = estimates.cost(at: i) }
                gap += Double(recall[i]?.gaps ?? 2) * secondsByPosition[i]
            }
            let urgency = 1 / Double(days) + min(1, gap / (Double(days) * capacity))
            for i in exam.positions {
                if exam.important { important[i] = true }
                deadlines[i] = min(days, deadlines[i] ?? days)
                pressure[i] = max(pressure[i], urgency)
            }
        }

        let peak = (load.dropFirst().max() ?? 0) / capacity
        let reviewLoad = max(peak, load[0] / capacity)
        let bounded = candidateTarget ? memory.canCompareBoundedTargets : !fixedTarget && memory.useBoundedTargets(at: date)
        // Reserve time for both directions of each admission and their subsequent
        // checks. Use observed question costs and FSRS intervals over two weeks.
        let typical = reviewed == 0 ? 10 : totalCost / Double(reviewed)
        let model = FSRS6.baseline
        var projected = load
        for day in load.indices {
            let next = day + Int(ceil(model.weights[2]))
            if next < projected.count { projected[next] += load[day] }
        }
        let futurePressure = projected.dropFirst().reduce(0, +) / (14 * capacity)
        var queues = Array(repeating: [Candidate](), count: Goal.allCases.count)
        var examPace = 0.0
        for (i, id) in ids.enumerated() {
            let days = deadlines[i]
            let seconds = secondsByPosition[i]
            let urgency = pressure[i]
            var goal: Goal
            var reason: String
            var score = urgency
            if let state = recall[i] {
                let direction = state.weaker(tie: .englishToChinese)
                let weak = direction == .englishToChinese ? state.forward : state.reverse
                let target: Double
                if candidateTarget {
                    target = DynamicRetention.proposal(probability: weak.probability, successes: weak.delayedSuccesses,
                                                       daysLeft: days, load: reviewLoad, calibrated: bounded)
                } else if fixedTarget {
                    target = 0.9
                } else {
                    target = memory.target(weak, at: date, daysLeft: days, load: reviewLoad)
                }
                let deficit = target - (weak.probability ?? target)
                let wait = Double(seen[id].map { previous in step.map { $0 - previous } ?? previous } ?? 0) / Double(ids.count)
                let failure = weak.lastDelayedCorrect == false || deficit > 0.1
                goal = days == nil ? .review : .examReview
                if state.recent(at: date) {
                    goal = .later
                    reason = "近期已曝光，延後獨立檢查"
                } else if diagnostics.contains(id) {
                    goal = .diagnostic
                    reason = failure ? "查詢後診斷，補強弱方向" : "查詢後診斷"
                } else if failure {
                    reason = "補強弱方向"
                } else if state.gaps > 0 {
                    reason = "確認未驗證方向"
                } else if deficit >= 0 || min(state.forward.delayedSuccesses, state.reverse.delayedSuccesses) < 2 {
                    reason = "維持到期或證據有限的方向"
                } else {
                    goal = .later
                    reason = "雙向已有證據，延後維持"
                }
                if failure && goal != .later { score += 2 }
                score += deficit + wait + Double(state.gaps) * urgency / 2
                if goal == .review || goal == .examReview {
                    // Under a backlog, getting through the first card doesn't
                    // finish admission. Give these few early checks a chance
                    // alongside the large pool of already scored reviews.
                    if reviewLoad > 1 && (1...Self.firstScorePracticeLimit).contains(memory.practiceCounts[id, default: 0])
                        && (state.forward.lastReview == nil || state.reverse.lastReview == nil) {
                        score += 1
                    }
                    let gain = memory.reviewGain(id, direction: direction, status: weak, at: date, horizon: Double(days ?? 7))
                    // Compare with the same gain at a typical cost. A missing
                    // direction must not displace a due review just for being new.
                    let efficiency = gain * (typical / max(0.5, seconds) - (weak.probability == nil ? 1 : 0))
                    score += min(1.5, max(-0.25, efficiency))
                    if bounded && reviewLoad > 1 {
                        // Under pressure prefer recoverable gaps per second over
                        // repeatedly spending the entire budget on long lapses.
                        let readiness = min(1, (weak.probability ?? 0.5) / target)
                        score += min(2, readiness * typical / max(0.5, seconds))
                    }
                    if state.gaps > 0 && wait > 0.5 {
                        score += min(2, wait - 0.5)
                    }
                    if explain && wait >= 2 { reason += "，久未練習" }
                }
                if explain, let p = weak.probability, goal != .later {
                    reason += "（估計 \(Int(p * 100))%，目標 \(Int(target * 100))%）"
                }
            } else {
                goal = days == nil ? .new : .examNew
                reason = "新字"
                if let days { examPace += seconds / Double(days) }
            }
            if important[i] {
                score += 1
                reason = "重要考試，" + reason
            }
            if explain, let days { reason = "考前剩 \(days) 天：" + reason }
            queues[goal.rawValue].append(Candidate(position: i, cost: seconds, score: score, reason: reason))
        }

        // Allocate by seconds served, so an early exit still sees competing goals.
        // Each admission needs room for a later check; protect a small share under overload.
        let ordinary = max(0.1, min(0.5, 0.85 - max(peak, futurePressure)))
        let coverage = examPace / capacity
        let maintenance = queues[Goal.examReview.rawValue].reduce(0) { $0 + $1.cost } / capacity
        let examShare = coverage / max(0.01, coverage + min(1, maintenance))
        let newShare = examPace > 0 ? max(0.15, min(0.7, examShare / (1 + futurePressure))) : ordinary
        // At several days of overdue work, protect a first admission but
        // reserve the remaining capacity for stabilizing the existing scope.
        let backlog = load[0] / capacity
        let failureRate = Double(failures) / Double(max(1, reviewed))
        let admissionShare = newShare / max(1, backlog * failureRate)
        let weights = [
            1 - admissionShare, admissionShare,
            (1 - admissionShare) * (queues[Goal.examReview.rawValue].isEmpty ? 1 : 0.25),
            admissionShare * (queues[Goal.examNew.rawValue].isEmpty ? 1 : 0.25),
            0.1, 1.0
        ]
        for goal in Goal.allCases where goal != .new {
            queues[goal.rawValue].sort {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.cost < $1.cost
            }
        }
        let goals = Goal.allCases.filter { !queues[$0.rawValue].isEmpty }
        var spent = Array(repeating: 0.0, count: Goal.allCases.count)
        var positions = Array(repeating: 0, count: Goal.allCases.count)
        var remaining = budget
        var result: [Decision] = []
        var deferred: [Decision] = []
        var omitted: Set<Goal> = []
        var admitted = 0.0
        // A fractional share can be smaller than one question. Protect one
        // affordable check, then apply the regular share to further checks.
        let reserve = queues[Goal.diagnostic.rawValue].first { $0.cost <= budget }?.cost ?? 0
        while true {
            var next: Goal?
            var least = Double.infinity
            for goal in goals {
                let position = positions[goal.rawValue]
                let queue = queues[goal.rawValue]
                guard position < queue.count else { continue }
                let used = spent[goal.rawValue]
                let lowPriority = goal == .later ||
                    (goal == .diagnostic && used > 0 && used + queue[position].cost > budget * 0.1)
                let crowded = goal == .new && used > 0 && (admitted + projected[1] > capacity ||
                    admitted * 4 > (1 - futurePressure) * 14 * capacity)
                let service = crowded ? Double.greatestFiniteMagnitude :
                    (lowPriority ? Double.greatestFiniteMagnitude / 2 : used / weights[goal.rawValue])
                if service < least {
                    next = goal
                    least = service
                }
            }
            guard var goal = next else { break }
            var item = queues[goal.rawValue][positions[goal.rawValue]]
            var seconds = item.cost
            if goal == .new {
                seconds = remaining < estimates.minimum ? .infinity : estimates.cost(at: item.position)
            }
            if reserve > 0, spent[Goal.diagnostic.rawValue] == 0, remaining - seconds < reserve {
                goal = .diagnostic
                item = queues[goal.rawValue][positions[goal.rawValue]]
                seconds = item.cost
            }
            positions[goal.rawValue] += 1
            if seconds <= remaining {
                if goal == .new || goal == .examNew { admitted += seconds }
                remaining -= seconds
                spent[goal.rawValue] += seconds
                result.append(Decision(id: ids[item.position], reason: item.reason, load: reviewLoad))
            } else {
                omitted.insert(goal)
                let tradeoff = peak >= 0.85 && goal == .new ? "未來複習負荷高" : "今日剩餘時間不足"
                deferred.append(Decision(id: ids[item.position], reason: explain ? "\(tradeoff)，延後\(item.reason)" : "", load: reviewLoad))
            }
        }
        guard !omitted.isEmpty else { return result }
        if !explain { return result + deferred }
        let tradeoff = goals.filter(omitted.contains).map(\.name).joined(separator: "、")
        return result.map {
            Decision(id: $0.id, reason: "\($0.reason)；時間有限，延後部分\(tradeoff)", load: reviewLoad)
        } + deferred
    }
}
