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

        let normalized = Self.collapseSpaces(trimmed)
        let lower = normalized.lowercased()

        if let result = LauncherDateMath.evaluate(
            raw: normalized,
            lower: lower,
            now: now,
            calendar: calendar,
            localTimeZone: localTimeZone
        ) {
            return result
        }
        if let result = LauncherTimezoneConverter.evaluate(
            raw: normalized,
            lower: lower,
            now: now,
            localTimeZone: localTimeZone
        ) {
            return result
        }
        if let result = evaluateBaseConversion(raw: normalized, lower: lower) {
            return result
        }
        if let result = LauncherUnitConverter.evaluate(raw: normalized, lower: lower) {
            return result
        }
        if let result = evaluatePercentagePhrase(raw: normalized, lower: lower) {
            return result
        }
        if let result = evaluateArithmetic(raw: normalized) {
            return result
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

    private func evaluateBaseConversion(raw: String, lower: String) -> LauncherCalculationResult? {
        // 1. Explicit "<integer> in|to <base>"
        if let (lhs, rhs) = Self.splitConversionKeyword(lower, preferRightmost: true),
           let targetBase = NumberBase(keyword: rhs),
           let parsed = Self.parseIntegerLiteral(lhs, requirePrefix: false) {
            let formatted = targetBase.format(magnitude: parsed.magnitude, isNegative: parsed.isNegative)
            return LauncherCalculationResult(
                kind: .baseConversion,
                expression: raw,
                formattedValue: formatted,
                copyValue: formatted
            )
        }

        // 2. Bare prefixed literal: 0xff -> 255, 0b1010 -> 10, 0o755 -> 493
        if let parsed = Self.parseIntegerLiteral(lower, requirePrefix: true) {
            let formatted = NumberBase.dec.format(magnitude: parsed.magnitude, isNegative: parsed.isNegative)
            return LauncherCalculationResult(
                kind: .baseConversion,
                expression: raw,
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
        if s.hasPrefix("-") || s.hasPrefix("−") {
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

    // MARK: - Percentage Phrase ("X% of Y")

    private func evaluatePercentagePhrase(raw: String, lower: String) -> LauncherCalculationResult? {
        guard let range = lower.range(of: "% of ") else { return nil }
        let lhsText = String(lower[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
        let rhsText = String(lower[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !lhsText.isEmpty, !rhsText.isEmpty else { return nil }

        guard let pct = LauncherExpressionParser.evaluate(lhsText, requireOperation: false),
              !pct.usedPercentage,
              let base = LauncherExpressionParser.evaluate(rhsText, requireOperation: false),
              !base.usedPercentage else {
            return nil
        }

        let value = (pct.value / 100.0) * base.value
        guard let formatted = Self.formatNumber(value, maxFractionDigits: 8) else { return nil }
        return LauncherCalculationResult(
            kind: .percentage,
            expression: raw,
            formattedValue: formatted,
            copyValue: formatted
        )
    }

    // MARK: - Arithmetic & Inline Percentages

    private func evaluateArithmetic(raw: String) -> LauncherCalculationResult? {
        guard let parsed = LauncherExpressionParser.evaluate(raw, requireOperation: true) else {
            return nil
        }
        guard let formatted = Self.formatNumber(parsed.value, maxFractionDigits: 8) else {
            return nil
        }
        return LauncherCalculationResult(
            kind: parsed.usedPercentage ? .percentage : .arithmetic,
            expression: raw,
            formattedValue: formatted,
            copyValue: formatted
        )
    }

    // MARK: - Shared Helpers

    static func collapseSpaces(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Returns all `(lhs, rhs)` splits around whitespace-delimited `" in "` or `" to "`.
    static func allConversionSplits(_ lower: String) -> [(String, String)] {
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

    static func splitConversionKeyword(
        _ lower: String,
        preferRightmost: Bool
    ) -> (String, String)? {
        let splits = allConversionSplits(lower)
        return preferRightmost ? splits.last : splits.first
    }

    static func gregorianCalendar(in timeZone: TimeZone) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        return cal
    }

    static func formatNumber(_ value: Double, maxFractionDigits: Int) -> String? {
        guard value.isFinite else { return nil }
        let clean = value == 0 ? 0.0 : value

        if clean != 0 && (abs(clean) >= 1e15 || abs(clean) < 1e-8) {
            return String(format: "%g", clean)
        }

        var digits = maxFractionDigits
        if clean != 0 && abs(clean) < 0.01 {
            digits = max(digits, 8)
        }
        var integerDigits = 0
        if abs(clean) >= 1 {
            var intPart = UInt64(abs(clean))
            while intPart > 0 {
                integerDigits += 1
                intPart /= 10
            }
        }
        digits = min(digits, max(0, 15 - integerDigits))

        var formatted = String(format: "%.*f", digits, clean)
        if formatted.contains(".") {
            while formatted.last == "0" { formatted.removeLast() }
            if formatted.last == "." { formatted.removeLast() }
        }
        if formatted == "-0" { formatted = "0" }
        return formatted
    }
}
