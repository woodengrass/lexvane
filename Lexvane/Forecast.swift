import Foundation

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
        policy = session.policy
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
            let exercise: Exercise
            if let direction = queue.retries[id] ?? queue.priority[id] ?? queue.nextPriority[id] {
                exercise = Exercise(entry: word, mode: .card, direction: direction, options: [])
            } else {
                exercise = planner.exercise(entry: word, catalog: catalog, step: step + offset, policy: policy,
                                            paused: paused, memory: memory, at: start, diagnostic: diagnostics.contains(id))
            }
            let first = lastStep[id] == nil
            let detail = exercise.mode == .card ? queue.cardHistory.detail(word, first: first) : .standard
            costs[id] = durations.predict(exercise, first: first, detail: detail, delay: policy.choiceDelaySeconds,
                                          feedbackMS: policy.correctFeedbackMilliseconds).seconds
        }
        let decisions = planner.decisions(words: words, memory: memory, exams: exams, diagnostics: diagnostics,
                                          seen: lastStep.mapValues { step - $0 }, at: start,
                                          budget: max(0, today - spent), costs: costs)
        plan.reorder(&ids, startingAt: queue.shown == nil ? 0 : 1,
                     fixed: Set(queue.retries.keys).union(queue.priority.keys), decisions: decisions)
        return (ids, decisions.first?.load)
    }

    func simulate(usualPaceOnly: Bool = false) throws -> [Scenario] {
        try Task.checkCancellation()
        let entries = Dictionary(uniqueKeysWithValues: words.map { ($0.id, $0) })
        // StudySession stores exams in deadline order. A later exam can take over mid-session.
        var deadlines: [String: [Date]] = [:]
        for exam in exams where exam.isActive(at: start) {
            for item in exam.items {
                try Task.checkCancellation()
                if let id = item.wordID { deadlines[id, default: []].append(exam.deadline) }
            }
        }
        let planner = LearningPlanner(explain: false)
        let scope = PlanningCosts.Scope(words)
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
                if queue.unrevealedExtraCard { model.expose(id, at: start) }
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
                func question(_ word: StudyWord, step: Int, unique: Bool = true) -> (exercise: Exercise, seconds: Double) {
                    let exercise: Exercise
                    let first = unique && last[word.id] == nil
                    let detail: CardDetail
                    if unique, let direction = pending[word.id] {
                        exercise = Exercise(entry: word, mode: .card, direction: direction, options: [])
                        detail = queue.cardHistory.detail(word, first: false)
                    } else {
                        exercise = planner.exercise(entry: word, catalog: catalog, step: step, policy: policy,
                                                    paused: paused, memory: model, at: date, diagnostic: diagnostic.contains(word.id))
                        detail = first && exercise.mode == .card && word.firstUsage != nil ? word.usageDetail() : .standard
                    }
                    let estimate = durations.predict(exercise, first: first, detail: detail, delay: policy.choiceDelaySeconds,
                                                     feedbackMS: policy.correctFeedbackMilliseconds)
                    return (exercise, estimate.seconds)
                }
                while budget > 0 && quota > 0 {
                    let order: [String]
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
                        let costs = PlanningCosts(words: words, scope: scope, minimum: durations.minimumSeconds) { position, word in
                            if pending[word.id] != nil { return question(word, step: index + position).seconds }
                            let first = last[word.id] == nil
                            return planner.estimatedSeconds(entry: word, catalog: catalog, step: index + position,
                                policy: policy, paused: paused, memory: model, at: date,
                                diagnostic: diagnostic.contains(word.id), durations: durations, first: first,
                                cardDetail: first && word.firstUsage != nil ? word.usageDetail() : .standard)
                        }
                        let decisions = planner.decisions(words: words, memory: model, exams: exams, diagnostics: diagnostic,
                                                          seen: last.mapValues { index - $0 }, at: date, budget: budget, estimates: costs)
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
                            guard let word = entries[id] else { break }
                            let unique = quota < order.count
                            let position = index + quota - (shown == nil ? 0 : 1)
                            let estimate = (quota == 0 ? shown?.duration?.seconds : nil)
                                ?? question(word, step: position, unique: unique).seconds
                            guard plan.canBegin(remainingSeconds: remaining, estimatedSeconds: estimate) else { break }
                            remaining -= estimate
                            quota += 1
                        }
                    }
                    let before = quota
                    for id in order {
                        try Task.checkCancellation()
                        guard quota > 0, let entry = entries[id] else { break }
                        let activity: Exercise
                        let duration: Double
                        if let shown {
                            activity = shown.exercise
                            let estimate = shown.duration?.seconds ?? question(entry, step: index - 1).seconds
                            duration = max(0, estimate * slowdown - queue.elapsed)
                        } else {
                            let next = question(entry, step: index)
                            activity = next.exercise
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
                        if activity.mode == .card {
                            if shown == nil || !queue.revealed { model.expose(id, at: date) }
                        } else {
                            // Fixed draws keep scenario differences reproducible. Untested choices start at chance.
                            seed = seed &* 6364136223846793005 &+ 1442695040888963407
                            let draw = Double(seed >> 11) / 9_007_199_254_740_992
                            let status = model.status(id, direction: activity.direction, at: presentedAt)
                            let recall = status.probability ?? 0
                            let probability = recall + (1 - recall) / Double(activity.options.count)
                            let daysLeft = deadlines[id]?.first(where: { $0 > presentedAt }).map {
                                Int(ceil($0.timeIntervalSince(presentedAt) / 86400))
                            }
                            let eligible = shown == nil || (shown?.day.map(plan.localStart) == day && shown?.version == catalog.version
                                && date >= presentedAt && shown?.reviewGap != .revealed)
                            model.review(id, direction: activity.direction, correct: draw < probability,
                                         at: date, day: day, eligible: eligible, daysLeft: daysLeft,
                                         presentedAt: presentedAt, spacedAtPresentation: shown?.spacedAtPresentation,
                                         load: shown?.load ?? load, reviewGap: shown?.reviewGap, choices: activity.options.count)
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
                                  progress: exam.progress(memory: model, at: end, availableIDs: Set(entries.keys)),
                                  truncated: date < exam.deadline && !words.isEmpty)
            guard !result.truncated else { return result }
            for item in exam.items {
                try Task.checkCancellation()
                guard let id = item.wordID, let word = entries[id] else { continue }
                let directions: [Exercise.Direction] = [.englishToChinese, .chineseToEnglish]
                let needsReview = directions.contains { direction in
                    let state = model.status(id, direction: direction, at: end)
                    return state.lastDelayedCorrect != true || (state.probability ?? 0) < 0.9
                }
                guard needsReview else { continue }
                let exercise = planner.exercise(entry: word, catalog: catalog, step: index + result.gapCount,
                                                policy: policy, paused: paused, memory: model, at: end, diagnostic: false)
                result.gapCount += 1
                result.gapSeconds += durations.predict(exercise, first: last[id] == nil, detail: .standard,
                                                       delay: policy.choiceDelaySeconds,
                                                       feedbackMS: policy.correctFeedbackMilliseconds).seconds * slowdown
            }
            return result
        }
    }

}
