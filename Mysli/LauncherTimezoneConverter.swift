import Foundation

/// Offline timezone lookup and clock-time converter for `LauncherCalculator`.
///
/// City names map to seasonal IANA zones (observing DST for the current date), while explicit
/// standard/daylight abbreviations (`EST`, `EDT`, `BST`, `CET`, `CEST`, etc.) map to fixed UTC
/// offsets with explicit labels so `14:00 EDT in Helsinki` never silently shifts in winter.
enum LauncherTimezoneConverter {
    struct ResolvedTimeZone: Sendable {
        let timeZone: TimeZone
        let labelOverride: String?
    }

    static func evaluate(
        raw: String,
        lower: String,
        now: @Sendable () -> Date,
        localTimeZone: TimeZone
    ) -> LauncherCalculationResult? {
        // 1. "time in <place>" / "now in <place>"
        for prefix in ["time in ", "now in "] {
            if lower.hasPrefix(prefix) {
                let place = String(lower.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                guard let dst = resolveTimeZone(place, localTimeZone: localTimeZone) else { return nil }
                return formatResult(
                    rawInput: raw,
                    date: now(),
                    sourceTimeZone: nil,
                    destination: dst
                )
            }
        }

        // 2. "<time> [<src>] in|to <dst>"
        guard let (hour, minute, remainder) = parseLeadingTime(lower), !remainder.isEmpty else {
            return nil
        }

        let srcTZ: TimeZone
        let dst: ResolvedTimeZone

        if remainder.hasPrefix("in ") || remainder.hasPrefix("to ") {
            let dstName = String(remainder.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            guard let resolvedDst = resolveTimeZone(dstName, localTimeZone: localTimeZone) else { return nil }
            srcTZ = localTimeZone
            dst = resolvedDst
        } else if let (srcName, dstName) = LauncherCalculator.splitConversionKeyword(remainder, preferRightmost: false),
                  let resolvedSrc = resolveTimeZone(srcName, localTimeZone: localTimeZone),
                  let resolvedDst = resolveTimeZone(dstName, localTimeZone: localTimeZone) {
            srcTZ = resolvedSrc.timeZone
            dst = resolvedDst
        } else {
            return nil
        }

        let currentNow = now()
        let srcCal = LauncherCalculator.gregorianCalendar(in: srcTZ)
        guard let instant = resolveClockInstant(
            hour: hour,
            minute: minute,
            referenceDate: currentNow,
            in: srcCal,
            timeZone: srcTZ
        ) else {
            return nil
        }

        return formatResult(
            rawInput: raw,
            date: instant,
            sourceTimeZone: srcTZ,
            destination: dst
        )
    }

    private static func resolveClockInstant(
        hour: Int,
        minute: Int,
        referenceDate: Date,
        in calendar: Calendar,
        timeZone: TimeZone
    ) -> Date? {
        let dayStart = calendar.startOfDay(for: referenceDate)
        let matchComps = DateComponents(hour: hour, minute: minute, second: 0)
        if let resolved = calendar.nextDate(
            after: dayStart.addingTimeInterval(-1),
            matching: matchComps,
            matchingPolicy: .nextTimePreservingSmallerComponents,
            repeatedTimePolicy: .first
        ) {
            return resolved
        }
        let today = calendar.dateComponents([.year, .month, .day], from: referenceDate)
        var fallback = DateComponents()
        fallback.calendar = calendar
        fallback.timeZone = timeZone
        fallback.year = today.year
        fallback.month = today.month
        fallback.day = today.day
        fallback.hour = hour
        fallback.minute = minute
        fallback.second = 0
        return calendar.date(from: fallback)
    }

    private static func formatResult(
        rawInput: String,
        date: Date,
        sourceTimeZone: TimeZone?,
        destination: ResolvedTimeZone
    ) -> LauncherCalculationResult {
        let dstCal = LauncherCalculator.gregorianCalendar(in: destination.timeZone)
        let dstComps = dstCal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let timeText = String(format: "%02d:%02d", dstComps.hour ?? 0, dstComps.minute ?? 0)
        let abbr = destination.labelOverride ?? destination.timeZone.abbreviation(for: date) ?? ""

        var daySuffix = ""
        if let srcTZ = sourceTimeZone {
            let srcCal = LauncherCalculator.gregorianCalendar(in: srcTZ)
            let srcDay = srcCal.dateComponents([.year, .month, .day], from: date)
            let utcCal = LauncherCalculator.gregorianCalendar(in: .gmt)
            if let s = utcCal.date(from: DateComponents(year: srcDay.year, month: srcDay.month, day: srcDay.day)),
               let d = utcCal.date(from: DateComponents(year: dstComps.year, month: dstComps.month, day: dstComps.day)),
               let delta = utcCal.dateComponents([.day], from: s, to: d).day,
               delta != 0 {
                daySuffix = delta > 0 ? " (+\(delta)d)" : " (\(delta)d)"
            }
        }

        let formatted = abbr.isEmpty ? "\(timeText)\(daySuffix)" : "\(timeText) \(abbr)\(daySuffix)"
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

    /// Explicit standard/daylight abbreviations mapped to fixed UTC offsets so seasonal IANA rules
    /// never silently reinterpret an unambiguous abbreviation like `EDT` or `BST`.
    private static let fixedAbbreviations: [String: (seconds: Int, label: String)] = [
        "utc": (0, "UTC"),
        "gmt": (0, "GMT"),
        "bst": (1 * 3600, "BST"),
        "cet": (1 * 3600, "CET"),
        "cest": (2 * 3600, "CEST"),
        "eet": (2 * 3600, "EET"),
        "eest": (3 * 3600, "EEST"),
        "est": (-5 * 3600, "EST"),
        "edt": (-4 * 3600, "EDT"),
        "pst": (-8 * 3600, "PST"),
        "pdt": (-7 * 3600, "PDT"),
        "cst": (-6 * 3600, "CST"),
        "cdt": (-5 * 3600, "CDT"),
        "mst": (-7 * 3600, "MST"),
        "mdt": (-6 * 3600, "MDT"),
        "ist": (19_800, "IST"),
        "jst": (9 * 3600, "JST"),
        "aest": (10 * 3600, "AEST"),
        "aedt": (11 * 3600, "AEDT"),
        "sgt": (8 * 3600, "SGT"),
    ]

    private static let cityTimeZones: [String: String] = [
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
        "et": "America/New_York",
        "pt": "America/Los_Angeles",
        "ct": "America/Chicago",
        "mt": "America/Denver",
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

    private static func resolveTimeZone(_ name: String, localTimeZone: TimeZone) -> ResolvedTimeZone? {
        let key = name.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return nil }
        if key == "local" || key == "here" {
            return ResolvedTimeZone(timeZone: localTimeZone, labelOverride: nil)
        }
        if let fixed = fixedAbbreviations[key] {
            let tz = fixed.seconds == 0 ? TimeZone.gmt : TimeZone(secondsFromGMT: fixed.seconds)
            guard let tz else { return nil }
            return ResolvedTimeZone(timeZone: tz, labelOverride: fixed.label)
        }
        if let id = cityTimeZones[key], let tz = TimeZone(identifier: id) {
            return ResolvedTimeZone(timeZone: tz, labelOverride: nil)
        }
        if let id = knownCityTimeZones[key], let tz = TimeZone(identifier: id) {
            return ResolvedTimeZone(timeZone: tz, labelOverride: nil)
        }
        return nil
    }
}
