import Foundation

// The live plan and its two comparisons use the same step and cost for each word.
final class PlanningCosts {
    private var values: [String: Double]
    private let estimate: (String) -> Double
    let minimum: Double

    init(_ costs: [String: Double], budget: Double, count: Int) {
        values = costs
        minimum = 0
        let fallback = costs.values.max() ?? budget / Double(max(count, 1))
        estimate = { _ in fallback }
    }

    init(words: [StudyWord], minimum: Double, predict: @escaping (Int, StudyWord) -> Double) {
        self.minimum = minimum
        values = [:]
        let positions = Dictionary(uniqueKeysWithValues: words.indices.map { (words[$0].id, $0) })
        estimate = { id in
            let position = positions[id]!
            return predict(position, words[position])
        }
    }

    func cost(_ id: String) -> Double {
        if let value = values[id] { return value }
        let value = estimate(id)
        values[id] = value
        return value
    }
}

struct LearningPlanner: Sendable {
    var fixedTarget = false
    var candidateTarget = false
    private let options = Exercise.OptionCache()

    struct Decision {
        let id: String
        let reason: String
        let load: Double
    }

    private struct Recall {
        let forward: MemoryStatus
        let reverse: MemoryStatus

        init(_ id: String, memory: MemoryModel, at date: Date) {
            forward = memory.status(id, direction: .englishToChinese, at: date)
            reverse = memory.status(id, direction: .chineseToEnglish, at: date)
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
                  paused: Set<Exercise.QuestionID>, memory: MemoryModel, at date: Date,
                  diagnostic: Bool) -> Exercise {
        let recall = Recall(entry.id, memory: memory, at: date)
        var (mode, direction) = Exercise.initialMix(step: step)
        if recall.recent(at: date) {
            if diagnostic { mode = .card }
        } else if diagnostic || recall.forward.lastExposure != nil {
            direction = recall.weaker(tie: direction)
            let status = direction == .englishToChinese ? recall.forward : recall.reverse
            if diagnostic || status.probability == nil {
                mode = .choice
            } else if status.lastDelayedCorrect == false || (status.probability ?? 1) < 0.8 {
                // If delayed tests consistently fall short of predictions, use
                // shorter checks for remediation while retaining retrieval practice.
                let struggling = !fixedTarget && memory.calibrationOffset(at: date) > 0
                mode = struggling && !step.isMultiple(of: 4) ? .choice : .delayed
            } else if status.delayedSuccesses < 2 || (status.due ?? .distantFuture) <= date {
                mode = mode == .delayed ? .delayed : .choice
            }
        }
        return Exercise.make(entry: entry, words: catalog.words, step: step, choiceCount: policy.choiceCount,
                             paused: paused, mode: mode, direction: direction, cache: options)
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
        let id: String
        let cost: Double
        let score: Double
        let reason: String
    }

    /// The tail stays available for a changed budget or voluntary extra practice.
    func decisions(words: [StudyWord], memory: MemoryModel, exams: [StudyExam], diagnostics: Set<String>,
                   seen: [String: Int], at date: Date, budget: Double, costs: [String: Double]) -> [Decision] {
        decisions(words: words, memory: memory, exams: exams, diagnostics: diagnostics, seen: seen, at: date,
                  budget: budget, estimates: PlanningCosts(costs, budget: budget, count: words.count))
    }

    func decisions(words: [StudyWord], memory: MemoryModel, exams: [StudyExam], diagnostics: Set<String>,
                   seen: [String: Int], at date: Date, budget: Double, estimates: PlanningCosts) -> [Decision] {
        let active = exams.filter { $0.deadline > date }
        var recall: [String: Recall] = [:]
        var load = Array(repeating: 0.0, count: 15)
        var ids: [String] = []
        var unique = Set<String>()
        func cost(_ id: String) -> Double { estimates.cost(id) }
        for word in words where unique.insert(word.id).inserted {
            let id = word.id
            ids.append(id)
            let state = Recall(id, memory: memory, at: date)
            guard seen[id] != nil || state.forward.lastExposure != nil || diagnostics.contains(id) else { continue }
            recall[id] = state
            // Count one presentation per direction, not one per presentation mode.
            for status in [state.forward, state.reverse] {
                let due = status.due ?? status.lastExposure?.addingTimeInterval(86400) ?? date
                let day = max(0, ceil(due.timeIntervalSince(date) / 86400))
                if day < Double(load.count) { load[Int(day)] += cost(id) }
            }
        }
        // Moving a cheaper later word into the first pass would change its mode
        // and invalidate the cost that made it fit.
        if active.isEmpty && recall.isEmpty {
            var remaining = budget
            return ids.map { id in
                if remaining >= 0 { remaining -= cost(id) }
                return Decision(id: id, reason: remaining >= 0 ? "依加入順序學新字" : "時間不足，延後新字", load: 0)
            }
        }

        var deadlines: [String: Int] = [:]
        var pressure: [String: Double] = [:]
        var important = Set<String>()
        let capacity = max(budget, 1)
        for exam in active {
            let days = Int(ceil(exam.deadline.timeIntervalSince(date) / 86400))
            let scope = exam.items.compactMap(\.wordID).filter { unique.contains($0) }
            let gap = scope.reduce(0.0) { $0 + Double(recall[$1]?.gaps ?? 2) * cost($1) }
            let urgency = 1 / Double(days) + min(1, gap / (Double(days) * capacity))
            for id in scope {
                if exam.important == true { important.insert(id) }
                deadlines[id] = min(days, deadlines[id] ?? days)
                pressure[id] = max(pressure[id] ?? 0, urgency)
            }
        }

        let peak = (load.dropFirst().max() ?? 0) / capacity
        let reviewLoad = max(peak, load[0] / capacity)
        let bounded = candidateTarget ? memory.canCompareBoundedTargets : !fixedTarget && memory.useBoundedTargets(at: date)
        // Reserve time for both directions of each admission and their subsequent
        // checks. Use observed question costs and FSRS intervals over two weeks.
        let typical = recall.isEmpty ? 10 : ids.reduce(0.0) { $0 + (recall[$1] == nil ? 0 : cost($1)) } / Double(recall.count)
        let model = FSRS6.baseline
        var projected = load
        for day in load.indices {
            let next = day + Int(ceil(model.weights[2]))
            if next < projected.count { projected[next] += load[day] }
        }
        let futurePressure = projected.dropFirst().reduce(0, +) / (14 * capacity)
        var queues: [Goal: [Candidate]] = [:]
        var examPace = 0.0
        for id in ids {
            let days = deadlines[id]
            // Ordinary new words have no cost-based ordering, load or exam pressure.
            let seconds = days == nil && recall[id] == nil ? 0 : cost(id)
            let urgency = pressure[id] ?? 0
            var goal: Goal
            var reason: String
            var score = urgency
            if let state = recall[id] {
                let direction = state.weaker(tie: .englishToChinese)
                let weak = direction == .englishToChinese ? state.forward : state.reverse
                let target: Double
                if candidateTarget {
                    target = DynamicRetention.proposal(probability: weak.probability, successes: weak.delayedSuccesses,
                                                       daysLeft: days, load: reviewLoad, calibrated: bounded)
                } else if fixedTarget {
                    target = 0.9
                } else {
                    target = memory.target(id, direction: direction, at: date, daysLeft: days, load: reviewLoad)
                }
                let deficit = target - (weak.probability ?? target)
                let wait = Double(seen[id] ?? 0) / Double(ids.count)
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
                    let gain = memory.reviewGain(id, direction: direction, at: date, horizon: Double(days ?? 7))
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
                    if wait >= 2 { reason += "，久未練習" }
                }
                if let p = weak.probability, goal != .later {
                    reason += "（估計 \(Int(p * 100))%，目標 \(Int(target * 100))%）"
                }
            } else {
                goal = days == nil ? .new : .examNew
                reason = "新字"
                if let days { examPace += seconds / Double(days) }
            }
            if important.contains(id) {
                score += 1
                reason = "重要考試，" + reason
            }
            if let days { reason = "考前剩 \(days) 天：" + reason }
            queues[goal, default: []].append(Candidate(id: id, cost: seconds, score: score, reason: reason))
        }

        // Allocate by seconds served, so an early exit still sees competing goals.
        // Each admission needs room for a later check; protect a small share under overload.
        let ordinary = max(0.1, min(0.5, 0.85 - max(peak, futurePressure)))
        let coverage = examPace / capacity
        let maintenance = queues[.examReview, default: []].reduce(0) { $0 + $1.cost } / capacity
        let examShare = coverage / max(0.01, coverage + min(1, maintenance))
        let newShare = examPace > 0 ? max(0.15, min(0.7, examShare / (1 + futurePressure))) : ordinary
        // At several days of overdue work, protect a first admission but
        // reserve the remaining capacity for stabilizing the existing scope.
        let backlog = load[0] / capacity
        let failures = recall.values.filter { $0.forward.lastDelayedCorrect == false || $0.reverse.lastDelayedCorrect == false }.count
        let failureRate = Double(failures) / Double(max(1, recall.count))
        let admissionShare = newShare / max(1, backlog * failureRate)
        let weights: [Goal: Double] = [
            .examReview: 1 - admissionShare, .examNew: admissionShare,
            .review: (1 - admissionShare) * (queues[.examReview] == nil ? 1 : 0.25),
            .new: admissionShare * (queues[.examNew] == nil ? 1 : 0.25),
            .diagnostic: 0.1
        ]
        for goal in Goal.allCases where goal != .new {
            queues[goal]?.sort {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.cost < $1.cost
            }
        }
        let goals = Goal.allCases.filter { queues[$0] != nil }
        var spent = Array(repeating: 0.0, count: Goal.allCases.count)
        var positions = Array(repeating: 0, count: Goal.allCases.count)
        var remaining = budget
        var result: [Decision] = []
        var deferred: [Decision] = []
        var omitted: Set<Goal> = []
        var admitted = 0.0
        // A fractional share can be smaller than one question. Protect one
        // affordable check, then apply the regular share to further checks.
        let reserve = queues[.diagnostic]?.first { $0.cost <= budget }?.cost ?? 0
        while true {
            var next: Goal?
            var least = Double.infinity
            for goal in goals {
                let position = positions[goal.rawValue]
                guard let queue = queues[goal], position < queue.count else { continue }
                let used = spent[goal.rawValue]
                let lowPriority = goal == .later ||
                    (goal == .diagnostic && used > 0 && used + queue[position].cost > budget * 0.1)
                let crowded = goal == .new && used > 0 && (admitted + projected[1] > capacity ||
                    admitted * 4 > (1 - futurePressure) * 14 * capacity)
                let service = crowded ? Double.greatestFiniteMagnitude :
                    (lowPriority ? Double.greatestFiniteMagnitude / 2 : used / (weights[goal] ?? 1))
                if service < least {
                    next = goal
                    least = service
                }
            }
            guard var goal = next else { break }
            var item = queues[goal]![positions[goal.rawValue]]
            var seconds = item.cost
            if goal == .new {
                seconds = remaining < estimates.minimum ? .infinity : cost(item.id)
            }
            if reserve > 0, spent[Goal.diagnostic.rawValue] == 0, remaining - seconds < reserve {
                goal = .diagnostic
                item = queues[goal]![positions[goal.rawValue]]
                seconds = item.cost
            }
            positions[goal.rawValue] += 1
            if seconds <= remaining {
                if goal == .new || goal == .examNew { admitted += seconds }
                remaining -= seconds
                spent[goal.rawValue] += seconds
                result.append(Decision(id: item.id, reason: item.reason, load: reviewLoad))
            } else {
                omitted.insert(goal)
                let tradeoff = peak >= 0.85 && goal == .new ? "未來複習負荷高" : "今日剩餘時間不足"
                deferred.append(Decision(id: item.id, reason: "\(tradeoff)，延後\(item.reason)", load: reviewLoad))
            }
        }
        guard !omitted.isEmpty else { return result }
        let tradeoff = goals.filter(omitted.contains).map(\.name).joined(separator: "、")
        return result.map {
            Decision(id: $0.id, reason: "\($0.reason)；時間有限，延後部分\(tradeoff)", load: reviewLoad)
        } + deferred
    }
}
