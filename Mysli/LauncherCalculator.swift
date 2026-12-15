import Foundation

enum LauncherCalculationKind: String, Sendable, Equatable {
    case arithmetic
    case percentage
    case baseConversion
    case unitConversion
    case timezone
    case dateMath
}

struct LauncherCalculationResult: Sendable, Equatable {
    let kind: LauncherCalculationKind
    let expression: String
    let formattedValue: String
    let copyValue: String
}

/// Pure-Swift, 100% offline expression parser and conversion evaluator for Launcher.
/// Uses strict trigger rules so bare numbers, app names (e.g. `1password`, `2fa`, `4k`),
/// and plain words always return `nil`.
struct LauncherCalculator: Sendable {
    let now: @Sendable () -> Date
    let calendar: Calendar
    let localTimeZone: TimeZone

    init(
        now: @escaping @Sendable () -> Date = { Date() },
        calendar: Calendar = .current,
        localTimeZone: TimeZone = .current
    ) {
        self.now = now
        self.calendar = calendar
        self.localTimeZone = localTimeZone
    }

    func evaluate(_ input: String) -> LauncherCalculationResult? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let result = evaluateDateMath(trimmed) {
            return result
        }
        if let result = evaluateTimezone(trimmed) {
            return result
        }
        if let result = evaluateBaseConversion(trimmed) {
            return result
        }
        if let result = evaluateUnitConversion(trimmed) {
            return result
        }
        if let result = evaluatePercentagePhrase(trimmed) {
            return result
        }
        if let result = evaluateArithmetic(trimmed) {
            return result
        }
        return nil
    }

    // MARK: - Date Math

    private func evaluateDateMath(_ input: String) -> LauncherCalculationResult? {
        let normalized = Self.collapseSpaces(input).lowercased()

        // 1. ISO 8601 week number
        if normalized == "week number" || normalized == "iso week number" || normalized == "current week number" {
            var isoCalendar = Calendar(identifier: .iso8601)
            isoCalendar.timeZone = localTimeZone
            let week = isoCalendar.component(.weekOfYear, from: now())
            return LauncherCalculationResult(
                kind: .dateMath,
                expression: input,
                formattedValue: "Week \(week)",
                copyValue: "\(week)"
            )
        }

        // 2. days until <date> / days since <date>
        if let result = evaluateDaysBetween(normalized, rawInput: input) {
            return result
        }

        // 3. today +/- <N> <unit>
        if let result = evaluateTodayOffset(normalized, rawInput: input) {
            return result
        }

        return nil
    }

    private func evaluateDaysBetween(_ normalized: String, rawInput: String) -> LauncherCalculationResult? {
        let isUntil: Bool
        let datePart: String
        if normalized.hasPrefix("days until ") {
            isUntil = true
            datePart = String(normalized.dropFirst("days until ".count)).trimmingCharacters(in: .whitespaces)
        } else if normalized.hasPrefix("days since ") {
            isUntil = false
            datePart = String(normalized.dropFirst("days since ".count)).trimmingCharacters(in: .whitespaces)
        } else {
            return nil
        }

        let effectiveCal = effectiveCalendar()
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

    private func evaluateTodayOffset(_ normalized: String, rawInput: String) -> LauncherCalculationResult? {
        guard normalized.hasPrefix("today") else { return nil }
        let rest = normalized.dropFirst("today".count).trimmingCharacters(in: .whitespaces)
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

        let effectiveCal = effectiveCalendar()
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

    private func effectiveCalendar() -> Calendar {
        var cal = calendar
        cal.timeZone = localTimeZone
        return cal
    }

    private func parseDate(_ text: String, calendar: Calendar) -> Date? {
        let year: Int
        let month: Int
        let day: Int

        if text.contains("-") {
            let parts = text.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 3,
                  parts[0].count == 4,
                  let y = Int(parts[0]),
                  let m = Int(parts[1]),
                  let d = Int(parts[2]) else { return nil }
            year = y; month = m; day = d
        } else if text.contains(".") {
            // Support Finnish D.M.YYYY date format
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3,
                  parts[2].count == 4,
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

    private func formatISODate(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private func formatDisplayDate(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .weekday], from: date)
        let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let wdIndex = (c.weekday ?? 1) - 1
        let moIndex = (c.month ?? 1) - 1
        let wd = (0..<weekdays.count).contains(wdIndex) ? weekdays[wdIndex] : ""
        let mo = (0..<months.count).contains(moIndex) ? months[moIndex] : ""
        return "\(wd), \(mo) \(c.day ?? 0), \(c.year ?? 0)"
    }

    // MARK: - Timezone Conversions

    private func evaluateTimezone(_ input: String) -> LauncherCalculationResult? {
        let normalized = Self.collapseSpaces(input)
        let lower = normalized.lowercased()

        // 1. "time in <place>" / "now in <place>"
        for prefix in ["time in ", "now in "] {
            if lower.hasPrefix(prefix) {
                let place = String(lower.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                guard let dstTZ = Self.resolveTimeZone(place) else { return nil }
                let instant = now()
                return formatTimezoneResult(
                    rawInput: input,
                    date: instant,
                    sourceTimeZone: nil,
                    destinationTimeZone: dstTZ
                )
            }
        }

        // 2. "<time> [<src>] in|to <dst>"
        guard let (hour, minute, remainder) = Self.parseLeadingTime(lower) else { return nil }
        guard !remainder.isEmpty else { return nil }

        let srcTZ: TimeZone
        let dstTZ: TimeZone

        if remainder.hasPrefix("in ") || remainder.hasPrefix("to ") {
            let dstName = String(remainder.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            guard let resolvedDst = Self.resolveTimeZone(dstName) else { return nil }
            srcTZ = localTimeZone
            dstTZ = resolvedDst
        } else if let (srcName, dstName) = Self.splitConversionKeyword(remainder, preferRightmost: false),
                  let resolvedSrc = Self.resolveTimeZone(srcName),
                  let resolvedDst = Self.resolveTimeZone(dstName) {
            srcTZ = resolvedSrc
            dstTZ = resolvedDst
        } else {
            return nil
        }

        var srcCal = Calendar(identifier: .gregorian)
        srcCal.timeZone = srcTZ
        let todayInSrc = srcCal.dateComponents([.year, .month, .day], from: now())
        var targetComps = DateComponents()
        targetComps.calendar = srcCal
        targetComps.timeZone = srcTZ
        targetComps.year = todayInSrc.year
        targetComps.month = todayInSrc.month
        targetComps.day = todayInSrc.day
        targetComps.hour = hour
        targetComps.minute = minute
        targetComps.second = 0
        guard let instant = srcCal.date(from: targetComps) else { return nil }

        return formatTimezoneResult(
            rawInput: input,
            date: instant,
            sourceTimeZone: srcTZ,
            destinationTimeZone: dstTZ
        )
    }

    private func formatTimezoneResult(
        rawInput: String,
        date: Date,
        sourceTimeZone: TimeZone?,
        destinationTimeZone: TimeZone
    ) -> LauncherCalculationResult {
        var dstCal = Calendar(identifier: .gregorian)
        dstCal.timeZone = destinationTimeZone
        let dstComps = dstCal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let timeText = String(format: "%02d:%02d", dstComps.hour ?? 0, dstComps.minute ?? 0)
        let abbr = destinationTimeZone.abbreviation(for: date) ?? ""

        var daySuffix = ""
        if let srcTZ = sourceTimeZone {
            var srcCal = Calendar(identifier: .gregorian)
            srcCal.timeZone = srcTZ
            let srcDay = srcCal.dateComponents([.year, .month, .day], from: date)
            var utcCal = Calendar(identifier: .gregorian)
            utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
            if let s = utcCal.date(from: DateComponents(year: srcDay.year, month: srcDay.month, day: srcDay.day)),
               let d = utcCal.date(from: DateComponents(year: dstComps.year, month: dstComps.month, day: dstComps.day)),
               let delta = utcCal.dateComponents([.day], from: s, to: d).day,
               delta != 0 {
                daySuffix = delta > 0 ? " (+\(delta)d)" : " (\(delta)d)"
            }
        }

        let formatted: String
        if abbr.isEmpty {
            formatted = "\(timeText)\(daySuffix)"
        } else {
            formatted = "\(timeText) \(abbr)\(daySuffix)"
        }

        return LauncherCalculationResult(
            kind: .timezone,
            expression: rawInput,
            formattedValue: formatted,
            copyValue: timeText
        )
    }

    /// Parses a leading clock time such as `14:00`, `9:30`, `2pm`, `2 pm`, `2:30pm`, `2:30 pm`
    /// followed by whitespace and returns `(hour24, minute, trimmedRemainder)`.
    private static func parseLeadingTime(_ lower: String) -> (Int, Int, String)? {
        var idx = lower.startIndex
        func advanceDigits() -> Substring {
            let start = idx
            while idx < lower.endIndex, lower[idx].isASCII, lower[idx].isNumber {
                idx = lower.index(after: idx)
            }
            return lower[start..<idx]
        }

        let hourSlice = advanceDigits()
        guard !hourSlice.isEmpty, hourSlice.count <= 2, let rawHour = Int(hourSlice) else {
            return nil
        }

        var hasColon = false
        var minute = 0
        if idx < lower.endIndex, lower[idx] == ":" {
            hasColon = true
            idx = lower.index(after: idx)
            let minSlice = advanceDigits()
            guard minSlice.count == 2, let m = Int(minSlice), (0...59).contains(m) else {
                return nil
            }
            minute = m
        }

        // Optional whitespace before am/pm
        let savedIdx = idx
        while idx < lower.endIndex, lower[idx] == " " {
            idx = lower.index(after: idx)
        }

        var meridiem: String?
        if lower[idx...].hasPrefix("am") {
            let after = lower.index(idx, offsetBy: 2)
            if after == lower.endIndex || lower[after] == " " {
                meridiem = "am"
                idx = after
            }
        } else if lower[idx...].hasPrefix("pm") {
            let after = lower.index(idx, offsetBy: 2)
            if after == lower.endIndex || lower[after] == " " {
                meridiem = "pm"
                idx = after
            }
        }

        if meridiem == nil {
            idx = savedIdx
        }

        // Require either a colon (24h/12h) or an explicit am/pm suffix so bare numbers never match
        guard hasColon || meridiem != nil else { return nil }

        // Require whitespace separator before the rest of the timezone query
        guard idx < lower.endIndex, lower[idx] == " " else { return nil }

        let hour24: Int
        if let mer = meridiem {
            guard (1...12).contains(rawHour) else { return nil }
            if mer == "am" {
                hour24 = rawHour == 12 ? 0 : rawHour
            } else {
                hour24 = rawHour == 12 ? 12 : rawHour + 12
            }
        } else {
            guard (0...23).contains(rawHour) else { return nil }
            hour24 = rawHour
        }

        let remainder = lower[idx...].trimmingCharacters(in: .whitespaces)
        return (hour24, minute, remainder)
    }

    private static let curatedTimeZones: [String: String] = [
        // Europe
        "helsinki": "Europe/Helsinki",
        "london": "Europe/London",
        "berlin": "Europe/Berlin",
        "paris": "Europe/Paris",
        "stockholm": "Europe/Stockholm",
        "amsterdam": "Europe/Amsterdam",
        "zurich": "Europe/Zurich",
        "zürich": "Europe/Zurich",
        "dublin": "Europe/Dublin",
        "madrid": "Europe/Madrid",
        "rome": "Europe/Rome",
        "vienna": "Europe/Vienna",
        "warsaw": "Europe/Warsaw",
        "prague": "Europe/Prague",
        "oslo": "Europe/Oslo",
        "copenhagen": "Europe/Copenhagen",
        "tallinn": "Europe/Tallinn",
        "lisbon": "Europe/Lisbon",
        "athens": "Europe/Athens",
        "istanbul": "Europe/Istanbul",
        // Asia / Pacific / Middle East
        "tokyo": "Asia/Tokyo",
        "singapore": "Asia/Singapore",
        "sydney": "Australia/Sydney",
        "melbourne": "Australia/Melbourne",
        "auckland": "Pacific/Auckland",
        "dubai": "Asia/Dubai",
        "hong kong": "Asia/Hong_Kong",
        "seoul": "Asia/Seoul",
        "shanghai": "Asia/Shanghai",
        "beijing": "Asia/Shanghai",
        "taipei": "Asia/Taipei",
        "bangkok": "Asia/Bangkok",
        "mumbai": "Asia/Kolkata",
        "delhi": "Asia/Kolkata",
        "bangalore": "Asia/Kolkata",
        "bengaluru": "Asia/Kolkata",
        "kolkata": "Asia/Kolkata",
        // Americas
        "nyc": "America/New_York",
        "new york": "America/New_York",
        "boston": "America/New_York",
        "miami": "America/New_York",
        "atlanta": "America/New_York",
        "sf": "America/Los_Angeles",
        "san francisco": "America/Los_Angeles",
        "la": "America/Los_Angeles",
        "los angeles": "America/Los_Angeles",
        "seattle": "America/Los_Angeles",
        "chicago": "America/Chicago",
        "dallas": "America/Chicago",
        "austin": "America/Chicago",
        "houston": "America/Chicago",
        "denver": "America/Denver",
        "phoenix": "America/Phoenix",
        "toronto": "America/Toronto",
        "vancouver": "America/Vancouver",
        "montreal": "America/Toronto",
        "mexico city": "America/Mexico_City",
        "sao paulo": "America/Sao_Paulo",
        "são paulo": "America/Sao_Paulo",
        // Abbreviations
        "utc": "UTC",
        "gmt": "GMT",
        "bst": "Europe/London",
        "cet": "Europe/Berlin",
        "cest": "Europe/Berlin",
        "eet": "Europe/Helsinki",
        "eest": "Europe/Helsinki",
        "est": "America/New_York",
        "edt": "America/New_York",
        "pst": "America/Los_Angeles",
        "pdt": "America/Los_Angeles",
        "cst": "America/Chicago",
        "cdt": "America/Chicago",
        "mst": "America/Denver",
        "mdt": "America/Denver",
        "ist": "Asia/Kolkata",
        "jst": "Asia/Tokyo",
        "aest": "Australia/Sydney",
        "aedt": "Australia/Sydney",
        "sgt": "Asia/Singapore",
    ]

    private static let knownCityTimeZones: [String: String] = {
        let validRegions: Set<String> = [
            "Africa", "America", "Antarctica", "Arctic", "Asia",
            "Atlantic", "Australia", "Europe", "Indian", "Pacific",
        ]
        var map: [String: String] = [:]
        for identifier in TimeZone.knownTimeZoneIdentifiers {
            let parts = identifier.split(separator: "/")
            guard parts.count >= 2, validRegions.contains(String(parts[0])) else { continue }
            map[identifier.lowercased()] = identifier
            let city = parts.last!.replacingOccurrences(of: "_", with: " ").lowercased()
            if city.count >= 3, map[city] == nil {
                map[city] = identifier
            }
        }
        return map
    }()

    private static func resolveTimeZone(_ name: String) -> TimeZone? {
        let key = collapseSpaces(name).lowercased()
        guard !key.isEmpty else { return nil }
        if let id = curatedTimeZones[key] {
            return TimeZone(identifier: id)
        }
        if let id = knownCityTimeZones[key] {
            return TimeZone(identifier: id)
        }
        return nil
    }

    // MARK: - Base Conversions

    private enum NumberBase {
        case dec, hex, bin, oct

        init?(keyword: String) {
            switch keyword {
            case "dec", "decimal", "base10", "base 10": self = .dec
            case "hex", "hexadecimal", "base16", "base 16": self = .hex
            case "bin", "binary", "base2", "base 2": self = .bin
            case "oct", "octal", "base8", "base 8": self = .oct
            default: return nil
            }
        }

        func format(magnitude: UInt64, isNegative: Bool) -> String {
            let sign = isNegative && magnitude != 0 ? "-" : ""
            switch self {
            case .dec:
                return "\(sign)\(magnitude)"
            case .hex:
                return "\(sign)0x\(String(magnitude, radix: 16, uppercase: true))"
            case .bin:
                return "\(sign)0b\(String(magnitude, radix: 2))"
            case .oct:
                return "\(sign)0o\(String(magnitude, radix: 8))"
            }
        }
    }

    private func evaluateBaseConversion(_ input: String) -> LauncherCalculationResult? {
        let normalized = Self.collapseSpaces(input)
        let lower = normalized.lowercased()

        // 1. Explicit "<integer> in|to <base>"
        if let (lhs, rhs) = Self.splitConversionKeyword(lower, preferRightmost: true),
           let targetBase = NumberBase(keyword: rhs),
           let parsed = Self.parseIntegerLiteral(lhs, requirePrefix: false) {
            let formatted = targetBase.format(magnitude: parsed.magnitude, isNegative: parsed.isNegative)
            return LauncherCalculationResult(
                kind: .baseConversion,
                expression: input,
                formattedValue: formatted,
                copyValue: formatted
            )
        }

        // 2. Bare prefixed literal: 0xff -> 255, 0b1010 -> 10, 0o755 -> 493
        if let parsed = Self.parseIntegerLiteral(lower, requirePrefix: true) {
            let formatted = NumberBase.dec.format(magnitude: parsed.magnitude, isNegative: parsed.isNegative)
            return LauncherCalculationResult(
                kind: .baseConversion,
                expression: input,
                formattedValue: formatted,
                copyValue: formatted
            )
        }

        return nil
    }

    private static func parseIntegerLiteral(
        _ text: String,
        requirePrefix: Bool
    ) -> (magnitude: UInt64, isNegative: Bool)? {
        var s = text.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }

        var isNegative = false
        if s.hasPrefix("-") {
            isNegative = true
            s.removeFirst()
        } else if s.hasPrefix("+") {
            s.removeFirst()
        }
        guard !s.isEmpty else { return nil }

        let radix: Int
        let digitsRaw: String
        if s.hasPrefix("0x") {
            radix = 16
            digitsRaw = String(s.dropFirst(2))
        } else if s.hasPrefix("0b") {
            radix = 2
            digitsRaw = String(s.dropFirst(2))
        } else if s.hasPrefix("0o") {
            radix = 8
            digitsRaw = String(s.dropFirst(2))
        } else {
            guard !requirePrefix else { return nil }
            radix = 10
            digitsRaw = s
        }

        let cleaned = digitsRaw.replacingOccurrences(of: "_", with: "")
        guard !cleaned.isEmpty, !digitsRaw.hasPrefix("_"), !digitsRaw.hasSuffix("_") else {
            return nil
        }
        guard let value = UInt64(cleaned, radix: radix) else { return nil }
        return (value, isNegative)
    }

    // MARK: - Unit Conversions

    private enum UnitSpec: Sendable {
        case length(UnitLength, display: String)
        case mass(UnitMass, display: String)
        case temperature(UnitTemperature, display: String)
        case area(UnitArea, display: String)
        case volume(UnitVolume, display: String)
        case speed(UnitSpeed, display: String)
        case duration(UnitDuration, display: String)
        case storage(UnitInformationStorage, display: String)
        case css(pxPerUnit: Double, display: String)

        var displaySymbol: String {
            switch self {
            case .length(_, let d),
                 .mass(_, let d),
                 .temperature(_, let d),
                 .area(_, let d),
                 .volume(_, let d),
                 .speed(_, let d),
                 .duration(_, let d),
                 .storage(_, let d),
                 .css(_, let d):
                return d
            }
        }

        func convert(_ value: Double, to target: UnitSpec) -> Double? {
            switch (self, target) {
            case (.length(let src, _), .length(let dst, _)):
                return Measurement(value: value, unit: src).converted(to: dst).value
            case (.mass(let src, _), .mass(let dst, _)):
                return Measurement(value: value, unit: src).converted(to: dst).value
            case (.temperature(let src, _), .temperature(let dst, _)):
                return Measurement(value: value, unit: src).converted(to: dst).value
            case (.area(let src, _), .area(let dst, _)):
                return Measurement(value: value, unit: src).converted(to: dst).value
            case (.volume(let src, _), .volume(let dst, _)):
                return Measurement(value: value, unit: src).converted(to: dst).value
            case (.speed(let src, _), .speed(let dst, _)):
                return Measurement(value: value, unit: src).converted(to: dst).value
            case (.duration(let src, _), .duration(let dst, _)):
                return Measurement(value: value, unit: src).converted(to: dst).value
            case (.storage(let src, _), .storage(let dst, _)):
                return Measurement(value: value, unit: src).converted(to: dst).value
            case (.css(let srcPx, _), .css(let dstPx, _)):
                return (value * srcPx) / dstPx
            default:
                return nil
            }
        }
    }

    private static let durationDays = UnitDuration(
        symbol: "d",
        converter: UnitConverterLinear(coefficient: 86_400)
    )
    private static let durationWeeks = UnitDuration(
        symbol: "wk",
        converter: UnitConverterLinear(coefficient: 604_800)
    )

    private static let unitTable: [String: UnitSpec] = {
        var table: [String: UnitSpec] = [:]
        func add(_ keys: [String], _ spec: UnitSpec) {
            for key in keys { table[key] = spec }
        }

        // Length
        add(["mm", "millimeter", "millimeters", "millimetre", "millimetres"], .length(.millimeters, display: "mm"))
        add(["cm", "centimeter", "centimeters", "centimetre", "centimetres"], .length(.centimeters, display: "cm"))
        add(["m", "meter", "meters", "metre", "metres"], .length(.meters, display: "m"))
        add(["km", "kilometer", "kilometers", "kilometre", "kilometres"], .length(.kilometers, display: "km"))
        add(["in", "inch", "inches"], .length(.inches, display: "in"))
        add(["ft", "foot", "feet"], .length(.feet, display: "ft"))
        add(["yd", "yard", "yards"], .length(.yards, display: "yd"))
        add(["mi", "mile", "miles"], .length(.miles, display: "mi"))

        // Mass
        add(["mg", "milligram", "milligrams"], .mass(.milligrams, display: "mg"))
        add(["g", "gram", "grams"], .mass(.grams, display: "g"))
        add(["kg", "kilogram", "kilograms"], .mass(.kilograms, display: "kg"))
        add(["oz", "ounce", "ounces"], .mass(.ounces, display: "oz"))
        add(["lb", "lbs", "pound", "pounds"], .mass(.pounds, display: "lb"))

        // Temperature
        add(["c", "°c", "celsius"], .temperature(.celsius, display: "°C"))
        add(["f", "°f", "fahrenheit"], .temperature(.fahrenheit, display: "°F"))
        add(["k", "kelvin"], .temperature(.kelvin, display: "K"))

        // Area
        add(["m2", "sqm", "m²"], .area(.squareMeters, display: "m²"))
        add(["km2", "km²"], .area(.squareKilometers, display: "km²"))
        add(["cm2", "cm²"], .area(.squareCentimeters, display: "cm²"))
        add(["ft2", "sqft", "ft²"], .area(.squareFeet, display: "ft²"))
        add(["acre", "acres"], .area(.acres, display: "acres"))
        add(["ha", "hectare", "hectares"], .area(.hectares, display: "ha"))

        // Volume
        add(["ml", "milliliter", "milliliters", "millilitre", "millilitres"], .volume(.milliliters, display: "ml"))
        add(["l", "liter", "liters", "litre", "litres"], .volume(.liters, display: "L"))
        add(["gal", "gallon", "gallons"], .volume(.gallons, display: "gal"))
        add(["cup", "cups"], .volume(.cups, display: "cups"))
        add(["floz", "fl oz"], .volume(.fluidOunces, display: "fl oz"))

        // Speed
        add(["m/s", "mps"], .speed(.metersPerSecond, display: "m/s"))
        add(["km/h", "kmh", "kph"], .speed(.kilometersPerHour, display: "km/h"))
        add(["mph"], .speed(.milesPerHour, display: "mph"))
        add(["kn", "kt", "knot", "knots"], .speed(.knots, display: "kn"))

        // Duration
        add(["ms", "millisecond", "milliseconds"], .duration(.milliseconds, display: "ms"))
        add(["s", "sec", "secs", "second", "seconds"], .duration(.seconds, display: "s"))
        add(["min", "mins", "minute", "minutes"], .duration(.minutes, display: "min"))
        add(["h", "hr", "hrs", "hour", "hours"], .duration(.hours, display: "h"))
        add(["d", "day", "days"], .duration(durationDays, display: "d"))
        add(["wk", "week", "weeks"], .duration(durationWeeks, display: "wk"))

        // Information storage: explicit SI (1000) vs binary IEC (1024)
        add(["b", "byte", "bytes"], .storage(.bytes, display: "B"))
        add(["kb", "kilobyte", "kilobytes"], .storage(.kilobytes, display: "KB"))
        add(["mb", "megabyte", "megabytes"], .storage(.megabytes, display: "MB"))
        add(["gb", "gigabyte", "gigabytes"], .storage(.gigabytes, display: "GB"))
        add(["tb", "terabyte", "terabytes"], .storage(.terabytes, display: "TB"))
        add(["kib", "kibibyte", "kibibytes"], .storage(.kibibytes, display: "KiB"))
        add(["mib", "mebibyte", "mebibytes"], .storage(.mebibytes, display: "MiB"))
        add(["gib", "gibibyte", "gibibytes"], .storage(.gibibytes, display: "GiB"))
        add(["tib", "tebibyte", "tebibytes"], .storage(.tebibytes, display: "TiB"))

        // CSS (base 16 px = 1 rem, 1 pt = 4/3 px)
        add(["px"], .css(pxPerUnit: 1.0, display: "px"))
        add(["rem"], .css(pxPerUnit: 16.0, display: "rem"))
        add(["pt"], .css(pxPerUnit: 4.0 / 3.0, display: "pt"))

        return table
    }()

    /// Sorted longest-first so suffix matching (e.g. `100km/h` -> `km/h` before `h`) picks the full unit.
    private static let unitKeysLongestFirst: [String] = unitTable.keys.sorted { $0.count > $1.count }

    private func evaluateUnitConversion(_ input: String) -> LauncherCalculationResult? {
        let normalized = Self.collapseSpaces(input)
        let lower = normalized.lowercased()

        // Try every whitespace-delimited "in" / "to" split (needed for queries like "10 in in cm").
        for (lhs, rhs) in Self.allConversionSplits(lower) {
            guard let dstUnit = Self.unitTable[rhs] else { continue }
            guard let (value, srcUnit) = Self.parseQuantity(lhs) else { continue }
            guard let converted = srcUnit.convert(value, to: dstUnit), converted.isFinite else {
                continue
            }
            guard let numberString = Self.formatNumber(converted, maxFractionDigits: 4) else {
                continue
            }
            let display = "\(numberString) \(dstUnit.displaySymbol)"
            return LauncherCalculationResult(
                kind: .unitConversion,
                expression: input,
                formattedValue: display,
                copyValue: numberString
            )
        }
        return nil
    }

    private static func parseQuantity(_ text: String) -> (Double, UnitSpec)? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        // Check multi-word and single-word units from longest to shortest
        for key in unitKeysLongestFirst {
            guard trimmed.hasSuffix(key), trimmed.count > key.count else { continue }
            let splitIndex = trimmed.index(trimmed.endIndex, offsetBy: -key.count)
            let before = trimmed[..<splitIndex]
            guard let lastBefore = before.last else { continue }

            // Must be separated by whitespace, OR directly attached to a digit or closing paren
            let validBoundary = lastBefore == " " || (lastBefore.isASCII && lastBefore.isNumber) || lastBefore == ")"
            guard validBoundary else { continue }

            let exprText = before.trimmingCharacters(in: .whitespaces)
            guard !exprText.isEmpty else { continue }
            guard let parsed = evaluateExpression(exprText, requireOperation: false) else { continue }
            guard !parsed.usedPercentage else { continue }
            guard let spec = unitTable[key] else { continue }
            return (parsed.value, spec)
        }
        return nil
    }

    // MARK: - Percentage Phrase ("X% of Y")

    private func evaluatePercentagePhrase(_ input: String) -> LauncherCalculationResult? {
        let normalized = Self.collapseSpaces(input)
        let lower = normalized.lowercased()

        guard let range = lower.range(of: "% of ") else { return nil }
        let lhsText = String(lower[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
        let rhsText = String(lower[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !lhsText.isEmpty, !rhsText.isEmpty else { return nil }

        guard let pct = Self.evaluateExpression(lhsText, requireOperation: false),
              !pct.usedPercentage,
              let base = Self.evaluateExpression(rhsText, requireOperation: false),
              !base.usedPercentage else {
            return nil
        }

        let value = (pct.value / 100.0) * base.value
        guard let formatted = Self.formatNumber(value, maxFractionDigits: 8) else { return nil }
        return LauncherCalculationResult(
            kind: .percentage,
            expression: input,
            formattedValue: formatted,
            copyValue: formatted
        )
    }

    // MARK: - Arithmetic & Inline Percentages

    private func evaluateArithmetic(_ input: String) -> LauncherCalculationResult? {
        guard let parsed = Self.evaluateExpression(input, requireOperation: true) else {
            return nil
        }
        guard let formatted = Self.formatNumber(parsed.value, maxFractionDigits: 8) else {
            return nil
        }
        return LauncherCalculationResult(
            kind: parsed.usedPercentage ? .percentage : .arithmetic,
            expression: input,
            formattedValue: formatted,
            copyValue: formatted
        )
    }

    // MARK: - Recursive-Descent Expression Parser

    private enum Token: Equatable {
        case number(Double)
        case identifier(String)
        case plus
        case minus
        case star
        case slash
        case caret
        case percent
        case lparen
        case rparen
    }

    private struct ExpressionOutcome {
        let value: Double
        let hasOperation: Bool
        let usedPercentage: Bool
    }

    private static func evaluateExpression(_ input: String, requireOperation: Bool) -> ExpressionOutcome? {
        guard let tokens = tokenize(input), !tokens.isEmpty else { return nil }
        var parser = ExpressionParser(tokens: tokens)
        guard let value = parser.parseExpression(),
              parser.isAtEnd,
              value.isFinite else {
            return nil
        }
        if requireOperation && !parser.hasOperation {
            return nil
        }
        return ExpressionOutcome(
            value: value,
            hasOperation: parser.hasOperation,
            usedPercentage: parser.usedPercentage
        )
    }

    private static func tokenize(_ input: String) -> [Token]? {
        var tokens: [Token] = []
        let chars = Array(input)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if ch.isWhitespace {
                i += 1
                continue
            }

            // Number literal (supports '.' and Finnish decimal ',', plus scientific notation e.g. 1e5)
            if (ch.isASCII && ch.isNumber)
                || ((ch == "." || ch == ",") && i + 1 < chars.count && chars[i + 1].isASCII && chars[i + 1].isNumber) {
                var numStr = ""
                var hasSeparator = false
                while i < chars.count {
                    let c = chars[i]
                    if c.isASCII && c.isNumber {
                        numStr.append(c)
                        i += 1
                    } else if c == "." || c == "," {
                        if hasSeparator { return nil }
                        hasSeparator = true
                        numStr.append(".")
                        i += 1
                    } else {
                        break
                    }
                }
                // Trailing dot/comma without fractional digits is invalid (e.g. "12,")
                if numStr.hasSuffix(".") { return nil }

                // Optional scientific exponent only when immediately followed by [+-]?digit+
                if i < chars.count, chars[i] == "e" || chars[i] == "E" {
                    var j = i + 1
                    if j < chars.count, chars[j] == "+" || chars[j] == "-" {
                        j += 1
                    }
                    let expStart = j
                    while j < chars.count, chars[j].isASCII, chars[j].isNumber {
                        j += 1
                    }
                    if j > expStart {
                        numStr.append(contentsOf: chars[i..<j])
                        i = j
                    } else {
                        // Trailing letter immediately attached to number (e.g. "2e", "1password", "2fa")
                        return nil
                    }
                }

                // Reject letters immediately attached to a number (e.g. "1password", "2fa", "4k", "1080p")
                if i < chars.count, chars[i].isLetter {
                    return nil
                }

                guard let value = Double(numStr), value.isFinite else { return nil }
                tokens.append(.number(value))
                continue
            }

            // Identifier (math function or constant)
            if ch == "π" {
                tokens.append(.identifier("pi"))
                i += 1
                continue
            }
            if ch.isASCII && ch.isLetter {
                let start = i
                while i < chars.count, chars[i].isASCII && (chars[i].isLetter || chars[i].isNumber) {
                    i += 1
                }
                let word = String(chars[start..<i]).lowercased()
                tokens.append(.identifier(word))
                continue
            }

            switch ch {
            case "+": tokens.append(.plus)
            case "-", "−": tokens.append(.minus)
            case "*", "×": tokens.append(.star)
            case "/", "÷": tokens.append(.slash)
            case "^": tokens.append(.caret)
            case "%": tokens.append(.percent)
            case "(": tokens.append(.lparen)
            case ")": tokens.append(.rparen)
            default:
                return nil
            }
            i += 1
        }

        return tokens
    }

    private struct ExpressionParser {
        private static let maxDepth = 64

        let tokens: [Token]
        var index = 0
        var depth = 0
        var hasOperation = false
        var usedPercentage = false

        var isAtEnd: Bool { index >= tokens.count }

        private func peek(_ offset: Int = 0) -> Token? {
            let target = index + offset
            guard target >= 0 && target < tokens.count else { return nil }
            return tokens[target]
        }

        private mutating func consume() -> Token? {
            guard index < tokens.count else { return nil }
            let token = tokens[index]
            index += 1
            return token
        }

        private struct TermValue {
            let value: Double
            let isPostfixPercent: Bool
        }

        mutating func parseExpression() -> Double? {
            guard let term = parseAdditive() else { return nil }
            // Bare postfix percentage (e.g. "20%") without an additive/multiplicative host is not valid
            guard !term.isPostfixPercent else { return nil }
            return term.value
        }

        private mutating func parseAdditive() -> TermValue? {
            guard var left = parseMultiplicative() else { return nil }

            while let op = peek(), op == .plus || op == .minus {
                if left.isPostfixPercent { return nil }
                _ = consume()
                guard let right = parseMultiplicative() else { return nil }
                hasOperation = true

                if right.isPostfixPercent {
                    usedPercentage = true
                    let delta = left.value * (right.value / 100.0)
                    let combined = (op == .plus) ? (left.value + delta) : (left.value - delta)
                    guard combined.isFinite else { return nil }
                    left = TermValue(value: combined, isPostfixPercent: false)
                } else {
                    let combined = (op == .plus) ? (left.value + right.value) : (left.value - right.value)
                    guard combined.isFinite else { return nil }
                    left = TermValue(value: combined, isPostfixPercent: false)
                }
            }
            return left
        }

        private mutating func parseMultiplicative() -> TermValue? {
            guard var left = parseUnaryWithOptionalPercent() else { return nil }

            while let op = peek() {
                switch op {
                case .star, .slash:
                    _ = consume()
                    guard let right = parseUnaryWithOptionalPercent() else { return nil }
                    hasOperation = true

                    let lhsVal: Double
                    if left.isPostfixPercent {
                        usedPercentage = true
                        lhsVal = left.value / 100.0
                    } else {
                        lhsVal = left.value
                    }

                    let rhsVal: Double
                    if right.isPostfixPercent {
                        usedPercentage = true
                        rhsVal = right.value / 100.0
                    } else {
                        rhsVal = right.value
                    }

                    let combined: Double
                    if op == .star {
                        combined = lhsVal * rhsVal
                    } else {
                        guard rhsVal != 0 else { return nil }
                        combined = lhsVal / rhsVal
                    }
                    guard combined.isFinite else { return nil }
                    left = TermValue(value: combined, isPostfixPercent: false)

                case .percent:
                    // Binary modulo only when followed by a primary operand (number, identifier, or '(')
                    guard isBinaryModuloStart(peek(1)) else { return left }
                    if left.isPostfixPercent { return nil }
                    _ = consume()
                    guard let right = parseUnary() else { return nil }
                    guard right != 0 else { return nil }
                    let remainder = left.value.truncatingRemainder(dividingBy: right)
                    guard remainder.isFinite else { return nil }
                    hasOperation = true
                    left = TermValue(value: remainder, isPostfixPercent: false)

                default:
                    return left
                }
            }
            return left
        }

        private func isBinaryModuloStart(_ token: Token?) -> Bool {
            switch token {
            case .number, .identifier, .lparen:
                return true
            default:
                return false
            }
        }

        private mutating func parseUnaryWithOptionalPercent() -> TermValue? {
            guard let val = parseUnary() else { return nil }
            if peek() == .percent && !isBinaryModuloStart(peek(1)) {
                _ = consume()
                return TermValue(value: val, isPostfixPercent: true)
            }
            return TermValue(value: val, isPostfixPercent: false)
        }

        private mutating func parseUnary() -> Double? {
            guard depth < Self.maxDepth else { return nil }
            depth += 1
            defer { depth -= 1 }

            if peek() == .minus {
                _ = consume()
                guard let val = parseUnary() else { return nil }
                return -val
            }
            if peek() == .plus {
                _ = consume()
                return parseUnary()
            }
            return parsePower()
        }

        private mutating func parsePower() -> Double? {
            guard let base = parsePrimary() else { return nil }
            if peek() == .caret {
                _ = consume()
                // Right-associative: 2^3^2 == 2^(3^2), and supports 2^-3
                guard let exponent = parseUnary() else { return nil }
                let result = pow(base, exponent)
                guard result.isFinite else { return nil }
                hasOperation = true
                return result
            }
            return base
        }

        private mutating func parsePrimary() -> Double? {
            guard depth < Self.maxDepth else { return nil }
            depth += 1
            defer { depth -= 1 }

            guard let token = consume() else { return nil }
            switch token {
            case .number(let n):
                return n

            case .lparen:
                guard let val = parseExpression() else { return nil }
                guard consume() == .rparen else { return nil }
                return val

            case .identifier(let name):
                if peek() == .lparen {
                    _ = consume()
                    guard let arg = parseExpression() else { return nil }
                    guard consume() == .rparen else { return nil }
                    guard let result = applyFunction(name, to: arg), result.isFinite else { return nil }
                    hasOperation = true
                    return result
                }
                switch name {
                case "pi":
                    return Double.pi
                case "e":
                    return Foundation.exp(1.0)
                default:
                    return nil
                }

            default:
                return nil
            }
        }

        private func applyFunction(_ name: String, to x: Double) -> Double? {
            switch name {
            case "sqrt":
                guard x >= 0 else { return nil }
                return Foundation.sqrt(x)
            case "abs":
                return Swift.abs(x)
            case "round":
                return x.rounded()
            case "floor":
                return Foundation.floor(x)
            case "ceil":
                return Foundation.ceil(x)
            case "sin":
                return snapTrigZero(Foundation.sin(x))
            case "cos":
                return snapTrigZero(Foundation.cos(x))
            case "tan":
                // Reject poles where cos(x) is effectively 0
                if Swift.abs(Foundation.cos(x)) < 1e-12 { return nil }
                return snapTrigZero(Foundation.tan(x))
            case "log":
                guard x > 0 else { return nil }
                return Foundation.log10(x)
            case "ln":
                guard x > 0 else { return nil }
                return Foundation.log(x)
            default:
                return nil
            }
        }

        private func snapTrigZero(_ value: Double) -> Double {
            Swift.abs(value) < 1e-12 ? 0.0 : value
        }
    }

    // MARK: - Helpers

    private static func collapseSpaces(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Returns all `(lhs, rhs)` splits around whitespace-delimited `" in "` or `" to "`.
    private static func allConversionSplits(_ lower: String) -> [(String, String)] {
        let words = lower.split(separator: " ", omittingEmptySubsequences: true)
        guard words.count >= 3 else { return [] }
        var results: [(String, String)] = []
        for i in 1..<(words.count - 1) {
            if words[i] == "in" || words[i] == "to" {
                let lhs = words[0..<i].joined(separator: " ")
                let rhs = words[(i + 1)...].joined(separator: " ")
                results.append((lhs, rhs))
            }
        }
        return results
    }

    private static func splitConversionKeyword(
        _ lower: String,
        preferRightmost: Bool
    ) -> (String, String)? {
        let splits = allConversionSplits(lower)
        return preferRightmost ? splits.last : splits.first
    }

    private static func formatNumber(_ value: Double, maxFractionDigits: Int) -> String? {
        guard value.isFinite else { return nil }
        let clean = value == 0 ? 0.0 : value

        if clean != 0 && (abs(clean) >= 1e15 || abs(clean) < 1e-9) {
            return String(format: "%g", clean)
        }

        var digits = maxFractionDigits
        if clean != 0 && abs(clean) < 0.01 {
            digits = max(digits, 8)
        }

        var formatted = String(format: "%.*f", digits, clean)
        if formatted.contains(".") {
            while formatted.last == "0" { formatted.removeLast() }
            if formatted.last == "." { formatted.removeLast() }
        }
        if formatted == "-0" { formatted = "0" }
        return formatted
    }
}
