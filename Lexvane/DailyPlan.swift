import Foundation

// A boundary is an instant for measuring activity, but its local date identifies the plan.
struct StudyDay: Codable, Equatable {
    let start: Date
    let offset: Int?

    init(start: Date, offset: Int?) {
        self.start = start
        self.offset = offset
    }

    init(from decoder: Decoder) throws {
        if let values = try? decoder.container(keyedBy: CodingKeys.self) {
            start = try values.decode(Date.self, forKey: .start)
            offset = try values.decodeIfPresent(Int.self, forKey: .offset)
        } else {
            start = try decoder.singleValueContainer().decode(Date.self)
            offset = nil
        }
    }
}

struct DailyPlan {
    struct Attempt {
        let wordID: String
        let date: Date
        let correct: Bool
        let direction: String
    }

    let calendar: Calendar
    private let dayStartHour: Int

    init(calendar: Calendar, dayStartHour: Int = 4) {
        precondition((0..<24).contains(dayStartHour))
        self.calendar = calendar
        self.dayStartHour = dayStartHour
    }

    func day(containing date: Date) -> Date {
        let start = calendar.date(bySettingHour: dayStartHour, minute: 0, second: 0, of: date)!
        if date >= start { return start }
        let previous = calendar.date(byAdding: .day, value: -1, to: date)!
        return calendar.date(bySettingHour: dayStartHour, minute: 0, second: 0, of: previous)!
    }

    func savedDay(_ start: Date) -> StudyDay {
        StudyDay(start: start, offset: calendar.timeZone.secondsFromGMT(for: start))
    }

    func savedDay(containing date: Date) -> StudyDay {
        savedDay(day(containing: date))
    }

    func localStart(_ saved: StudyDay) -> Date {
        let offset = calendar.timeZone.secondsFromGMT(for: saved.start)
        if saved.offset == offset { return saved.start }
        // Old events did not record a zone. Pick the closest local four o'clock.
        if saved.offset == nil {
            let localSeconds = saved.start.timeIntervalSince1970 + Double(offset - dayStartHour * 3600)
            if localSeconds.truncatingRemainder(dividingBy: 86400) == 0 { return saved.start }
        }
        let shift = Double(saved.offset ?? offset) - Double(offset)
        return day(containing: saved.start.addingTimeInterval(shift + 12 * 3600))
    }

    func canBegin(remainingSeconds: TimeInterval, estimatedSeconds: TimeInterval) -> Bool {
        remainingSeconds.isFinite && estimatedSeconds > 0 && remainingSeconds >= estimatedSeconds
    }

    func reorder(_ order: inout [String], startingAt start: Int, fixed: Set<String>,
                 decisions: [LearningPlanner.Decision]) {
        // Keep completed rows, the open question and spaced retry slots in place.
        let slots = order.indices.dropFirst(start).filter { !fixed.contains(order[$0]) }
        let pending = Set(slots.map { order[$0] })
        let ranked = decisions.lazy.map(\.id).filter(pending.contains)
        for (position, id) in zip(slots, ranked) { order[position] = id }
    }

    func scheduledOrder(words: [StudyWord], decisions: [LearningPlanner.Decision], pending: Set<String>,
                        presented: String?, continuing: Bool, recentWords: [String]) -> [String] {
        var order = words.map(\.id).filter(pending.contains)
        order += decisions.map(\.id).filter { !pending.contains($0) }
        if let presented {
            order.removeAll { $0 == presented }
            order.insert(presented, at: 0)
        } else if continuing {
            spaceReviews(&order, priority: pending, recentWords: recentWords)
        }
        return order
    }

    func spaceReviews(_ order: inout [String], priority: Set<String>, recentWords: [String]) {
        guard order.count > 1 else { return }
        // Use as many distinct intervening words as the list allows.
        let recent = recentWords.suffix(order.count - 1)
        for position in 0..<recent.count {
            let waiting = recent.dropFirst(position)
            let remaining = order[position...]
            if !waiting.contains(where: priority.contains) {
                if position == 0, order.first == recent.last { order.swapAt(0, 1) }
                break
            }
            if let next = remaining.firstIndex(where: { !waiting.contains($0) }), next != position {
                order.insert(order.remove(at: next), at: position)
            }
        }
    }

    private struct Recall {
        var lastDay: Date?
        var streak = 0

        mutating func record(correct: Bool, on day: Date) {
            if !correct {
                streak = 0
            } else if streak == 0 || day != lastDay {
                // Immediate repetitions are not independent evidence of retention.
                streak += 1
            }
            lastDay = day
        }
    }

    func order(wordIDs: [String], attempts: [Attempt], priority: Set<String>, now: Date,
               stepsSinceSeen: [String: Int] = [:]) -> [String] {
        var seen = Set<String>()
        let words = wordIDs.filter { seen.insert($0).inserted }
        let valid = attempts.filter {
            seen.contains($0.wordID) && $0.date <= now && $0.date.timeIntervalSinceReferenceDate.isFinite
                && !$0.direction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        var history: [String: [String: Recall]] = [:]
        for answer in valid.sorted(by: { $0.date < $1.date }) {
            history[answer.wordID, default: [:]][answer.direction, default: Recall()]
                .record(correct: answer.correct, on: day(containing: answer.date))
        }

        let today = day(containing: now)
        let intervals = [1, 3, 7, 14, 30, 60]
        var result: [String] = []
        var unseen: [String] = []
        var reviews: [(id: String, risk: Double)] = []
        for id in words {
            if priority.contains(id) {
                result.append(id)
            } else if let directions = history[id] {
                // The weakest direction sets the deadline. An untested reverse direction
                // keeps the word on a shorter interval.
                let risk = directions.values.map { recall -> Double in
                    guard recall.streak > 0 else { return .infinity }
                    let age = calendar.dateComponents([.day], from: recall.lastDay!, to: today).day!
                    let interval = intervals[min(recall.streak, intervals.count) - 1]
                    let days = directions.count == 1 ? (interval + 1) / 2 : interval
                    return Double(age) / Double(days)
                }.max()!
                reviews.append((id, risk))
            } else if let steps = stepsSinceSeen[id] {
                // Give an unverified word another turn after one pass through the list.
                // A card rating supplies no evidence for the recall streak.
                reviews.append((id, Double(steps + 1) / Double(words.count)))
            } else {
                unseen.append(id)
            }
        }

        reviews.sort {
            if $0.risk != $1.risk { return $0.risk > $1.risk }
            return stepsSinceSeen[$0.id, default: 0] > stepsSinceSeen[$1.id, default: 0]
        }
        var newWords = unseen.makeIterator()
        for review in reviews where review.risk >= 1 {
            result.append(review.id)
            if let next = newWords.next() { result.append(next) }
        }
        while let next = newWords.next() { result.append(next) }
        for review in reviews where review.risk < 1 { result.append(review.id) }
        return result
    }
}
