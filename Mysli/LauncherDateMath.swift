import Foundation

/// Offline date math evaluator (`today +/- N`, `days until/since`, ISO week number) for `LauncherCalculator`.
enum LauncherDateMath {
    static func evaluate(
        raw: String,
        lower: String,
        now: @Sendable () -> Date,
        calendar: Calendar,
        localTimeZone: TimeZone
    ) -> LauncherCalculationResult? {
        // 1. ISO 8601 week number
        if lower == "week number" || lower == "iso week number" || lower == "current week number" {
            var isoCalendar = Calendar(identifier: .iso8601)
            isoCalendar.timeZone = localTimeZone
            let week = isoCalendar.component(.weekOfYear, from: now())
            return LauncherCalculationResult(
                kind: .dateMath,
                expression: raw,
                formattedValue: "Week \(week)",
                copyValue: "\(week)"
            )
        }

        // 2. days until <date> / days since <date>
        if let result = evaluateDaysBetween(
            lower,
            rawInput: raw,
            now: now,
            calendar: calendar,
            localTimeZone: localTimeZone
        ) {
            return result
        }

        // 3. today +/- <N> <unit>
        if let result = evaluateTodayOffset(
            lower,
            rawInput: raw,
            now: now,
            calendar: calendar,
            localTimeZone: localTimeZone
        ) {
            return result
        }

        return nil
    }

    private static func evaluateDaysBetween(
        _ lower: String,
        rawInput: String,
        now: @Sendable () -> Date,
        calendar: Calendar,
        localTimeZone: TimeZone
    ) -> LauncherCalculationResult? {
        let isUntil: Bool
        let datePart: String
        if lower.hasPrefix("days until ") {
            isUntil = true
            datePart = String(lower.dropFirst("days until ".count)).trimmingCharacters(in: .whitespaces)
        } else if lower.hasPrefix("days since ") {
            isUntil = false
            datePart = String(lower.dropFirst("days since ".count)).trimmingCharacters(in: .whitespaces)
        } else {
            return nil
        }

        let effectiveCal = effectiveCalendar(calendar, timeZone: localTimeZone)
        guard let targetDate = parseDate(datePart, calendar: effectiveCal) else { return nil }
        let todayStart = effectiveCal.startOfDay(for: now())
        let targetStart = effectiveCal.startOfDay(for: targetDate)

        let days: Int?
        if isUntil {
            days = effectiveCal.dateComponents([.day], from: todayStart, to: targetStart).day
        } else {
            days = effectiveCal.dateComponents([.day], from: targetStart, to: todayStart).day
        }
        guard let count = days else { return nil }
        let unitWord = abs(count) == 1 ? "day" : "days"
        return LauncherCalculationResult(
            kind: .dateMath,
            expression: rawInput,
            formattedValue: "\(count) \(unitWord)",
            copyValue: "\(count)"
        )
    }

    private static func evaluateTodayOffset(
        _ lower: String,
        rawInput: String,
        now: @Sendable () -> Date,
        calendar: Calendar,
        localTimeZone: TimeZone
    ) -> LauncherCalculationResult? {
        guard lower.hasPrefix("today") else { return nil }
        let rest = lower.dropFirst("today".count).trimmingCharacters(in: .whitespaces)
        guard let first = rest.first, first == "+" || first == "-" || first == "−" else { return nil }
        let sign = (first == "+") ? 1 : -1
        let afterSign = rest.dropFirst().trimmingCharacters(in: .whitespaces)
        guard !afterSign.isEmpty else { return nil }

        // Split leading integer and trailing unit (allow both "14 days" and "14d")
        var idx = afterSign.startIndex
        while idx < afterSign.endIndex, afterSign[idx].isASCII, afterSign[idx].isNumber {
            idx = afterSign.index(after: idx)
        }
        guard idx > afterSign.startIndex else { return nil }
        guard let amount = Int(afterSign[..<idx]), amount >= 0, amount <= 100_000 else { return nil }
        let unitText = afterSign[idx...].trimmingCharacters(in: .whitespaces)
        guard !unitText.isEmpty else { return nil }

        let component: Calendar.Component
        let delta: Int
        switch unitText {
        case "d", "day", "days":
            component = .day
            delta = sign * amount
        case "w", "wk", "wks", "week", "weeks":
            component = .day
            delta = sign * amount * 7
        case "mo", "month", "months":
            component = .month
            delta = sign * amount
        case "y", "yr", "yrs", "year", "years":
            component = .year
            delta = sign * amount
        default:
            return nil
        }

        let effectiveCal = effectiveCalendar(calendar, timeZone: localTimeZone)
        let todayStart = effectiveCal.startOfDay(for: now())
        guard let target = effectiveCal.date(byAdding: component, value: delta, to: todayStart) else {
            return nil
        }
        let iso = formatISODate(target, calendar: effectiveCal)
        let display = formatDisplayDate(target, calendar: effectiveCal)
        return LauncherCalculationResult(
            kind: .dateMath,
            expression: rawInput,
            formattedValue: display,
            copyValue: iso
        )
    }

    private static func effectiveCalendar(_ calendar: Calendar, timeZone: TimeZone) -> Calendar {
        var cal = calendar
        cal.timeZone = timeZone
        return cal
    }

    private static func isASCIIDigitsOnly(_ part: Substring) -> Bool {
        !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func parseDate(_ text: String, calendar: Calendar) -> Date? {
        let year: Int
        let month: Int
        let day: Int

        if text.contains("-") {
            let parts = text.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 3,
                  parts[0].count == 4,
                  isASCIIDigitsOnly(parts[0]),
                  isASCIIDigitsOnly(parts[1]),
                  isASCIIDigitsOnly(parts[2]),
                  let y = Int(parts[0]),
                  let m = Int(parts[1]),
                  let d = Int(parts[2]) else { return nil }
            year = y; month = m; day = d
        } else if text.contains(".") {
            // Support Finnish D.M.YYYY date format
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3,
                  parts[2].count == 4,
                  isASCIIDigitsOnly(parts[0]),
                  isASCIIDigitsOnly(parts[1]),
                  isASCIIDigitsOnly(parts[2]),
                  let d = Int(parts[0]),
                  let m = Int(parts[1]),
                  let y = Int(parts[2]) else { return nil }
            year = y; month = m; day = d
        } else {
            return nil
        }

        guard (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day) else {
            return nil
        }
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = calendar.timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = 0
        comps.minute = 0
        comps.second = 0
        guard let date = calendar.date(from: comps) else { return nil }

        // Reject rolled-over invalid dates like 2026-02-30
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        guard check.year == year, check.month == month, check.day == day else { return nil }
        return date
    }

    private static func formatISODate(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private static func formatDisplayDate(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .weekday], from: date)
        let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let wdIndex = (c.weekday ?? 1) - 1
        let moIndex = (c.month ?? 1) - 1
        let wd = (0..<weekdays.count).contains(wdIndex) ? weekdays[wdIndex] : ""
        let mo = (0..<months.count).contains(moIndex) ? months[moIndex] : ""
        return "\(wd), \(mo) \(c.day ?? 0), \(c.year ?? 0)"
    }
}
