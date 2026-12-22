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
    static let selectableMinutes = 1...120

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
        var order = decisions.map(\.id)
        if !pending.isEmpty {
            order = words.compactMap { pending.contains($0.id) ? $0.id : nil } + order.filter { !pending.contains($0) }
        }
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

    // Keep retry slots fixed. The revealed word is still due, but the
    // immediately following question should not give it away again.
    func deferCorrection<T>(_ id: String, in order: inout [T], next: Int, key: KeyPath<T, String>,
                            fixed: (String) -> Bool) {
        guard order.indices.contains(next), order[next][keyPath: key] == id, !fixed(id),
              let alternative = order.indices.dropFirst(next + 1).first(where: {
                  let other = order[$0][keyPath: key]
                  return other != id && !fixed(other)
              }) else { return }
        order.swapAt(next, alternative)
    }
}
