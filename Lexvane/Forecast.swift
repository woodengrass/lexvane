import Foundation
import Synchronization

struct ForecastKey: Hashable {
    let generation: Int
    let day: Date

    init(session: StudySession) {
        generation = session.generation
        day = session.plan.day(containing: session.now())
    }
}

/// Snapshot on the UI thread; the worker never reads or writes a live session.
struct ExamForecast: Sendable {
    struct Scenario: Sendable {
        let title: String
        let seconds: Double
        let progress: ExamProgress
        let truncated: Bool
        var gapCount = 0
        var gapSeconds = 0.0

        var dailyTime: String {
            let (minutes, remainder) = Int(seconds.rounded()).quotientAndRemainder(dividingBy: 60)
            if minutes == 0 { return "\(remainder) 秒" }
            if remainder == 0 { return "\(minutes) 分鐘" }
            return "\(minutes) 分鐘 \(remainder) 秒"
        }
    }

    private let start: Date
    private let exam: StudyExam
    private let exams: [StudyExam]
    private let words: [StudyWord]
    private let catalog: Catalog
    private let planner: LearningPlanner
    private let policy: PracticePolicy
    private let plan: DailyPlan
    private let memory: MemoryModel
    private let durations: DurationModel
    private let step: Int
    private let lastStep: [String: Int]
    private let paused: Set<Exercise.QuestionID>
    private let diagnostics: Set<String>
    private let today: Double
    private let spent: Double
    private let queue: StudySession.ForecastQueue
    private let normal: Double
    private let recent: Double?

    init(session: StudySession, exam: StudyExam) {
        start = session.now()
        self.exam = exam
        exams = session.exams
        words = session.enrolledWords
        catalog = session.catalog
        var planner = session.practicePlanner(at: start)
        planner.explain = false
        self.planner = planner
        policy = session.planningPolicy(at: start)
        plan = session.plan
        memory = session.memory
        durations = session.durations
        step = session.step
        lastStep = session.lastRegularStep
        paused = session.paused
        diagnostics = session.diagnosticIDs
        today = Double(session.dailyMinutes) * 60
        spent = session.spentSeconds
        queue = session.forecastQueue(at: start)
        normal = Double(session.normalMinutes) * 60
        recent = session.recentDailySeconds
    }

    func run() async throws -> Scenario? {
        let worker = Task.detached(priority: .utility) { try simulate(usualPaceOnly: true).first }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func currentOrder(using planner: LearningPlanner) throws -> (ids: [String]?, load: Double?) {
        guard let remaining = queue.remaining else { return (nil, nil) }
        var ids = remaining.map(\.id)
        guard queue.needsReorder, !ids.isEmpty else { return (ids, queue.load) }
        // A saved exam changes today's ranking before any scenario-specific time limit applies.
        var costs: [String: Double] = [:]
        for (offset, word) in words.enumerated() {
            try Task.checkCancellation()
            let id = word.id
            let first = lastStep[id] == nil
            if let direction = queue.retries[id] ?? queue.priority[id] ?? queue.nextPriority[id] {
                let exercise = Exercise(entry: word, mode: .card, direction: direction, options: [])
                costs[id] = durations.predict(exercise, first: first, detail: queue.cardHistory.detail(word, first: first),
                                              delay: policy.choiceDelaySeconds, feedbackMS: policy.correctFeedbackMilliseconds).seconds
            } else {
                costs[id] = planner.estimatedSeconds(entry: word, catalog: catalog, step: step + offset,
                    policy: policy, paused: paused, memory: memory, at: start, diagnostic: diagnostics.contains(id),
                    durations: durations, first: first, cardDetail: queue.cardHistory.detail(word, first: first))
            }
        }
        let decisions = planner.decisions(words: words, memory: memory, exams: exams, diagnostics: diagnostics,
                                          seen: lastStep.mapValues { step - $0 }, at: start,
                                          budget: max(0, today - spent), costs: costs)
        plan.reorder(&ids, startingAt: queue.shown == nil ? 0 : 1,
                     fixed: Set(queue.retries.keys).union(queue.priority.keys), decisions: decisions)
        return (ids, decisions.first?.load)
    }

    private struct PlanInput: Sendable {
        let memory: MemoryModel
        let last: [String: Int]
        let pending: [String: Exercise.Direction]
        let diagnostics: Set<String>
        let date: Date
        let step: Int
    }

    private func forecastQuestion(_ word: StudyWord, step: Int, memory: borrowing MemoryModel, at date: Date,
                                  pending direction: Exercise.Direction?, diagnostic: Bool, first: Bool,
                                  recall: LearningPlanner.Recall? = nil, lengths: LearningPlanner.TextLengths,
                                  detail: @autoclosure () -> CardDetail) -> LearningPlanner.EstimatedQuestion {
        if let direction {
            let exercise = Exercise(entry: word, mode: .card, direction: direction, options: [])
            let estimate = durations.predict(exercise, first: first, detail: queue.cardHistory.detail(word, first: false),
                delay: policy.choiceDelaySeconds, feedbackMS: policy.correctFeedbackMilliseconds)
            return .init(mode: .card, direction: direction, choiceCount: 0, seconds: estimate.seconds)
        }
        return planner.estimatedQuestion(entry: word, catalog: catalog, step: step,
            policy: policy, paused: paused, memory: memory, at: date,
            diagnostic: diagnostic, durations: durations, first: first, scheduledRecall: recall,
            textLengths: lengths, cardDetail: first ? detail() : .standard)
    }

    private func planQuestion(_ word: StudyWord, position: Int, input: borrowing PlanInput,
                              recall: LearningPlanner.Recall?, lengths: LearningPlanner.TextLengths,
                              detail: @autoclosure () -> CardDetail) -> LearningPlanner.EstimatedQuestion {
        forecastQuestion(word, step: input.step + position, memory: input.memory, at: input.date,
                         pending: input.pending[word.id], diagnostic: input.diagnostics.contains(word.id),
                         first: input.last[word.id] == nil, recall: recall, lengths: lengths, detail: detail())
    }

    private final class CostBatches: Sendable {
        let values = Mutex([(Int, [PlanningCosts.Prepared])]())
    }

    private func examCosts(_ positions: [Int], input: PlanInput, lengths: [LearningPlanner.TextLengths],
                           details: [CardDetail]) throws -> [PlanningCosts.Prepared?] {
        let batches = CostBatches()
        // The estimates read a frozen day. Keep aggregation and ranking on the
        // forecast worker so summation, ties and budget updates stay in order.
        let workers = 4
        let batchSize = (positions.count + workers - 1) / workers
        DispatchQueue.global(qos: .utility).sync {
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                let first = worker * batchSize
                let last = min(first + batchSize, positions.count)
                let costs = positions[first..<last].map { position in
                    let word = words[position]
                    let recall = LearningPlanner.Recall(known: word.id, seen: input.last[word.id] != nil,
                        diagnostics: input.diagnostics, memory: input.memory, at: input.date)
                    let estimate = planQuestion(word, position: position, input: input, recall: recall,
                                               lengths: lengths[position], detail: details[position])
                    return PlanningCosts.Prepared(recall: recall, seconds: estimate.seconds)
                }
                batches.values.withLock { $0.append((first, costs)) }
            }
        }
        try Task.checkCancellation()
        var costs = [PlanningCosts.Prepared?](repeating: nil, count: words.count)
        for (first, batch) in batches.values.withLock({ $0 }) {
            for (offset, value) in batch.enumerated() { costs[positions[first + offset]] = value }
        }
        return costs
    }

    func simulate(usualPaceOnly: Bool = false) throws -> [Scenario] {
        try Task.checkCancellation()
        // StudySession stores exams in deadline order. A later exam can take over mid-session.
        var deadlines: [String: [Date]] = [:]
        for exam in exams where exam.isActive(at: start) {
            for item in exam.items {
                try Task.checkCancellation()
                if let id = item.wordID { deadlines[id, default: []].append(exam.deadline) }
            }
        }
        let scope = PlanningCosts.Scope(words)
        let lengths = words.map(LearningPlanner.TextLengths.init)
        let examScopes = exams.map { LearningPlanner.ExamScope($0, scope: scope) }
        let available = Set(scope.ids)
        // First-card text is immutable across all simulated days and scenarios.
        var details = [CardDetail?](repeating: nil, count: words.count)
        let parallelDetails = examScopes.contains { $0.positions.count >= 768 }
            ? words.map { $0.firstUsage == nil ? CardDetail.standard : $0.usageDetail() } : []
        func firstDetail(_ position: Int, _ word: StudyWord) -> CardDetail {
            if !parallelDetails.isEmpty { return parallelDetails[position] }
            if let value = details[position] { return value }
            let value = word.firstUsage == nil ? CardDetail.standard : word.usageDetail()
            details[position] = value
            return value
        }
        let current = try currentOrder(using: planner)
        let pace = min(normal, recent ?? normal * 0.5)
        let scenarios = [("平常設定", normal, 1.0),
                         (recent == nil ? "假設只用一半時間" : "近期投入（以設定為限）", pace, 1.0),
                         ("保守估計", pace * 0.5, 1.25)]
        return try scenarios.prefix(usualPaceOnly ? 1 : scenarios.count).map { title, seconds, slowdown in
            var model = memory
            model.simulation = true
            var last = lastStep
            var index = step
            var date = start
            var day = plan.day(containing: date)
            let offset = min(start.timeIntervalSince(day), 14 * 3600)
            var seed: UInt64 = 42
            var diagnostic = diagnostics
            var recentWords = queue.recentWords
            var pending = queue.priority.merging(queue.retries) { _, retry in retry }
            var retries = Set(queue.retries.keys)
            var deferred = queue.nextPriority
            var shown = queue.shown
            if let id = queue.submittedOrExtra {
                // An unfinished extra card is revealed before regular practice, outside its quota.
                if queue.unrevealedExtraCard { model.practice(id, at: start) }
                policy.recordRecent(id, in: &recentWords)
                pending.removeValue(forKey: id)
                retries.remove(id)
            }
            for number in 0..<90 {
                guard date < exam.deadline, !words.isEmpty else { break }
                try Task.checkCancellation()
                let nextDay = plan.day(containing: day.addingTimeInterval(26 * 3600))
                let allowance = number == 0 ? today * (seconds / normal) - spent : seconds
                var budget = min(allowance, min(exam.deadline, nextDay).timeIntervalSince(date))
                var quota = number == 0 ? queue.remainingCount : Int.max
                var remaining = number == 0 ? current.ids : nil
                var continuing = remaining != nil
                func question(_ word: StudyWord, position: Int, step: Int,
                              unique: Bool = true) -> LearningPlanner.EstimatedQuestion {
                    forecastQuestion(word, step: step, memory: model, at: date,
                                     pending: unique ? pending[word.id] : nil, diagnostic: diagnostic.contains(word.id),
                                     first: unique && last[word.id] == nil, lengths: lengths[position],
                                     detail: firstDetail(position, word))
                }
                while budget > 0 && quota > 0 {
                    var order: [String]
                    let load: Double?
                    if let ids = remaining, !ids.isEmpty {
                        order = ids
                        remaining = nil
                        load = current.load
                    } else {
                        // Only a new schedule promotes deferred cards and unspent retry slots.
                        pending.merge(deferred) { existing, _ in existing }
                        deferred.removeAll()
                        retries.removeAll()
                        try Task.checkCancellation()
                        let input = PlanInput(memory: model, last: last, pending: pending, diagnostics: diagnostic,
                                              date: date, step: index)
                        let parallelScope = examScopes.first { $0.deadline > date && $0.positions.count >= 768 }
                        let precomputed = try parallelScope.map {
                            try examCosts($0.positions, input: input, lengths: lengths, details: parallelDetails)
                        }
                        let costs = PlanningCosts(words: words, scope: scope, minimum: durations.minimumSeconds,
                                                  prepared: precomputed ?? []) { position, word, recall in
                            planQuestion(word, position: position, input: input, recall: recall,
                                             lengths: lengths[position], detail: firstDetail(position, word)).seconds
                        }
                        let decisions = planner.decisions(memory: model, examScopes: examScopes, diagnostics: diagnostic,
                                                          seen: last, step: index, at: date, budget: budget, estimates: costs)
                        load = decisions.first?.load
                        let skip = number == 0 && !continuing ? queue.submittedOrExtra : nil
                        let scheduled = plan.scheduledOrder(words: words, decisions: decisions, pending: Set(pending.keys),
                                                            presented: shown?.exercise.entry.id ?? skip, continuing: continuing,
                                                            recentWords: recentWords)
                        order = skip == nil ? scheduled : Array(scheduled.dropFirst())
                        continuing = true
                        if skip != nil && order.isEmpty { continue }
                    }
                    if quota == Int.max {
                        // Freeze the day's planned mix before simulating any responses, as in StudySession.
                        quota = 0
                        var remaining = budget
                        while !order.isEmpty {
                            try Task.checkCancellation()
                            let id = order[quota % order.count]
                            guard let wordPosition = scope.positions[id] else { break }
                            let unique = quota < order.count
                            let position = index + quota - (shown == nil ? 0 : 1)
                            let estimate = (quota == 0 ? shown?.duration?.seconds : nil)
                                ?? question(words[wordPosition], position: wordPosition, step: position, unique: unique).seconds
                            guard plan.canBegin(remainingSeconds: remaining, estimatedSeconds: estimate) else { break }
                            remaining -= estimate
                            quota += 1
                        }
                    }
                    let before = quota
                    for slot in order.indices {
                        let id = order[slot]
                        try Task.checkCancellation()
                        guard quota > 0, let wordPosition = scope.positions[id] else { break }
                        let entry = words[wordPosition]
                        let mode: Exercise.Mode
                        let direction: Exercise.Direction
                        let choices: Int
                        let duration: Double
                        if let shown {
                            mode = shown.exercise.mode
                            direction = shown.exercise.direction
                            choices = shown.exercise.options.count
                            let estimate = shown.duration?.seconds
                                ?? question(entry, position: wordPosition, step: index - 1).seconds
                            duration = max(0, estimate * slowdown - queue.elapsed)
                        } else {
                            let next = question(entry, position: wordPosition, step: index)
                            mode = next.mode
                            direction = next.direction
                            choices = next.choiceCount
                            duration = next.seconds * slowdown
                        }
                        // An open question can already have used its entire estimate.
                        guard shown != nil ? budget >= duration : plan.canBegin(remainingSeconds: budget, estimatedSeconds: duration) else {
                            budget = 0
                            break
                        }
                        let presentedAt = shown?.date ?? date
                        date.addTimeInterval(duration)
                        budget -= duration
                        quota -= 1
                        // Presentation already advanced the live step. Spaced retries aren't regular reviews.
                        if shown == nil {
                            index += 1
                            if !retries.contains(id) { last[id] = index }
                        }
                        pending.removeValue(forKey: id)
                        retries.remove(id)
                        diagnostic.remove(id)
                        policy.recordRecent(id, in: &recentWords)
                        if mode == .card {
                            if shown == nil || !queue.revealed { model.practice(id, at: date) }
                        } else {
                            // Fixed draws keep scenario differences reproducible. Untested choices start at chance.
                            seed = seed &* 6364136223846793005 &+ 1442695040888963407
                            let draw = Double(seed >> 11) / 9_007_199_254_740_992
                            let status = model.status(id, direction: direction, at: presentedAt)
                            let recall = status.probability ?? 0
                            let probability = recall + (1 - recall) / Double(choices)
                            let daysLeft = deadlines[id]?.first(where: { $0 > presentedAt }).map {
                                Int(ceil($0.timeIntervalSince(presentedAt) / 86400))
                            }
                            let eligible = shown == nil || (shown?.day.map(plan.localStart) == day && shown?.version == catalog.version
                                && date >= presentedAt && shown?.reviewGap != .revealed)
                            let correct = draw < probability
                            var correction: String?
                            if !correct {
                                // Use the actual presented alternatives, including a resumed
                                // question from a previous catalog or a different scope.
                                let q = shown?.exercise ?? Exercise.make(entry: entry, words: catalog.words, step: index - 1,
                                    choiceCount: choices, paused: paused, mode: mode, direction: direction, cache: catalog.optionCache,
                                    scope: planner.candidates?.snapshot(memory: model, at: presentedAt))
                                let wrong = q.options.filter { $0.id != id }
                                correction = wrong[Int(seed % UInt64(wrong.count))].id
                            }
                            model.review(id, direction: direction, correct: correct,
                                         at: date, day: day, eligible: eligible, daysLeft: daysLeft,
                                         presentedAt: presentedAt, spacedAtPresentation: shown?.spacedAtPresentation,
                                         load: shown?.load ?? load, timing: shown.map { .recorded($0.reviewGap) } ?? .infer,
                                         choices: choices)
                            if let correction {
                                model.practice(correction, at: date)
                                plan.deferCorrection(correction, in: &order, next: slot + 1, key: \.self) { pending[$0] != nil }
                            }
                        }
                        shown = nil
                    }
                    if before == quota { break }
                }
                day = nextDay
                date = day.addingTimeInterval(offset)
            }
            let end = min(date, exam.deadline)
            var result = Scenario(title: title, seconds: seconds,
                                  progress: exam.progress(memory: model, at: end, availableIDs: available),
                                  truncated: date < exam.deadline && !words.isEmpty)
            guard !result.truncated else { return result }
            for item in exam.items {
                try Task.checkCancellation()
                guard let id = item.wordID, let wordPosition = scope.positions[id] else { continue }
                let directions: [Exercise.Direction] = [.englishToChinese, .chineseToEnglish]
                let needsReview = directions.contains { direction in
                    let state = model.status(id, direction: direction, at: end)
                    return state.lastDelayedCorrect != true || (state.probability ?? 0) < 0.9
                }
                guard needsReview else { continue }
                result.gapSeconds += planner.estimatedSeconds(entry: words[wordPosition], catalog: catalog, step: index + result.gapCount,
                    policy: policy, paused: paused, memory: model, at: end, diagnostic: false, durations: durations,
                    first: last[id] == nil, cardDetail: .standard) * slowdown
                result.gapCount += 1
            }
            return result
        }
    }

}
