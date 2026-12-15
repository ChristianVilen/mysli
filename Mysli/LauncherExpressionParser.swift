import Foundation

/// Recursive-descent arithmetic and inline-percentage expression parser for `LauncherCalculator`.
enum LauncherExpressionParser {
    struct Outcome {
        let value: Double
        let hasOperation: Bool
        let usedPercentage: Bool
    }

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

    static func evaluate(_ input: String, requireOperation: Bool) -> Outcome? {
        guard let tokens = tokenize(input), !tokens.isEmpty else { return nil }
        var parser = Parser(tokens: tokens)
        guard let value = parser.parseExpression(),
              parser.isAtEnd,
              value.isFinite else {
            return nil
        }
        if requireOperation && !parser.hasOperation {
            return nil
        }
        return Outcome(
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

            // Number literal (supports '.' and Finnish decimal ',', plus scientific notation e.g. 1e5, 1e−3)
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
}
