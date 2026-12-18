import Foundation

enum StudyPhase: String, Codable, Sendable {
    case recall, reading, example, waiting, choosing, feedback, correction
}

struct TimeSlice: Codable, Equatable, Sendable {
    let id: UUID
    let day: Date
    let phase: StudyPhase
    let seconds: Double
    let uncertain: Bool
}

struct DurationEstimate: Codable, Equatable, Sendable {
    enum Display: String, Codable, Sendable { case answerOnly, standard, usage, options }

    let version: Int
    let entryID: String
    let mode: Exercise.Mode
    let direction: Exercise.Direction
    let first: Bool
    let display: Display
    let promptLength: Int
    let answerLength: Int
    let exampleLength: Int
    let delay: Int
    let feedbackMS: Int
    let seed: Double
    let seconds: Double
    let remediationSeconds: Double
}

struct DurationErrors: Sendable {
    private(set) var count = 0
    private(set) var bias = 0.0 // Positive means overestimated.
    private(set) var mae = 0.0
    private(set) var fixedMAE = 0.0

    fileprivate mutating func record(predicted: Double, actual: Double) {
        count += 1
        let error = predicted - actual
        bias += (error - bias) / Double(count)
        mae += (abs(error) - mae) / Double(count)
        fixedMAE += (abs(8 - actual) - fixedMAE) / Double(count)
    }
}

struct DurationModel: Sendable {
    private(set) var errors = DurationErrors()

    private enum Group: Hashable {
        case person
        case activity(Exercise.Mode)
        case direction(Exercise.Mode, Exercise.Direction)
        case display(Exercise.Mode, Exercise.Direction, DurationEstimate.Display, Bool)
        case length(Exercise.Mode, Exercise.Direction, Int, Int)
        case sense(String, Exercise.Mode, Exercise.Direction)
    }

    // Cache the recent weighted P75 on writes. Forecasting only reads scalars,
    // even when evaluating every word in a large exam.
    private struct Window {
        private static let weights = (0..<200).map { pow(0.97, Double($0)) }
        private var sorted: [(value: Double, step: Int)] = []
        private var step = 0
        private var p75 = 0.0

        mutating func add(_ value: Double) {
            let limit = Self.weights.count
            if step >= limit {
                sorted.removeAll { $0.step == step - limit }
            }
            let index = sorted.firstIndex { $0.value > value } ?? sorted.count
            sorted.insert((value, step), at: index)
            var target = 0.75 * (1 - 0.97 * Self.weights[sorted.count - 1]) / 0.03
            for item in sorted {
                target -= Self.weights[step - item.step]
                if target <= 0 {
                    p75 = item.value
                    break
                }
            }
            step += 1
        }

        func predict(_ prior: Double) -> Double {
            let n = Double(sorted.count)
            // The same first observation reaches every level. Limit its
            // influence, then relax the bound as corroborating samples arrive.
            let shift = n / (n + 30) * (p75 - prior)
            return prior + min(shift, prior * n / 30)
        }
    }

    private struct Rate {
        private var weight = 0.0
        private var total = 0.0

        mutating func add(_ event: Bool) {
            weight = weight * 0.97 + 1
            total = total * 0.97 + (event ? 1 : 0)
        }

        func predict(_ prior: Double) -> Double {
            (total + prior * 30) / (weight + 30)
        }
    }

    private struct Bucket {
        var pace = Window()
        var mistakes = Rate()
        var correction = Window()
        var early = Rate()
        var manualWait = Window()
    }

    private var buckets: [Group: Bucket] = [:]

    private func groups(_ mode: Exercise.Mode, _ direction: Exercise.Direction, _ display: DurationEstimate.Display,
                        _ first: Bool, _ prompt: Int, _ answer: Int, _ id: String) -> [Group] {
        [.person, .activity(mode), .direction(mode, direction), .display(mode, direction, display, first),
         .length(mode, direction, prompt / 6, answer / 12), .sense(id, mode, direction)]
    }

    func predict(_ exercise: Exercise, first: Bool, detail: CardDetail, delay: Int, feedbackMS: Int) -> DurationEstimate {
        let card = exercise.mode == .card
        let prompt = exercise.prompt.count
        let answer = card ? exercise.label(for: exercise.entry).count
            : exercise.options.reduce(0) { $0 + exercise.label(for: $1).count }
        var display = DurationEstimate.Display.options
        var example = 0
        // policy-v1 seeds: 15s teaching, 8s review, 10s choice including
        // typical feedback. Normalize active work before sharing pace across tasks.
        var seed = 9.0
        if card {
            seed = first ? 15 : 8
            switch detail {
            case .answerOnly:
                display = .answerOnly
                seed *= 0.75
            case .standard:
                display = .standard
            case let .usage(english, translation):
                display = .usage
                example = english.count + (translation?.count ?? 0)
            }
        }
        seed += min(5, 0.08 * Double(prompt - 6) + 0.05 * Double(answer - (card ? 4 : 16)) + 0.04 * Double(example))

        var pace = 1.0, mistake = 0.1, correction = 5.0, early = 0.0, wait = Double(delay)
        for group in groups(exercise.mode, exercise.direction, display, first, prompt, answer, exercise.entry.id) {
            guard let bucket = buckets[group] else { continue }
            pace = bucket.pace.predict(pace)
            if !card {
                mistake = bucket.mistakes.predict(mistake)
                correction = bucket.correction.predict(correction)
            }
            if exercise.mode == .delayed {
                early = bucket.early.predict(early)
                wait = bucket.manualWait.predict(wait)
            }
        }
        let waiting = exercise.mode == .delayed ? Double(delay) * (1 - early) + min(wait, Double(delay)) * early : 0
        let animation = card ? 0 : (1 - mistake) * Double(feedbackMS) / 1000
        // Reserve short teaching time even for a quick dismissal. A later
        // scheduled retry is a separate presentation with its own estimate.
        let remediation = card ? 0 : mistake * max(5, correction)
        let seconds = seed * pace + waiting + animation + remediation
        return DurationEstimate(version: 1, entryID: exercise.entry.id, mode: exercise.mode,
                                direction: exercise.direction, first: first, display: display,
                                promptLength: prompt, answerLength: answer, exampleLength: example,
                                delay: delay, feedbackMS: feedbackMS, seed: seed,
                                seconds: seconds, remediationSeconds: remediation)
    }

    mutating func observe(_ estimate: DurationEstimate, slices: [TimeSlice], manual: Bool, correct: Bool?) {
        var active = 0.0, waiting = 0.0, correction = 0.0, total = 0.0
        for slice in slices where !slice.uncertain && slice.seconds.isFinite && slice.seconds > 0 {
            total += slice.seconds
            switch slice.phase {
            case .recall, .reading, .example, .choosing: active += slice.seconds
            case .waiting: waiting += slice.seconds
            case .correction: correction += slice.seconds
            case .feedback: break
            }
        }
        guard active > 0 else { return }
        errors.record(predicted: estimate.seconds, actual: total)
        for group in groups(estimate.mode, estimate.direction, estimate.display, estimate.first,
                            estimate.promptLength, estimate.answerLength, estimate.entryID) {
            buckets[group, default: Bucket()].pace.add(active / estimate.seed)
            if let correct, estimate.mode != .card {
                buckets[group, default: Bucket()].mistakes.add(!correct)
                if !correct && correction > 0 {
                    buckets[group, default: Bucket()].correction.add(correction)
                }
            }
            if estimate.mode == .delayed {
                buckets[group, default: Bucket()].early.add(manual)
                if manual { buckets[group, default: Bucket()].manualWait.add(waiting) }
            }
        }
    }
}
