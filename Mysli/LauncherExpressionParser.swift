import Foundation

/// A number of the calculator. `exact` holds the value while it is a whole number that fits,
/// because `Double` loses digits above 2^53.
struct LauncherNumber: Equatable, Sendable {
    let value: Double
    let exact: Int128?

    init(_ value: Double) {
        self.value = value
        exact = nil
    }

    init(exact: Int128) {
        value = Double(exact)
        self.exact = exact
    }

    init?(literal: String) {
        if let exact = Int128(literal) {
            self.init(exact: exact)
        } else if let value = Double(literal), value.isFinite {
            self.init(value)
        } else {
            return nil
        }
    }

    static func + (lhs: Self, rhs: Self) -> Self {
        exactly(lhs, rhs) { $0.addingReportingOverflow($1) } ?? Self(lhs.value + rhs.value)
    }

    static func - (lhs: Self, rhs: Self) -> Self {
        exactly(lhs, rhs) { $0.subtractingReportingOverflow($1) } ?? Self(lhs.value - rhs.value)
    }

    static func * (lhs: Self, rhs: Self) -> Self {
        exactly(lhs, rhs) { $0.multipliedReportingOverflow(by: $1) } ?? Self(lhs.value * rhs.value)
    }

    static prefix func - (operand: Self) -> Self {
        exactly(Self(exact: 0), operand) { $0.subtractingReportingOverflow($1) } ?? Self(-operand.value)
    }

    /// Nil for a zero divisor.
    func divided(by divisor: Self) -> Self? {
        guard divisor.value != 0 else { return nil }
        if let lhs = exact, let rhs = divisor.exact, rhs != 0, lhs != .min, lhs % rhs == 0 {
            return Self(exact: lhs / rhs)
        }
        return Self(value / divisor.value)
    }

    func remainder(dividingBy divisor: Self) -> Self? {
        guard divisor.value != 0 else { return nil }
        if let result = Self.exactly(self, divisor, { $0.remainderReportingOverflow(dividingBy: $1) }) { return result }
        return Self(value.truncatingRemainder(dividingBy: divisor.value))
    }

    func power(_ exponent: Self) -> Self {
        if let base = exact, let times = exponent.exact, (0...127).contains(times) {
            var result: Int128? = 1
            for _ in 0..<Int(times) {
                result = result.flatMap {
                    let (product, overflow) = $0.multipliedReportingOverflow(by: base)
                    return overflow ? nil : product
                }
            }
            if let result { return Self(exact: result) }
        }
        return Self(pow(value, exponent.value))
    }

    /// `percent` % of this number.
    func share(percent: Self) -> Self {
        if let product = Self.exactly(self, percent, { $0.multipliedReportingOverflow(by: $1) }),
           let share = product.divided(by: Self(exact: 100)), share.exact != nil {
            return share
        }
        return Self(value * (percent.value / 100))
    }

    private static func exactly(
        _ lhs: Self, _ rhs: Self, _ operation: (Int128, Int128) -> (partialValue: Int128, overflow: Bool)
    ) -> Self? {
        guard let left = lhs.exact, let right = rhs.exact else { return nil }
        let (result, overflow) = operation(left, right)
        return overflow ? nil : Self(exact: result)
    }
}

/// Recursive-descent arithmetic and inline-percentage expression parser for `LauncherCalculator`.
enum LauncherExpressionParser {
    struct Outcome {
        let number: LauncherNumber
        let hasOperation: Bool
        let usedPercentage: Bool
        /// How a number with an unclear comma was read.
        let note: String?

        var value: Double { number.value }
    }

    private enum Token: Equatable {
        case number(LauncherNumber)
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

    static func evaluate(_ input: String, requireOperation: Bool, locale: Locale) -> Outcome? {
        guard let (tokens, notes) = tokenize(input, locale: locale), !tokens.isEmpty else { return nil }
        var parser = Parser(tokens: tokens)
        guard let number = parser.parseExpression(),
              parser.isAtEnd,
              number.value.isFinite else {
            return nil
        }
        if requireOperation && !parser.hasOperation {
            return nil
        }
        return Outcome(
            number: number,
            hasOperation: parser.hasOperation,
            usedPercentage: parser.usedPercentage,
            note: notes.isEmpty ? nil : notes.joined(separator: ", ")
        )
    }

    /// Reads the separators of a number that has digits, dots, and commas.
    /// A dot is always a decimal separator. A comma can also group thousands.
    private static func readSeparators(_ text: String, locale: Locale) -> (digits: String, isUnclear: Bool)? {
        let commas = text.count { $0 == "," }
        let dots = text.count { $0 == "." }
        guard commas > 0 else { return dots <= 1 ? (text, false) : nil }

        let decimal = text.replacingOccurrences(of: ",", with: ".")
        let grouped = text.replacingOccurrences(of: ",", with: "")
        let whole = text.prefix { $0 != "." }
        let groups = whole.split(separator: ",", omittingEmptySubsequences: false)
        let isGrouped = dots <= 1
            && (1...3).contains(groups[0].count) && groups[0].first != "0"
            && groups.dropFirst().allSatisfy { $0.count == 3 }
            && !text.dropFirst(whole.count).contains(",")

        if commas > 1 || dots > 0 { return isGrouped ? (grouped, false) : nil }
        guard isGrouped else { return (decimal, false) }
        if locale.decimalSeparator == "," { return (decimal, false) }
        if locale.groupingSeparator == "," { return (grouped, false) }
        return (decimal, true)
    }

    private static func tokenize(_ input: String, locale: Locale) -> (tokens: [Token], notes: [String])? {
        var tokens: [Token] = []
        var notes: [String] = []
        let chars = Array(input)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if ch.isWhitespace {
                i += 1
                continue
            }

            // Number literal (supports '.' and ',', plus scientific notation e.g. 1e5, 1e−3)
            if (ch.isASCII && ch.isNumber)
                || ((ch == "." || ch == ",") && i + 1 < chars.count && chars[i + 1].isASCII && chars[i + 1].isNumber) {
                let literalStart = i
                while i < chars.count, (chars[i].isASCII && chars[i].isNumber) || chars[i] == "." || chars[i] == "," {
                    i += 1
                }
                let literal = String(chars[literalStart..<i])
                guard let (digits, isUnclear) = readSeparators(literal, locale: locale) else { return nil }
                var numStr = digits
                // Trailing dot/comma without fractional digits is invalid (e.g. "12,")
                if numStr.hasSuffix(".") { return nil }

                // Optional scientific exponent only when immediately followed by [+−-]?digit+
                if i < chars.count, chars[i] == "e" || chars[i] == "E" {
                    var j = i + 1
                    var expSign: Character?
                    if j < chars.count, chars[j] == "+" || chars[j] == "-" || chars[j] == "−" {
                        expSign = (chars[j] == "−") ? "-" : chars[j]
                        j += 1
                    }
                    let expStart = j
                    while j < chars.count, chars[j].isASCII, chars[j].isNumber {
                        j += 1
                    }
                    if j > expStart {
                        numStr.append(chars[i])
                        if let expSign {
                            numStr.append(expSign)
                        }
                        numStr.append(contentsOf: chars[expStart..<j])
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

                guard let number = LauncherNumber(literal: numStr) else { return nil }
                if isUnclear, let read = LauncherCalculator.formatNumber(number.value, maxFractionDigits: 8) {
                    notes.append("\(literal) read as \(read)")
                }
                tokens.append(.number(number))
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

        return (tokens, notes)
    }

    private struct Parser {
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
            let number: LauncherNumber
            let isPostfixPercent: Bool

            var factor: LauncherNumber { isPostfixPercent ? LauncherNumber(exact: 1).share(percent: number) : number }
        }

        mutating func parseExpression() -> LauncherNumber? {
            guard let term = parseAdditive() else { return nil }
            // Bare postfix percentage (e.g. "20%") without an additive/multiplicative host is not valid
            guard !term.isPostfixPercent else { return nil }
            return term.number
        }

        private mutating func parseAdditive() -> TermValue? {
            guard var left = parseMultiplicative() else { return nil }

            while let op = peek(), op == .plus || op == .minus {
                if left.isPostfixPercent { return nil }
                _ = consume()
                guard let right = parseMultiplicative() else { return nil }
                hasOperation = true

                if right.isPostfixPercent { usedPercentage = true }
                let change = right.isPostfixPercent ? left.number.share(percent: right.number) : right.number
                let combined = (op == .plus) ? (left.number + change) : (left.number - change)
                guard combined.value.isFinite else { return nil }
                left = TermValue(number: combined, isPostfixPercent: false)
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
                    if left.isPostfixPercent || right.isPostfixPercent { usedPercentage = true }

                    let result = (op == .star) ? left.factor * right.factor : left.factor.divided(by: right.factor)
                    guard let combined = result, combined.value.isFinite else { return nil }
                    left = TermValue(number: combined, isPostfixPercent: false)

                case .percent:
                    // Binary modulo only when followed by a primary operand (number, identifier, or '(')
                    guard isBinaryModuloStart(peek(1)) else { return left }
                    if left.isPostfixPercent { return nil }
                    _ = consume()
                    guard let right = parseUnary(),
                          let remainder = left.number.remainder(dividingBy: right),
                          remainder.value.isFinite else { return nil }
                    hasOperation = true
                    left = TermValue(number: remainder, isPostfixPercent: false)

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
            guard depth < Self.maxDepth else { return nil }
            depth += 1
            defer { depth -= 1 }

            guard let number = parseUnary() else { return nil }
            guard peek() == .percent else { return TermValue(number: number, isPostfixPercent: false) }

            if peek(1) == .identifier("of") {
                index += 2
                guard let base = parseUnaryWithOptionalPercent(), !base.isPostfixPercent else { return nil }
                hasOperation = true
                usedPercentage = true
                return TermValue(number: base.number.share(percent: number), isPostfixPercent: false)
            }
            if isBinaryModuloStart(peek(1)) {
                return TermValue(number: number, isPostfixPercent: false)
            }
            _ = consume()
            return TermValue(number: number, isPostfixPercent: true)
        }

        private mutating func parseUnary() -> LauncherNumber? {
            guard depth < Self.maxDepth else { return nil }
            depth += 1
            defer { depth -= 1 }

            if peek() == .minus {
                _ = consume()
                guard let number = parseUnary() else { return nil }
                return -number
            }
            if peek() == .plus {
                _ = consume()
                return parseUnary()
            }
            return parsePower()
        }

        private mutating func parsePower() -> LauncherNumber? {
            guard let base = parsePrimary() else { return nil }
            if peek() == .caret {
                _ = consume()
                // Right-associative: 2^3^2 == 2^(3^2), and supports 2^-3
                guard let exponent = parseUnary() else { return nil }
                let result = base.power(exponent)
                guard result.value.isFinite else { return nil }
                hasOperation = true
                return result
            }
            return base
        }

        private mutating func parsePrimary() -> LauncherNumber? {
            guard depth < Self.maxDepth else { return nil }
            depth += 1
            defer { depth -= 1 }

            guard let token = consume() else { return nil }
            switch token {
            case .number(let number):
                return number

            case .lparen:
                guard let number = parseExpression() else { return nil }
                guard consume() == .rparen else { return nil }
                return number

            case .identifier(let name):
                if peek() == .lparen {
                    _ = consume()
                    guard let argument = parseExpression() else { return nil }
                    guard consume() == .rparen else { return nil }
                    guard let result = applyFunction(name, to: argument), result.value.isFinite else { return nil }
                    hasOperation = true
                    return result
                }
                switch name {
                case "pi":
                    return LauncherNumber(Double.pi)
                case "e":
                    return LauncherNumber(Foundation.exp(1.0))
                default:
                    return nil
                }

            default:
                return nil
            }
        }

        private func applyFunction(_ name: String, to number: LauncherNumber) -> LauncherNumber? {
            switch name {
            case "abs":
                return number.value < 0 ? -number : number
            case "round", "floor", "ceil":
                guard number.exact == nil else { return number }
                let rule: FloatingPointRoundingRule = switch name {
                case "floor": .down
                case "ceil": .up
                default: .toNearestOrAwayFromZero
                }
                return LauncherNumber(number.value.rounded(rule))
            default:
                return applyRealFunction(name, to: number.value).map { LauncherNumber($0) }
            }
        }

        private func applyRealFunction(_ name: String, to x: Double) -> Double? {
            switch name {
            case "sqrt":
                guard x >= 0 else { return nil }
                return Foundation.sqrt(x)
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
}
