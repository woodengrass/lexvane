import Foundation

// FSRS-6, fsrs-rs v6.6.2 (BSD-3-Clause), src/{model,inference,simulation}.rs
// https://github.com/open-spaced-repetition/fsrs-rs/tree/6088949b99d44f46f5328fd7289d209b9a842b68
struct FSRS6: Sendable {
    enum Grade: Int { case again = 1, hard, good, easy }
    struct State: Codable, Equatable, Sendable {
        let stability: Double
        let difficulty: Double
    }

    static let baseline = FSRS6([
        0.212, 1.2931, 2.3065, 8.2956, 6.4133, 0.8334, 3.0194, 0.001, 1.8722, 0.1666,
        0.796, 1.4835, 0.0614, 0.2629, 1.6483, 0.6014, 1.8729, 0.5425, 0.0912, 0.0658, 0.1542
    ])
    let weights: [Double]
    private let decay: Double
    private let factor: Double
    private let initialDifficulties: [Double]
    private let shortScales: [Double]
    private let lapseDivisor: Double
    private let growth: Double

    private init(_ weights: [Double]) {
        self.weights = weights
        decay = -weights[20]
        factor = expm1(log(0.9) / decay)
        initialDifficulties = (1...4).map { weights[4] - exp(weights[5] * (Double($0) - 1)) + 1 }
        shortScales = (1...4).map { exp(weights[17] * (Double($0) - 3 + weights[18])) }
        lapseDivisor = exp(weights[17] * weights[18])
        growth = exp(weights[8])
    }

    // Separate successful spacing from lapse recovery; sparse validation still
    // has to beat the unchanged baseline on future answers.
    static let models: [FSRS6] = [1.0, 0.96, 1.04, 0.98, 1.02].flatMap { initial in
        [(0.0, 0.0), (-0.035, -0.035), (0.035, 0.035), (-0.18, -0.18), (0.18, 0.18),
         (-0.07, 0.07), (0.07, -0.07), (0, -0.1), (0, 0.1)].map { growth, recovery in
            var w = baseline.weights
            w[0] *= initial
            w[2] *= initial
            w[8] += growth
            w[11] *= exp(recovery)
            return FSRS6(w)
        }
    }

    func probability(stability: Double, days: Double) -> Double? {
        guard stability.isFinite, stability > 0, days.isFinite, days >= 0 else { return nil }
        return pow(1 + days / stability * factor, decay)
    }

    func interval(stability: Double, target: Double) -> Double? {
        guard stability.isFinite, stability > 0, target > 0, target < 1 else { return nil }
        let result = stability * expm1(log(target) / decay) / factor
        return result.isFinite ? result : nil
    }

    func recognition(_ old: State?, correct: Bool, days: Double, recall: Double?, chance: Double) -> State {
        guard correct && chance > 0 else { return step(old, grade: correct ? .good : .again, days: days)! }
        return recognitionOutcomes(old, days: days, recall: recall, chance: chance).correct
    }

    func recognitionOutcomes(_ old: State?, days: Double, recall: Double?, chance: Double)
        -> (correct: State, incorrect: State) {
        let reviewed = old.flatMap { probability(stability: $0.stability, days: days) }
        let next = step(old, grade: .good, days: days, probability: reviewed)!
        let lapse = step(old, grade: .again, days: days, probability: reviewed)!
        // P(recalled | correct). Start with even odds until a prior exists.
        let p = recall ?? 0.5
        let credit = p / (p + (1 - p) * chance)
        return (State(stability: lapse.stability + credit * (next.stability - lapse.stability),
                      difficulty: lapse.difficulty + credit * (next.difficulty - lapse.difficulty)), lapse)
    }

    func step(_ previous: State?, grade: Grade, days: Double) -> State? {
        step(previous, grade: grade, days: days, probability: nil)
    }

    private func step(_ previous: State?, grade: Grade, days: Double, probability recalled: Double?) -> State? {
        guard days.isFinite, days >= 0 else { return nil }
        let w = weights
        let rating = Double(grade.rawValue)
        let gradeIndex = grade.rawValue - 1
        guard let previous else {
            return State(stability: w[gradeIndex], difficulty: min(10, max(1, initialDifficulties[gradeIndex])))
        }
        let s = previous.stability, d = previous.difficulty
        guard (0.001...36500).contains(s), (1...10).contains(d),
              let r = recalled ?? probability(stability: s, days: days) else { return nil }
        let stability: Double
        if days == 0 {
            let scale = shortScales[gradeIndex] * pow(s, -w[19])
            stability = s * (grade == .again ? scale : max(1, scale))
        } else if grade == .again {
            let lapse = w[11] * pow(d, -w[12]) * (pow(s + 1, w[13]) - 1) * exp((1 - r) * w[14])
            stability = min(lapse, s / lapseDivisor)
        } else {
            let bonus = grade == .hard ? w[15] : (grade == .easy ? w[16] : 1)
            let gain = growth * (11 - d) * pow(s, -w[9]) * expm1((1 - r) * w[10])
            stability = s * (1 + gain * bonus)
        }
        let damped = d - (10 - d) * w[6] * (rating - 3) / 9
        let difficulty = damped + w[7] * (initialDifficulties[3] - damped)
        return State(stability: min(36500, max(0.001, stability)), difficulty: min(10, max(1, difficulty)))
    }
}

struct MemoryStatus: Sendable {
    let probability: Double?
    let due: Date?
    let delayedSuccesses: Int
    let lastDelayedCorrect: Bool?
    let lastReview: Date?
    let label: String
    let lastExposure: Date?
}

struct MemoryKey: Hashable, Codable, Sendable {
    let id: String
    let direction: Exercise.Direction
}

/// Ordered from least to most spacing. No original exposure time is needed.
enum ReviewGap: Codable, Sendable, Comparable {
    case revealed, tooSoon, short, days(Double)

    init(shown: Date, exposure: Date) {
        let seconds = shown.timeIntervalSince(exposure)
        if seconds <= 0 { self = .revealed }
        else if seconds < 600 { self = .tooSoon }
        else if seconds < 86400 { self = .short }
        else { self = .days(floor(seconds / 86400)) }
    }
}

struct MemoryModel: Codable, Equatable, Sendable {
    // Only the disposable checkpoint contains the candidate vectors. Preserve
    // Double bits and model order without 45 keyed JSON objects per direction.
    private struct ModelStates: Codable, Equatable, Sendable {
        let values: [FSRS6.State]
        private var steps: Data?

        // For lightly practiced directions it takes much less space to
        // reproduce the vector from the exact inputs of recognition(). Once
        // that stops being cheap, freeze the 45 pairs instead. Never round a
        // probability, interval, or fitted parameter to save space.
        init(_ values: [FSRS6.State], previous: ModelStates?, elapsed: Double, days: Double,
             correct: Bool, choices: Int, simulation: Bool) {
            self.values = values
            guard !simulation, (0...127).contains(choices) else { return }
            if let previous { steps = previous.steps } else { steps = Data() }
            guard var data = steps, data.count < 32 * 17 else { steps = nil; return }
            data.append(UInt8(choices) | (correct ? 128 : 0))
            withUnsafeBytes(of: elapsed.bitPattern.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: days.bitPattern.littleEndian) { data.append(contentsOf: $0) }
            steps = data
        }

        subscript(index: Int) -> FSRS6.State { values[index] }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            if let steps, encoder.userInfo[StudyCheckpoint.compact] != nil {
                try container.encode(steps)
                return
            }
            var data = Data(capacity: values.count * 16)
            for state in values {
                withUnsafeBytes(of: state.stability.bitPattern.littleEndian) { data.append(contentsOf: $0) }
                withUnsafeBytes(of: state.difficulty.bitPattern.littleEndian) { data.append(contentsOf: $0) }
            }
            try container.encode(data)
        }

        init(from decoder: Decoder) throws {
            let data = try decoder.singleValueContainer().decode(Data.self)
            let models = FSRS6.models
            if data.count != models.count * 16 {
                guard !data.isEmpty, data.count <= 32 * 17, data.count.isMultiple(of: 17) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                steps = data
            }
            values = try data.withUnsafeBytes { bytes in
                func value(_ offset: Int) -> Double {
                    Double(bitPattern: UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)))
                }
                if bytes.count != models.count * 16 {
                    var states: [FSRS6.State] = []
                    states.reserveCapacity(models.count)
                    for offset in stride(from: 0, to: bytes.count, by: 17) {
                        let choices = bytes[offset] & 127
                        let correct = bytes[offset] >= 128
                        let chance = choices > 1 ? 1 / Double(choices) : 0
                        let elapsed = value(offset + 1), days = value(offset + 9)
                        for i in models.indices {
                            let old = offset == 0 ? nil : states[i]
                            let recall = old.flatMap { models[i].probability(stability: $0.stability, days: elapsed) }
                            let next = models[i].recognition(old, correct: correct, days: days, recall: recall, chance: chance)
                            if offset == 0 { states.append(next) } else { states[i] = next }
                        }
                    }
                    return states
                }
                return try models.indices.map { i in
                    let stability = value(i * 16), difficulty = value(i * 16 + 8)
                    guard (0.001...36500).contains(stability), (1...10).contains(difficulty)
                    else { throw CocoaError(.fileReadCorruptFile) }
                    return FSRS6.State(stability: stability, difficulty: difficulty)
                }
            }
        }
    }

    private struct Record: Codable, Equatable, Sendable {
        var states: ModelStates
        var at: Date
        var day: Date
        var due: Date
        var attemptsToday = 0
        var successes = 0
        var delayedSuccesses = 0
        var lastDelayedCorrect: Bool?
        var longLag = false

        func label(probability: Double?) -> String {
            if successes == 0 || (probability ?? 1) < 0.8 { return "需要加強" }
            if delayedSuccesses >= 3 && longLag { return "目前穩定" }
            if successes >= 2 && delayedSuccesses > 0 { return "基礎已驗證" }
            return "學習中（未驗證）"
        }
    }

    private var records: [MemoryKey: Record] = [:]
    func checkpoint() throws -> Data { try StudyCheckpoint.encode(self, splitting: \.records) }
    static func restored(from data: Data) throws -> Self { try StudyCheckpoint.decode(data, splitting: \.records) }
    private(set) var exposures: [String: Date] = [:]
    // Reveals and submissions count as practice; dictionary lookups only update recency.
    private(set) var practiceCounts = [String: Int]()
    private var recent: [String] = []
    private var fit = MemoryFit()
    private var retention = DynamicRetention()
    private var calibration = ChoiceCalibration()
    private var delayedChoices = 0
    var canCompareBoundedTargets: Bool { delayedChoices >= 128 }

    func useBoundedTargets(at date: Date) -> Bool {
        let result = retention.summary
        return result.reason == .adopted && result.calibrated == true && (result.validUntil ?? .distantPast) >= date
    }
    var simulation = false
    var hasReviews: Bool { !records.isEmpty }
    func lastExposure(_ id: String) -> Date? { exposures[id] }

    var snapshot: MemorySnapshot {
        MemorySnapshot(calibration: calibration.accepted, parameters: FSRS6.models[fit.active].weights,
                       fit: fit.summary, retention: retention.summary)
    }

    func snapshot(at date: Date) -> MemorySnapshot {
        var current = self
        current.fit.expire(at: date)
        current.retention.expire(at: date)
        var snapshot = current.snapshot
        snapshot.calibration = calibration.result(at: date)
        return snapshot
    }

    func hasSpacing(_ id: String) -> Bool {
        recent.count == 3 && !recent.contains(id)
    }

    mutating func beginComparison(_ plan: RetentionPlan, day: Date) {
        guard !simulation else { return }
        retention.begin(plan, day: day)
    }

    mutating func cancelComparison(on day: Date) {
        guard !simulation else { return }
        retention.cancel(on: day)
    }

    mutating func finishActivity(_ id: String, direction: Exercise.Direction, at: Date, day: Date, seconds: Double) {
        guard !simulation else { return }
        let key = MemoryKey(id: id, direction: direction)
        let stability = records[key]?.states[fit.model(at: at)].stability ?? 1
        retention.complete(key, at: at, day: day, seconds: seconds, stability: stability)
    }

    mutating func expose(_ id: String, at: Date) {
        guard at.timeIntervalSinceReferenceDate.isFinite, at > (exposures[id] ?? .distantPast) else { return }
        exposures[id] = at
        recent.removeAll { $0 == id }
        // An expired lookup may be restored from the answer snapshot after
        // intervening events have already replayed.
        let position = recent.firstIndex { exposures[$0]! > at } ?? recent.count
        recent.insert(id, at: position)
        if recent.count > 3 { recent.removeFirst() }
    }

    mutating func practice(_ id: String, at: Date) {
        practiceCounts[id, default: 0] += 1
        expose(id, at: at)
    }

    enum Timing {
        case infer
        // A recorded first attempt has no gap, even if newer versions
        // reconstruct additional correction exposures during replay.
        case recorded(ReviewGap?)
    }

    mutating func review(_ id: String, direction: Exercise.Direction, correct: Bool, at: Date,
                         day: Date, eligible: Bool, seconds: Double? = nil, daysLeft: Int? = nil,
                         budget: Double? = nil, presentedAt: Date? = nil, scopeCount: Int? = nil,
                         spacedAtPresentation: Bool? = nil, load: Double? = nil, timing: Timing = .infer,
                         choices: Int = 0) {
        let exposure = exposures[id]
        defer { practice(id, at: at) }
        let shown = presentedAt ?? at
        guard eligible, at.timeIntervalSinceReferenceDate.isFinite, day.timeIntervalSinceReferenceDate.isFinite,
              day <= shown, shown <= at else { return }
        let key = MemoryKey(id: id, direction: direction)
        let prior = records[key]
        let sameDay = prior?.day == day
        let gap = switch timing {
        case .infer: exposure.map { ReviewGap(shown: shown, exposure: $0) }
        case .recorded(let gap): gap
        }
        let days: Double
        if case .days(let count) = gap, !sameDay { days = count } else { days = 0 }
        let delayed = days > 0
        if let gap, !delayed {
            // A short-term retry needs both a real pause and three other senses.
            guard gap != .revealed, gap != .tooSoon, spacedAtPresentation ?? hasSpacing(id) else { return }
        }
        if let prior {
            guard day >= prior.day, at > prior.at else { return }
            if sameDay && (prior.successes > 0 || prior.attemptsToday >= 3) { return }
        }

        // The prediction precedes this answer. For the update, a lookup or the
        // opposite direction shortens the demonstrated interval, never extends it.
        let elapsed = prior.map { shown.timeIntervalSince($0.at) / 86400 } ?? 0
        if !simulation { fit.expire(at: shown) }
        let active = fit.model(at: shown)
        let models = FSRS6.models
        let chance = choices > 1 ? 1 / Double(choices) : 0
        var states = prior?.states.values ?? []
        var predictions: [Double] = []
        var prediction: Double?
        let modelIndices = !simulation ? models.indices : 0..<(active == 0 ? 1 : 2)
        for position in modelIndices {
            let i = simulation && position == 1 ? active : position
            let old = prior?.states[i]
            let recall = old.flatMap { models[i].probability(stability: $0.stability, days: elapsed) }
            if i == active { prediction = recall }
            if let recall, delayed && !simulation {
                predictions.append(recall + (1 - recall) * chance)
            }
            let next = models[i].recognition(old, correct: correct, days: days, recall: recall, chance: chance)
            // Forecasts never refit parameters; only the active model and the
            // baseline (after expiry) can be queried.
            if simulation && states.isEmpty { states = Array(repeating: next, count: models.count) }
            else if i == states.count { states.append(next) }
            else { states[i] = next }
        }
        let updated = ModelStates(states, previous: prior?.states, elapsed: elapsed, days: days,
                                  correct: correct, choices: choices, simulation: simulation)
        var record = prior ?? Record(states: updated, at: at, day: day, due: at)
        record.states = updated
        record.at = at
        record.day = day
        record.attemptsToday = sameDay ? record.attemptsToday + 1 : 1
        record.successes = correct ? record.successes + 1 : 0
        if delayed { record.lastDelayedCorrect = correct }
        if !correct {
            record.longLag = false
            record.delayedSuccesses = 0
        } else if delayed {
            record.longLag = record.longLag || days >= 7
            record.delayedSuccesses += 1
        }
        // Keep existing due dates across policy changes. Only a new grade can
        // reschedule this direction; sparse evidence cannot relax maintenance.
        let stability = record.delayedSuccesses >= 2 ? states[active].stability
            : min(states[active].stability, states[0].stability)
        let target = retention.appliedTarget(at: shown, probability: prediction,
                                             successes: min(prior?.delayedSuccesses ?? 0, record.delayedSuccesses),
                                             daysLeft: daysLeft, load: load ?? 1)
        let interval = target == 0.9 ? stability : models[active].interval(stability: stability, target: target)!
        record.due = at.addingTimeInterval(interval * 86400)
        records[key] = record
        guard !simulation else { return }
        if !predictions.isEmpty {
            if chance > 0, let prediction {
                delayedChoices += 1
                calibration.observe(id: id, day: day, predicted: prediction, chance: chance, correct: correct)
            }
            fit.observe(id: id, at: at, day: day, predictions: predictions, correct: correct)
            if let candidate = fit.pendingDecision {
                var change = ScheduleChange()
                for existing in records.values {
                    change.add(old: existing.states[active].stability, proposed: existing.states[candidate].stability)
                }
                fit.decide(change)
            }
        }
        if delayed { retention.observe(key, day: day, correct: correct) }
    }

    func status(_ id: String, direction: Exercise.Direction, at: Date) -> MemoryStatus {
        let active = fit.model(at: at)
        return status(id, direction: direction, exposure: exposures[id], at: at, active: active)
    }

    func hasEstimatedRecall(_ id: String, at date: Date) -> Bool {
        records[MemoryKey(id: id, direction: .englishToChinese)].map { $0.at <= date } == true
            || records[MemoryKey(id: id, direction: .chineseToEnglish)].map { $0.at <= date } == true
    }

    func estimatedRecall(_ id: String, direction: Exercise.Direction, at date: Date) -> Double? {
        records[MemoryKey(id: id, direction: direction)].flatMap {
            probability($0, at: date, active: fit.model(at: date))
        }
    }

    func directionStatuses(_ id: String, at: Date) -> (MemoryStatus, MemoryStatus) {
        let active = fit.model(at: at)
        let exposure = exposures[id]
        return (status(id, direction: .englishToChinese, exposure: exposure, at: at, active: active),
                status(id, direction: .chineseToEnglish, exposure: exposure, at: at, active: active))
    }

    private func status(_ id: String, direction: Exercise.Direction, exposure: Date?,
                        at: Date, active: Int) -> MemoryStatus {
        let record = records[MemoryKey(id: id, direction: direction)]
        let probability = record.flatMap { probability($0, at: at, active: active) }
        let label = record?.label(probability: probability) ?? (exposure == nil ? "未開始" : "學習中（未驗證）")
        return MemoryStatus(probability: probability, due: record?.due, delayedSuccesses: record?.delayedSuccesses ?? 0,
                            lastDelayedCorrect: record?.lastDelayedCorrect, lastReview: record?.at, label: label,
                            lastExposure: exposure)
    }

    private func probability(_ record: Record, at date: Date, active: Int) -> Double? {
        FSRS6.models[active].probability(stability: record.states[active].stability,
                                        days: date.timeIntervalSince(record.at) / 86400)
    }

    // Expected recall at the horizon with a review now versus leaving the item alone.
    func reviewGain(_ id: String, direction: Exercise.Direction, at date: Date, horizon: Double) -> Double {
        reviewGain(id, direction: direction, status: status(id, direction: direction, at: date), at: date, horizon: horizon)
    }

    func reviewGain(_ id: String, direction: Exercise.Direction, status: MemoryStatus,
                    at date: Date, horizon: Double) -> Double {
        let index = fit.model(at: date)
        let model = FSRS6.models[index]
        let record = records[MemoryKey(id: id, direction: direction)]
        let old = record?.states[index]
        let days = max(0, date.timeIntervalSince(record?.at ?? date) / 86400)
        func probability(_ state: FSRS6.State?, _ delay: Double) -> Double {
            state.flatMap { model.probability(stability: $0.stability, days: delay) } ?? 0
        }
        let gap = status.lastExposure.map { ReviewGap(shown: date, exposure: $0) }
        let demonstrated: Double
        if case .days(let count) = gap { demonstrated = count } else { demonstrated = 0 }
        // The status can have no probability for a review dated in the future.
        let recall = old.map { status.probability ?? probability($0, days) }
        let chance = 0.25
        let p = (recall ?? 0) + (1 - (recall ?? 0)) * chance
        let outcomes = model.recognitionOutcomes(old, days: demonstrated, recall: recall, chance: chance)
        let good = probability(outcomes.correct, horizon), again = probability(outcomes.incorrect, horizon)
        return max(0, p * good + (1 - p) * again - probability(old, days + horizon))
    }

    func calibrationOffset(at date: Date) -> Double {
        calibration.result(at: date)?.adjustment ?? 0
    }

    func target(_ id: String, direction: Exercise.Direction, at: Date, daysLeft: Int?, load: Double) -> Double {
        guard retention.summary.reason == .adopted else { return 0.9 }
        return target(status(id, direction: direction, at: at), at: at, daysLeft: daysLeft, load: load)
    }

    func target(_ status: MemoryStatus, at: Date, daysLeft: Int?, load: Double) -> Double {
        return retention.appliedTarget(at: at, probability: status.probability, successes: status.delayedSuccesses,
                                       daysLeft: daysLeft, load: load)
    }
}
