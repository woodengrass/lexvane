import Foundation

enum StudyPhase: String, Codable, Sendable {
    case recall, reading, example, waiting, choosing, feedback, correction
}

struct TimeSlice: Codable, Equatable, Sendable {
    let id: UUID
    let day: StudyDay
    let phase: StudyPhase
    let seconds: Double
    let uncertain: Bool
}

extension TimeSlice {
    init(id: UUID, day: Date, phase: StudyPhase, seconds: Double, uncertain: Bool) {
        self.init(id: id, day: StudyDay(start: day, offset: 0), phase: phase, seconds: seconds, uncertain: uncertain)
    }
}

struct DurationEstimate: Codable, Equatable, Sendable {
    enum Display: String, Codable, Sendable { case answerOnly, standard, usage, options }

    let version: Int
    var entryID: String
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

struct DurationErrors: Codable, Equatable, Sendable {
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

struct DurationModel: Codable, Equatable, Sendable {
    private(set) var errors = DurationErrors()
    private var minimumPace = 1.0

    // Even the shortest answer-only card has a seed above five seconds. Every
    // pace prediction blends the prior with a winsorized mean of observed paces.
    var minimumSeconds: Double { 5 * minimumPace }

    private enum Group: Hashable, Codable {
        case person
        case activity(Exercise.Mode)
        case direction(Exercise.Mode, Exercise.Direction)
        case display(Exercise.Mode, Exercise.Direction, DurationEstimate.Display, Bool)
        case length(Exercise.Mode, Exercise.Direction, Int, Int)
        case sense(String, Exercise.Mode, Exercise.Direction)
    }

    // Planning sums estimates, so cache a robust mean instead of summing
    // upper quantiles. See Lexvane/mixed-duration-estimates.adr.md
    private struct Window: Codable, Equatable {
        private struct Sample: Codable, Equatable {
            let value: Double
            let step: Int
        }
        private static let weights = (0..<200).map { pow(0.97, Double($0)) }
        private var sorted: [Sample] = []
        private var step = 0
        private var mean = 0.0
        private var consistency = 0.0

        init() {}

        // Most per-sense windows are empty or contain one observation.
        // Avoid keyed sample objects while retaining their exact order and weights.
        init(from decoder: Decoder) throws {
            var fields = try decoder.unkeyedContainer()
            if fields.isAtEnd { return }
            step = try fields.decode(Int.self)
            mean = try fields.decode(Double.self)
            consistency = try fields.decode(Double.self)
            while !fields.isAtEnd {
                let value = try fields.decode(Double.self)
                let index = try fields.decode(Int.self)
                guard index >= 0, index < step, step - index <= Self.weights.count else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                sorted.append(Sample(value: value, step: index))
            }
        }

        func encode(to encoder: Encoder) throws {
            var fields = encoder.unkeyedContainer()
            guard !sorted.isEmpty else { return }
            try fields.encode(step)
            try fields.encode(mean)
            try fields.encode(consistency)
            for sample in sorted {
                try fields.encode(sample.value)
                try fields.encode(sample.step)
            }
        }

        mutating func add(_ value: Double) {
            let limit = Self.weights.count
            if step >= limit {
                sorted.removeAll { $0.step == step - limit }
            }
            let index = sorted.firstIndex { $0.value > value } ?? sorted.count
            sorted.insert(Sample(value: value, step: step), at: index)
            // Winsorize the outer 10% of recent weight on each side.
            let weight = (1 - 0.97 * Self.weights[sorted.count - 1]) / 0.03
            let tail = weight * 0.1
            var cumulative = 0.0, sum = 0.0, lower = 0.0, upper = 0.0
            for item in sorted {
                let next = cumulative + Self.weights[step - item.step]
                if cumulative < tail && next >= tail { lower = item.value }
                if cumulative < weight - tail && next >= weight - tail { upper = item.value }
                let middle = min(next, weight - tail) - max(cumulative, tail)
                sum += max(0, middle) * item.value
                cumulative = next
            }
            mean = (sum + tail * (lower + upper)) / weight
            consistency = upper > 0 ? lower / upper : 1
            step += 1
        }

        func predict(_ prior: Double, individual: Bool = false) -> Double {
            let n = Double(sorted.count)
            // Consistent repeats of this exact sense and direction progressively
            // retire the group prior. One observation still has ordinary weight.
            let strength = individual ? 30 / (1 + max(0, n - 1) * consistency) : 30
            // The same first observation reaches every level. Limit its
            // influence, then relax the bound as corroborating samples arrive.
            let shift = n / (n + strength) * (mean - prior)
            return prior + min(shift, prior * n / strength)
        }
    }

    private struct Rate: Codable, Equatable {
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

    private struct Bucket: Codable, Equatable {
        var pace = Window()
        var mistakes = Rate()
        var correction = Window()
        var early = Rate()
        var manualWait = Window()
    }

    private var buckets: [Group: Bucket] = [:]
    func checkpoint() throws -> Data { try StudyCheckpoint.encode(self, splitting: \.buckets) }
    static func restored(from data: Data) throws -> Self { try StudyCheckpoint.decode(data, splitting: \.buckets) }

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
        return predict(entryID: exercise.entry.id, mode: exercise.mode, direction: exercise.direction,
                       prompt: prompt, answer: answer, first: first, detail: detail, delay: delay, feedbackMS: feedbackMS)
    }

    func predict(entryID: String, mode: Exercise.Mode, direction: Exercise.Direction, prompt: Int, answer: Int,
                 first: Bool, detail: CardDetail, delay: Int, feedbackMS: Int) -> DurationEstimate {
        let card = mode == .card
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
        for group in buckets.isEmpty ? [] : groups(mode, direction, display, first, prompt, answer, entryID) {
            guard let bucket = buckets[group] else { continue }
            if case .sense = group {
                pace = bucket.pace.predict(pace, individual: true)
            } else {
                pace = bucket.pace.predict(pace)
            }
            if !card {
                mistake = bucket.mistakes.predict(mistake)
                correction = bucket.correction.predict(correction)
            }
            if mode == .delayed {
                early = bucket.early.predict(early)
                wait = bucket.manualWait.predict(wait)
            }
        }
        let waiting = mode == .delayed ? Double(delay) * (1 - early) + min(wait, Double(delay)) * early : 0
        let animation = card ? 0 : (1 - mistake) * Double(feedbackMS) / 1000
        // Reserve short teaching time even for a quick dismissal. A later
        // scheduled retry is a separate presentation with its own estimate.
        let remediation = card ? 0 : mistake * max(5, correction)
        let seconds = seed * pace + waiting + animation + remediation
        return DurationEstimate(version: 2, entryID: entryID, mode: mode,
                                direction: direction, first: first, display: display,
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
        minimumPace = min(minimumPace, active / estimate.seed)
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
