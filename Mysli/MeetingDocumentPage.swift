import Foundation

/// What the meeting viewer shows for `summary.md`.
struct SummaryPage: Equatable {
    enum Block: Equatable {
        /// A `##` or deeper heading, without the marks.
        case heading(String)
        case paragraph(String)
        /// `level` 0 is a top-level item.
        case bullet(String, level: Int)
        /// A check list item. `owner` is the text before the first ": " when it looks like an owner, else nil.
        /// A bold owner, as in `**Mira:**` or `**Mira**:`, loses its marks.
        case action(done: Bool, owner: String?, task: String)
    }

    /// The text of the first `# ` heading, or nil.
    var title: String?
    var blocks: [Block]

    init(markdown: String) {
        title = nil
        blocks = []
        var open: (kind: OpenKind, text: String)?
        // The indent of each open list level, from the top level down.
        var indents: [Int] = []
        func close() {
            if let (kind, text) = open { blocks.append(kind.block(text)) }
            open = nil
        }
        for line in markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text.wholeMatch(of: /(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,}/) != nil {
                close()
            } else if let heading = text.wholeMatch(of: /(#{1,6})[ \t]+(.+)/) {
                close()
                indents = []
                if heading.1.count == 1, title == nil {
                    title = String(heading.2)
                } else {
                    blocks.append(.heading(String(heading.2)))
                }
            } else if let item = Self.listItem(text) {
                close()
                let indent = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
                while let last = indents.last, last > indent { indents.removeLast() }
                if indents.last != indent { indents.append(indent) }
                open = (item.done.map { .action(done: $0) } ?? .bullet(level: indents.count - 1), item.text)
            } else if let (kind, joined) = open {
                open = (kind, joined + " " + text)
            } else {
                indents = []
                open = (.paragraph, text)
            }
        }
        close()
    }

    /// The text of a list item without its bullet and check box. A numbered item keeps its number.
    /// `done` is nil for an item without a check box.
    private static func listItem(_ text: String) -> (done: Bool?, text: String)? {
        if text.wholeMatch(of: /\d{1,9}[.)][ \t]+.+/) != nil { return (nil, text) }
        guard let item = text.wholeMatch(of: /[-*+][ \t]+(.+)/) else { return nil }
        if let check = item.1.wholeMatch(of: /\[([ xX])\][ \t]+(.+)/) { return (check.1 != " ", String(check.2)) }
        return (nil, String(item.1))
    }

    /// A block whose text can still grow by a wrapped line.
    private enum OpenKind {
        case paragraph
        case bullet(level: Int)
        case action(done: Bool)

        func block(_ text: String) -> Block {
            switch self {
            case .paragraph: return .paragraph(text)
            case .bullet(let level): return .bullet(text, level: level)
            case .action(let done): return SummaryPage.action(text, done: done)
            }
        }
    }

    /// A long text or a link before the colon is part of the task, not an owner.
    private static let longestOwner = 40

    static func parseOwnerAndTask(_ text: String) -> (owner: String?, task: String) {
        let parts: (owner: Substring, task: Substring)?
        if let bold = text.wholeMatch(of: /\*\*([^*]+?)(?::\*\*|\*\*:)[ \t]+(.+)/) {
            parts = (bold.1, bold.2)
        } else if let colon = text.range(of: ": ") {
            parts = (text[..<colon.lowerBound], text[colon.upperBound...])
        } else {
            parts = nil
        }
        if let parts {
            let owner = parts.owner.trimmingCharacters(in: .whitespaces)
            if !owner.isEmpty, owner.count <= longestOwner, owner.range(of: "http", options: .caseInsensitive) == nil {
                return (owner, parts.task.trimmingCharacters(in: .whitespaces))
            }
        }
        return (nil, text)
    }

    private static func action(_ text: String, done: Bool) -> Block {
        let parsed = parseOwnerAndTask(text)
        return .action(done: done, owner: parsed.owner, task: parsed.task)
    }

    /// Removes inline Markdown delimiters so plain-text search, action items, previews, and rendered text align.
    static func stripInlineMarkdown(_ text: String) -> String {
        (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )).map { String($0.characters) } ?? text
    }

    struct ExecutiveSummary: Equatable {
        /// Content blocks of the executive summary section, without its heading.
        let blocks: [Block]

        /// Single-paragraph plain-text preview for the collapsed 1–2 line row.
        var previewText: String {
            blocks.compactMap { block -> String? in
                switch block {
                case .heading:
                    return nil
                case .paragraph(let text):
                    let clean = SummaryPage.stripInlineMarkdown(text).trimmingCharacters(in: .whitespacesAndNewlines)
                    return clean.isEmpty ? nil : clean
                case .bullet(let text, _):
                    let clean = SummaryPage.stripInlineMarkdown(text).trimmingCharacters(in: .whitespacesAndNewlines)
                    return clean.isEmpty ? nil : clean
                case .action(_, let owner, let task):
                    let cleanTask = SummaryPage.stripInlineMarkdown(task).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleanTask.isEmpty else { return nil }
                    if let owner {
                        let cleanOwner = SummaryPage.stripInlineMarkdown(owner).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleanOwner.isEmpty { return "\(cleanOwner): \(cleanTask)" }
                    }
                    return cleanTask
                }
            }.joined(separator: "  ·  ")
        }
    }

    /// Splits out an explicit `## Executive summary` section, or falls back to `## Summary` for older meetings
    /// (excluding `Brief / Slack` notes that pair `## Summary` with `## Highlights`), returning the remaining
    /// body blocks without duplicating that section.
    func splitExecutiveSummary() -> (executiveSummary: ExecutiveSummary?, bodyBlocks: [Block]) {
        let explicit = section(matching: ["executive summary", "tl;dr", "tldr"])
        let fallback: (blocks: [Block], range: Range<Int>)?
        if explicit != nil || hasHeading(matching: ["highlights"]) {
            fallback = nil
        } else {
            fallback = section(matching: ["summary"]).flatMap { $0.range.count < blocks.count ? $0 : nil }
        }
        guard let match = explicit ?? fallback else { return (nil, blocks) }
        let remaining = blocks.enumerated().compactMap { match.range.contains($0.offset) ? nil : $0.element }
        return (ExecutiveSummary(blocks: match.blocks), remaining)
    }

    private func hasHeading(matching names: Set<String>) -> Bool {
        blocks.contains { block in
            guard case .heading(let title) = block else { return false }
            let normalized = SummaryPage.stripInlineMarkdown(title)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return names.contains(normalized)
        }
    }

    private func section(matching names: Set<String>) -> (blocks: [Block], range: Range<Int>)? {
        for (index, block) in blocks.enumerated() {
            guard case .heading(let title) = block else { continue }
            let normalized = SummaryPage.stripInlineMarkdown(title)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard names.contains(normalized) else { continue }
            var end = index + 1
            while end < blocks.count {
                if case .heading = blocks[end] { break }
                end += 1
            }
            let content = Array(blocks[(index + 1)..<end])
            guard !content.isEmpty else { continue }
            return (content, index..<end)
        }
        return nil
    }
}

/// What the meeting viewer shows for `error.md`. `MeetingProcessor.failureText` writes plain text,
/// not Markdown: the message can hold tool output, so its lines stay as written.
struct FailureReason: Equatable {
    /// The text of a first line `# …`, or nil.
    var heading: String?
    /// The first line after the heading when it is a `yyyy-MM-dd HH:mm` date, or nil.
    var date: String?
    /// The other lines as written, with "" for a blank line between them. The last line about the
    /// menu is not here, because the viewer has a Retry button.
    var lines: [String]

    init(markdown: String) {
        var rest = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.allSatisfy(\.isWhitespace) ? "" : String($0) }
        func trimBlankLines() {
            while rest.first == "" { rest.removeFirst() }
            while rest.last == "" { rest.removeLast() }
        }
        trimBlankLines()
        if let found = rest.first?.trimmingCharacters(in: .whitespaces).wholeMatch(of: /#[ \t]+(.+)/) {
            heading = String(found.1)
            rest.removeFirst()
            trimBlankLines()
        } else {
            heading = nil
        }
        if let first = rest.first?.trimmingCharacters(in: .whitespaces),
           first.wholeMatch(of: /\d{4}-\d{2}-\d{2} \d{2}:\d{2}/) != nil {
            date = first
            rest.removeFirst()
        } else {
            date = nil
        }
        if rest.last?.trimmingCharacters(in: .whitespaces) == MeetingProcessor.retryHint { rest.removeLast() }
        trimBlankLines()
        lines = rest
    }
}

/// What the meeting viewer shows for `transcript.md`.
struct TranscriptPage: Equatable {
    struct Line: Equatable {
        /// As written, for example "00:12:41".
        var time: String
        /// The label as written, for example "Me", "Them", "Room 2", or "Maikki (Teams)".
        var speaker: String
        var text: String
        /// The language tag of a line in a transcript with more than one language, for example "FI".
        var language: String? = nil

        /// True for "Me" and "Room N": the microphone side.
        var isMicrophone: Bool { speaker.wholeMatch(of: /Me|Room \d+/) != nil }

        /// The timestamp in seconds, for example "00:12:41" -> 761.
        var seconds: TimeInterval? { TranscriptPage.seconds(from: time) }
    }

    /// Parses "HH:MM:SS" or "MM:SS" into seconds.
    static func seconds(from clock: String) -> TimeInterval? {
        let parts = clock.split(separator: ":").map { Int($0) }
        guard (2...3).contains(parts.count), !parts.contains(nil) else { return nil }
        let values = parts.compactMap { $0 }
        guard values.allSatisfy({ $0 >= 0 }) else { return nil }
        return TimeInterval(values.reduce(0) { $0 * 60 + $1 })
    }

    enum Entry: Equatable {
        case speech(Line)
        /// A paragraph of the body that is not a spoken line, for example "No speech was detected."
        case text(String)

        fileprivate func continued(with wrapped: String) -> Entry {
            switch self {
            case .speech(var line):
                line.text += " " + wrapped
                return .speech(line)
            case .text(let text):
                return .text(text + " " + wrapped)
            }
        }
    }

    var title: String?
    /// The value of the `Duration:` line as written, or nil.
    var duration: String?
    /// The header paragraphs between the duration and the legend (byline, failures, notes), each as one text.
    /// A list item starts a new line in its note, so each failure that was tried first keeps its own line.
    var notes: [String]
    /// The legend paragraph when the file has a known one, or nil.
    var legend: String?
    /// The body in the order of the file.
    var entries: [Entry]
    /// "Known words applied: a → b (2)." without the "---" rule.
    var correctionNote: String?

    init(markdown: String) {
        // The legend and the known-words note are found by their "\n" line breaks.
        let markdown = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        let text = Transcript.withoutCorrectionNote(markdown)
        let note = Self.lines(markdown.dropFirst(text.count))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "---" }
        correctionNote = note.isEmpty ? nil : note.joined(separator: " ")

        let header: ArraySlice<Substring>
        let body: ArraySlice<Substring>
        if let found = Transcript.speakerLegend(in: text) {
            legend = String(found.legend)
            header = Self.lines(text[..<found.legend.startIndex])[...]
            body = Self.lines(found.after)[...]
        } else {
            legend = nil
            let lines = Self.lines(text[...])
            let firstSpoken = lines.firstIndex { Self.spokenLine($0) != nil } ?? lines.endIndex
            header = lines[..<firstSpoken]
            body = lines[firstSpoken...]
        }
        (title, duration, notes) = Self.header(header)
        entries = Self.entries(body)
    }

    private static func spokenLine(_ line: Substring) -> Line? {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard let spoken = Transcript.spokenLine(text[...]) else { return nil }
        return Line(time: String(spoken.time), speaker: String(spoken.label),
                    text: spoken.text.trimmingCharacters(in: .whitespaces), language: spoken.language.map(String.init))
    }

    private static func lines(_ text: Substring) -> [Substring] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    }

    private static func header(_ lines: ArraySlice<Substring>) -> (title: String?, duration: String?, notes: [String]) {
        var title: String?
        var duration: String?
        var notes: [String] = []
        var note: String?
        func endNote() {
            if let note { notes.append(note) }
            note = nil
        }
        for line in lines {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty {
                endNote()
            } else if title == nil, let heading = text.wholeMatch(of: /#[ \t]+(.+)/) {
                endNote()
                title = String(heading.1)
            } else if duration == nil, let value = text.wholeMatch(of: /Duration:[ \t]+(.+)/) {
                endNote()
                duration = String(value.1)
            } else if let open = note {
                note = open + (text.prefixMatch(of: /[-*+][ \t]/) == nil ? " " : "\n") + text
            } else {
                note = text
            }
        }
        endNote()
        return (title, duration, notes)
    }

    /// A spoken line starts an entry, a blank line ends one, and any other line continues the open entry.
    private static func entries(_ lines: ArraySlice<Substring>) -> [Entry] {
        var entries: [Entry] = []
        var isOpen = false
        for line in lines {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty {
                isOpen = false
                continue
            }
            if let spoken = spokenLine(line) {
                entries.append(.speech(spoken))
            } else if isOpen, let last = entries.popLast() {
                entries.append(last.continued(with: text))
            } else {
                entries.append(.text(text))
            }
            isOpen = true
        }
        return entries
    }
}
