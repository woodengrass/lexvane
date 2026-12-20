import Foundation

enum ChineseDate {
    static let locale = Locale(identifier: "zh_Hant_TW")

    static func label(_ date: Date, timeZone: TimeZone = .current, includingYear: Bool = false) -> String {
        label(date...date, timeZone: timeZone, includingYear: includingYear)
    }

    static func label(_ dates: ClosedRange<Date>, timeZone: TimeZone = .current, includingYear: Bool = false) -> String {
        var calendar = Calendar(identifier: .gregorian)
        let currentYear = calendar.component(.year, from: .now)
        calendar.timeZone = timeZone

        let start = dates.lowerBound
        let end = dates.upperBound
        let startYear = calendar.component(.year, from: start)
        let endYear = calendar.component(.year, from: end)
        let startMonth = calendar.component(.month, from: start)
        let endMonth = calendar.component(.month, from: end)
        let startDay = calendar.component(.day, from: start)
        let endDay = calendar.component(.day, from: end)

        let showYear = includingYear || startYear != currentYear || startYear != endYear
        let year = showYear ? "\(startYear)年" : ""
        let first = "\(year)\(startMonth)月\(startDay)日"
        if startYear != endYear { return "\(first)–\(endYear)年\(endMonth)月\(endDay)日" }
        if startMonth != endMonth { return "\(first)–\(endMonth)月\(endDay)日" }
        if startDay != endDay { return "\(first)–\(endDay)日" }
        return first
    }
}
