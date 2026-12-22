import Foundation

/// Finds a negation or a number that a polish answer lost. An answer that turns "I do not want this" into
/// "I do want this" shares almost every word with the source, so the word limits accept it.
enum DictationMeaning {
    static func isKept(in answer: String, from source: String, isEnglish: Bool) -> Bool {
        // "Tuesday, no, Wednesday" must become "Wednesday". Nothing tells which numbers and negations go with it.
        if source.lowercased().range(of: selfCorrection, options: .regularExpression) != nil { return true }
        return negations(in: answer) >= negations(in: source)
            && keepsNumbers(answer, source: source, isEnglish: isEnglish)
    }

    /// A word such as "no" between marks, or a phrase such as "I mean".
    private static let selfCorrection: String = {
        let words = "(no|nope|non|nein|nej|nei|nee|não|ei|sorry|actually|rather)"
        return #"[,–—-]\s*"# + words + #"\b|[.;:…]\s*"# + words + #"\s*,"#
            + #"|\b(no wait|wait no|i mean|or rather|scratch that|strike that|make that)\b"#
    }()

    private static let negationWords: Set<String> = [
        "not", "no", "never", "none", "nothing", "nobody", "nowhere", "neither", "nor", "without", "cannot",
        "nicht", "nichts", "nie", "niemals", "niet", "geen", "nooit",
        "inte", "aldrig", "ingen", "inget", "inga", "ikke", "aldri",
        "en", "ei", "emme", "ette", "eivät", "älä", "älkää",
        "pas", "jamais", "rien", "non", "não", "nunca", "nada", "mai", "не", "нет", "никогда"
    ]

    private static func negations(in text: String) -> Int {
        var words = text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split { !($0.isLetter || $0.isNumber || $0 == "'") }.map(String.init)
        // A restart such as "I don't I don't know" has the negation one time.
        for length in 1...4 {
            var start = 0
            while start + 2 * length <= words.count {
                if words[start..<start + length] == words[start + length..<start + 2 * length] {
                    words.removeSubrange(start..<start + length)
                } else { start += 1 }
            }
        }
        return words.count { negationWords.contains($0) || $0.hasSuffix("n't") || $0.hasPrefix("kein") }
    }

    private static let numberWords: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90
    ]

    static func isNumber(_ word: String) -> Bool {
        numberWords[word] != nil || word.contains(where: \.isNumber)
    }

    /// Compares only the digits, in order, so "1000" and "1,000", "two thirty" and "2:30" are the same.
    private static func keepsNumbers(_ answer: String, source: String, isEnglish: Bool) -> Bool {
        let digits = numbers(in: answer, isEnglish: isEnglish).joined()
        var rest = digits[...]
        // "One" is often not a number, as in "this one".
        for number in numbers(in: source, isEnglish: isEnglish, skippingOne: true) {
            guard let found = rest.range(of: number) else { return false }
            rest = rest[found.upperBound...]
        }
        return true
    }

    private static func numbers(in text: String, isEnglish: Bool, skippingOne: Bool = false) -> [String] {
        var result: [String] = []
        var thousands = 0
        var spoken: Int?
        var lastWord = ""
        func finishSpoken() {
            defer { thousands = 0; spoken = nil }
            guard thousands > 0 || spoken != nil else { return }
            let value = thousands + (spoken ?? 0)
            if !(skippingOne && value == 1) { result.append(String(value)) }
        }
        for word in text.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init) {
            defer { lastWord = word }
            if word.contains(where: \.isNumber) {
                finishSpoken()
                result += word.split(whereSeparator: { !$0.isNumber }).map(String.init)
            } else if isEnglish, let value = numberWords[word] {
                let current = spoken ?? 0
                let fits = current % 100 == 0 ? value > 0 : (20...90).contains(current % 100) && current % 10 == 0 && (1...9).contains(value)
                if spoken != nil && current > 0 && fits { spoken = current + value }
                else if spoken == nil && thousands > 0 && value > 0 { spoken = value }
                else { finishSpoken(); spoken = value }
            } else if isEnglish, word == "hundred" || word == "thousand" {
                // "3 thousand" keeps its 3. A result of "3000" has it too.
                if spoken == nil, lastWord.contains(where: \.isNumber) { continue }
                let scaled = (spoken ?? 1) * (word == "hundred" ? 100 : 1000)
                if word == "hundred" { spoken = scaled } else { thousands = scaled; spoken = nil }
            } else if word == "and", (spoken ?? thousands) >= 100 {
                continue
            } else {
                finishSpoken()
            }
        }
        finishSpoken()
        return result
    }
}
