import Foundation

enum InsightEvent: Codable, Sendable {
    case dismissLookup(String, Date)
    case reminded(Date)
    case deferred(Date)

    var expires: Date? {
        if case .dismissLookup(_, let day) = self { return day.addingTimeInterval(90 * 86_400) }
        return nil
    }
}

struct StudyInsights: Codable, Sendable {
    private struct Lookup: Codable, Sendable {
        var days: [Date] = []
        var latest: Date
        var enrolled: Bool
        var dismissed: Date?
    }

    private struct Plan: Codable, Sendable {
        let minutes: Int
        let target: Int
    }

    struct Usage: Sendable {
        let seconds: Double?
        let remind: Bool
    }

    private var lookups: [String: Lookup] = [:]
    private var nextExpiry: Date = .distantFuture
    private var plans: [Date: Plan] = [:]
    private var budgetChange: Date?
    private(set) var reminded: Date?
    private var deferred: Date?

    mutating func resolveSenses(_ resolve: (String) -> String) {
        var combined = [String: Lookup]()
        for id in lookups.keys.sorted() {
            let key = resolve(id)
            var lookup = lookups[id]!
            if let other = combined[key] {
                lookup.days = Array(Set(other.days + lookup.days).sorted().suffix(3))
                lookup.dismissed = [other.dismissed, lookup.dismissed].compactMap { $0 }.max()
                if other.latest > lookup.latest {
                    lookup.latest = other.latest
                    lookup.enrolled = other.enrolled
                }
            }
            combined[key] = lookup
        }
        lookups = combined
    }

    mutating func rebaseDays(_ local: (Date) -> Date) {
        plans = Dictionary(plans.map { (local($0.key), $0.value) }, uniquingKeysWith: { _, latest in latest })
        budgetChange = budgetChange.map(local)
        reminded = reminded.map(local)
        deferred = deferred.map(local)
        lookups = lookups.mapValues { lookup in
            var result = lookup
            result.days = lookup.days.map(local)
            result.dismissed = lookup.dismissed.map(local)
            return result
        }
    }

    // Study-day boundaries can be 23 or 25 hours apart at a daylight saving change.
    private func days(from start: Date, to end: Date) -> Int {
        Int((end.timeIntervalSince(start) / 86_400).rounded())
    }

    mutating func open(_ id: String, at date: Date, day: Date, enrolled: Bool = true) {
        expire(at: date)
        var lookup = lookups[id] ?? Lookup(latest: date, enrolled: enrolled)
        lookup.latest = date
        lookup.enrolled = enrolled
        if !lookup.days.contains(day) {
            lookup.days = Array((lookup.days + [day]).sorted().suffix(3))
        }
        lookups[id] = lookup
        nextExpiry = min(nextExpiry, date.addingTimeInterval(90 * 86_400))
    }

    private mutating func expire(at date: Date) {
        guard date >= nextExpiry else { return }
        lookups = lookups.filter { date.timeIntervalSince($0.value.latest) < 90 * 86_400 }
        nextExpiry = lookups.values.map(\.latest).min()?.addingTimeInterval(90 * 86_400) ?? .distantFuture
    }

    mutating func apply(_ event: InsightEvent) {
        switch event {
        case .dismissLookup(let id, let day): lookups[id]?.dismissed = day
        case .reminded(let day): reminded = day
        case .deferred(let day): deferred = day
        }
    }

    func shouldSuggest(_ id: String, on day: Date, entry: DictionaryEntry? = nil) -> Bool {
        guard let lookup = lookups[id] else { return false }
        if let dismissed = lookup.dismissed, days(from: dismissed, to: day) < 30 { return false }
        func recent(_ id: String) -> [Date] {
            (lookups[id]?.days ?? []).filter { (0..<14).contains(days(from: $0, to: day)) }
        }
        let own = recent(id)
        if own.count == 3 { return true }
        // A shared entry can strengthen a recurring lookup, never an unvisited sense.
        guard own.count >= 2, let entry else { return false }
        return Set(entry.senses.flatMap { recent($0.id) }).count >= 3
    }

    func diagnostics(enrolled: Set<String>, at date: Date,
                     evidence: (String) -> (exposure: Date?, review: Date?)) -> Set<String> {
        var pending = Set<String>()
        for (id, lookup) in lookups where lookup.enrolled && enrolled.contains(id) {
            let age = date.timeIntervalSince(lookup.latest)
            guard (86_400..<(90 * 86_400)).contains(age) else { continue }
            let state = evidence(id)
            if let exposure = state.exposure, date.timeIntervalSince(exposure) < 86_400 { continue }
            if let review = state.review, review >= lookup.latest { continue }
            pending.insert(id)
        }
        return pending
    }

    mutating func changedBudget(on day: Date) {
        budgetChange = day
    }

    mutating func undoPlans() {
        plans.removeAll()
    }

    mutating func planned(on day: Date, minutes: Int, target: Int, available: Bool) {
        expire(at: day)
        plans[day] = Plan(minutes: minutes, target: available ? target : 0)
        // Keep the last known availability before the window for days without an app launch.
        let older = plans.keys.filter { days(from: $0, to: day) > 14 }
        let previous = older.max()
        for key in older where key != previous { plans.removeValue(forKey: key) }
    }

    func usage(on day: Date, minutes: Int, elapsed: [Date: Double], completed: [Date: Int],
               calendar: DailyPlan) -> Usage {
        let start = budgetChange ?? .distantPast
        let prior = plans.filter { $0.key >= start && $0.value.minutes == minutes && days(from: $0.key, to: day) > 14 }
            .max { $0.key < $1.key }
        var seconds = 0.0
        var count = 0
        var available = (prior?.value.target ?? 0) > 0
        var observed = available
        for offset in (1...14).reversed() {
            let boundary = day.addingTimeInterval(-Double(offset) * 86_400)
            let date = calendar.day(containing: boundary.addingTimeInterval(43_200))
            guard date >= start else { continue }
            let spent = elapsed[date, default: 0]
            if let plan = plans[date] {
                guard plan.minutes == minutes else { continue }
                available = plan.target > 0
                if offset == 14 { observed = available }
                // Completing a short plan tells us nothing about willingness to spend more time.
                if completed[date, default: 0] >= plan.target && spent < Double(minutes) * 60 { continue }
            }
            guard available else { continue }
            seconds += spent
            count += 1
        }
        guard count >= 7 else { return Usage(seconds: nil, remind: false) }
        let mean = seconds / Double(count)
        let remind = observed && mean <= Double(minutes) * 30
            && (plans[day].map { $0.minutes == minutes && $0.target > 0 } ?? available)
            && (budgetChange.map { days(from: $0, to: day) >= 14 } ?? true)
            && (deferred.map { days(from: $0, to: day) >= 28 } ?? true)
            && (reminded.map { $0 == day || days(from: $0, to: day) >= 14 } ?? true)
        return Usage(seconds: mean, remind: remind)
    }
}

extension StudySession {
    func applyInsight(_ event: InsightEvent) {
        insights.apply(event)
    }

    var diagnosticIDs: Set<String> {
        let date = now()
        return insights.diagnostics(enrolled: enrolled, at: date) { id in
            let forward = memory.status(id, direction: .englishToChinese, at: date)
            let reverse = memory.status(id, direction: .chineseToEnglish, at: date)
            return (forward.lastExposure, [forward.lastReview, reverse.lastReview].compactMap { $0 }.max())
        }.union(pendingCorrections.intersection(enrolled))
    }

    var recentUsage: StudyInsights.Usage {
        insights.usage(on: plan.day(containing: now()), minutes: normalMinutes, elapsed: elapsed,
                       completed: completed, calendar: plan)
    }

    var recentDailySeconds: Double? { recentUsage.seconds }
}
