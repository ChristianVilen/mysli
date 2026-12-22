import Foundation

/// Shared prompt-sanitization and Markdown-fence helpers used across meeting summaries,
/// background generation, and cross-meeting Ask.
enum PromptFormatting {
    /// Escapes opening or closing XML-like tag delimiters for `tags` so untrusted text cannot
    /// break out of a prompt section.
    static func escapeTagDelimiters(_ text: String, tags: [String]) -> String {
        let escapedNames = tags.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        guard !escapedNames.isEmpty,
              let regex = try? NSRegularExpression(
                  pattern: "<\\s*/?\\s*(?:\(escapedNames))\\b[^>]*>",
                  options: [.caseInsensitive]
              ) else {
            return text
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let chunk = nsText.substring(with: match.range)
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            mutable.replaceCharacters(in: match.range, with: chunk)
        }
        return mutable as String
    }

    /// Strips NUL bytes and unwraps a single outer ``` or ~~~ Markdown fence if the model added one.
    static func unwrapOuterMarkdownFence(_ raw: String) -> String {
        let withoutNUL = raw.replacingOccurrences(of: "\0", with: "")
        let trimmed = withoutNUL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lines = trimmed.components(separatedBy: "\n")
        guard lines.count >= 2,
              let first = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              let last = lines.last?.trimmingCharacters(in: .whitespacesAndNewlines),
              let fence = openingFence(first, acceptingInfoStrings: ["", "markdown", "md"]),
              isClosingFence(last, mark: fence.mark, minCount: fence.count) else {
            return trimmed
        }
        let innerLines = lines.dropFirst().dropLast()
        let closesEarly = innerLines.contains { line in
            isClosingFence(line.trimmingCharacters(in: .whitespacesAndNewlines),
                           mark: fence.mark,
                           minCount: fence.count)
        }
        guard !closesEarly else { return trimmed }
        return innerLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips every fenced block (` ``` ` or `~~~`, 3+ marks) whose info string matches `infoString`
    /// (case-insensitive) and returns the remaining trimmed body alongside each extracted block's content.
    /// An unclosed matching block runs to the end of `text`, and only then is `endsInBlock` true.
    static func extractFencedBlocks(named infoString: String, from text: String)
        -> (body: String, blocks: [String], endsInBlock: Bool) {
        var bodyLines: [String] = []
        var blocks: [[String]] = []
        var openFence: (mark: Character, count: Int)?

        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let open = openFence {
                if isClosingFence(trimmed, mark: open.mark, minCount: open.count) {
                    openFence = nil
                } else {
                    blocks[blocks.count - 1].append(line)
                }
            } else if let open = openingFence(trimmed, acceptingInfoStrings: [infoString.lowercased()]) {
                openFence = open
                blocks.append([])
            } else {
                bodyLines.append(line)
            }
        }
        let body = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (body, blocks.map { $0.joined(separator: "\n") }, openFence != nil)
    }

    private static func openingFence(_ line: String, acceptingInfoStrings allowed: Set<String>) -> (mark: Character, count: Int)? {
        guard let mark = line.first, mark == "`" || mark == "~" else { return nil }
        let count = line.prefix { $0 == mark }.count
        guard count >= 3 else { return nil }
        let info = line.dropFirst(count).trimmingCharacters(in: .whitespaces).lowercased()
        guard allowed.contains(info) else { return nil }
        return (mark, count)
    }

    private static func isClosingFence(_ line: String, mark: Character, minCount: Int) -> Bool {
        line.count >= minCount && line.allSatisfy { $0 == mark }
    }
}
