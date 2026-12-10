import Foundation

/// Which meeting file a full-text search hit came from.
enum MeetingSearchSource: Equatable, Hashable, Sendable, CaseIterable {
    case summary
    case notes
    case transcript

    var label: String {
        switch self {
        case .summary: return "Summary"
        case .notes: return "Notes"
        case .transcript: return "Transcript"
        }
    }
}

/// Plain searchable text cached in memory for one meeting folder. Never written to disk.
struct MeetingSearchDocument: Equatable, Sendable {
    let summary: String?
    let notes: String?
    let transcript: String?

    func text(for source: MeetingSearchSource) -> String? {
        switch source {
        case .summary: return summary
        case .notes: return notes
        case .transcript: return transcript
        }
    }

    var isEmpty: Bool {
        summary == nil && notes == nil && transcript == nil
    }

    static func read(from meeting: MeetingFolder) -> MeetingSearchDocument {
        let summary = (try? meeting.read(.summary)).flatMap(searchableSummary)
        let notes = (try? meeting.read(.notes)).flatMap(searchableNotes)
        let transcript = (try? meeting.read(.transcript)).flatMap(searchableTranscript)
        return MeetingSearchDocument(summary: summary, notes: notes, transcript: transcript)
    }

    static func searchableSummary(_ markdown: String) -> String? {
        let page = SummaryPage(markdown: markdown)
        var lines: [String] = []
        if let title = page.title { lines.append(stripInlineMarkdown(title)) }
        for block in page.blocks {
            switch block {
            case .heading(let text):
                lines.append(stripInlineMarkdown(text))
            case .paragraph(let text):
                lines.append(stripInlineMarkdown(text))
            case .bullet(let text, _):
                lines.append(stripInlineMarkdown(text))
            case .action(_, let owner, let task):
                if let owner {
                    lines.append("\(stripInlineMarkdown(owner)): \(stripInlineMarkdown(task))")
                } else {
                    lines.append(stripInlineMarkdown(task))
                }
            }
        }
        return nonEmpty(lines.joined(separator: "\n"))
    }

    static func searchableNotes(_ raw: String) -> String? {
        let entries = MeetingNoteDocument.parse(raw)
        let lines = entries.map(\.text).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return nonEmpty(lines.joined(separator: "\n"))
    }

    static func searchableTranscript(_ markdown: String) -> String? {
        let page = TranscriptPage(markdown: markdown)
        var lines: [String] = page.notes
        for entry in page.entries {
            switch entry {
            case .speech(let line):
                lines.append("\(line.speaker): \(line.text)")
            case .text(let body):
                lines.append(body)
            }
        }
        return nonEmpty(lines.joined(separator: "\n"))
    }

    private static func nonEmpty(_ text: String) -> String? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    /// Removes common inline Markdown delimiters so snippets and rendered-text matching align.
    private static func stripInlineMarkdown(_ text: String) -> String {
        var result = text.replacingOccurrences(
            of: #"\[([^\]]+)\]\([^)]+\)"#,
            with: "$1",
            options: .regularExpression
        )
        for marker in ["**", "__", "~~", "`"] {
            result = result.replacingOccurrences(of: marker, with: "")
        }
        return result
    }
}

/// In-memory cache of meeting body text for one meetings folder.
struct MeetingSearchCache: Equatable, Sendable {
    let root: URL
    let documents: [MeetingFolder: MeetingSearchDocument]

    static func build(root: URL, meetings: [MeetingFolder]) -> MeetingSearchCache {
        var documents: [MeetingFolder: MeetingSearchDocument] = [:]
        documents.reserveCapacity(meetings.count)
        for meeting in meetings {
            let doc = MeetingSearchDocument.read(from: meeting)
            if !doc.isEmpty {
                documents[meeting] = doc
            }
        }
        return MeetingSearchCache(root: root, documents: documents)
    }

    @concurrent
    static func read(root: URL, meetings: [MeetingFolder]) async -> MeetingSearchCache? {
        var documents: [MeetingFolder: MeetingSearchDocument] = [:]
        documents.reserveCapacity(meetings.count)
        for meeting in meetings {
            if Task.isCancelled { return nil }
            let doc = MeetingSearchDocument.read(from: meeting)
            if !doc.isEmpty {
                documents[meeting] = doc
            }
        }
        if Task.isCancelled { return nil }
        Log.meeting.info("Built meeting search cache for \(documents.count) meetings")
        return MeetingSearchCache(root: root, documents: documents)
    }
}

/// A body-content hit shown beneath a meeting row in the sidebar.
struct MeetingSearchSnippet: Equatable, Sendable {
    let source: MeetingSearchSource
    /// Short 1–2 line excerpt around the first matched term.
    let text: String
    /// The term to scroll to and highlight when opening the result.
    let matchTerm: String
}

/// One sidebar entry after applying the search query.
struct MeetingLibraryResult: Equatable {
    let row: MeetingLibraryRow
    /// Nil when there is no query or when the row matched by title, date, or folder name.
    let bodyMatch: MeetingSearchSnippet?
}

enum MeetingSearch {
    private static let compareOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    /// Searches `rows` by title, date, folder name, and cached body content.
    /// Title/date matches always come before body matches, each group preserving `rows` order.
    static func search(_ rows: [MeetingLibraryRow], by text: String, cache: MeetingSearchCache?,
                       now: Date, calendar: Calendar, locale: Locale) -> [MeetingLibraryResult] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else {
            return rows.map { MeetingLibraryResult(row: $0, bodyMatch: nil) }
        }
        let trimmedQuery = words.joined(separator: " ")
        var headerMatches: [MeetingLibraryResult] = []
        var bodyMatches: [MeetingLibraryResult] = []

        for row in rows {
            let headerFields = [
                row.title,
                MeetingLibrary.dateText(row.start, now: now, calendar: calendar, locale: locale),
                row.meeting.name,
            ]
            if words.allSatisfy({ word in contains(word, inAnyOf: headerFields, locale: locale) }) {
                headerMatches.append(MeetingLibraryResult(row: row, bodyMatch: nil))
                continue
            }
            guard let document = cache?.documents[row.meeting] else { continue }
            if let snippet = bestBodyMatch(in: document, headerFields: headerFields, words: words,
                                           trimmedQuery: trimmedQuery, locale: locale) {
                bodyMatches.append(MeetingLibraryResult(row: row, bodyMatch: snippet))
            }
        }
        return headerMatches + bodyMatches
    }

    /// Finds the first match range of `term` in rendered `text`, falling back to its first word
    /// when a multi-word query does not appear contiguously.
    static func firstMatchRange(for term: String, in text: String, locale: Locale = .current) -> NSRange? {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let exact = nsText.range(of: trimmed, options: compareOptions, range: fullRange, locale: locale)
        if exact.location != NSNotFound, exact.length > 0 { return exact }
        let words = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count > 1 else { return nil }
        for word in words {
            let range = nsText.range(of: word, options: compareOptions, range: fullRange, locale: locale)
            if range.location != NSNotFound, range.length > 0 { return range }
        }
        return nil
    }

    /// Builds a clean single-paragraph excerpt around `range` bounded to `maxLength` characters.
    static func snippet(in text: String, around range: Range<String.Index>,
                        maxLength: Int = 110, leadingContext: Int = 35) -> String {
        let windowMargin = max(maxLength * 2, 240)
        let windowStart = text.index(range.lowerBound, offsetBy: -windowMargin, limitedBy: text.startIndex) ?? text.startIndex
        let windowEnd = text.index(range.upperBound, offsetBy: windowMargin, limitedBy: text.endIndex) ?? text.endIndex

        let rawBefore = normalizeWhitespace(String(text[windowStart..<range.lowerBound]), trimLeading: windowStart == text.startIndex, trimTrailing: false)
        let rawMatch = normalizeWhitespace(String(text[range]), trimLeading: true, trimTrailing: true)
        let rawAfter = normalizeWhitespace(String(text[range.upperBound..<windowEnd]), trimLeading: false, trimTrailing: windowEnd == text.endIndex)

        var prefix = rawBefore
        var truncatedStart = windowStart > text.startIndex
        if prefix.count > leadingContext {
            let cut = prefix.index(prefix.endIndex, offsetBy: -leadingContext)
            let snapped = snapToWordStart(in: prefix, from: cut)
            prefix = String(prefix[snapped...]).trimmingCharacters(in: .whitespaces)
            if !prefix.isEmpty && !rawBefore.hasSuffix(" ") {
                // Keep exact boundary when match is inside a word.
            } else if !prefix.isEmpty {
                prefix += " "
            }
            truncatedStart = true
        } else {
            let trimmed = prefix.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                prefix = ""
            } else {
                prefix = rawBefore.hasSuffix(" ") ? trimmed + " " : trimmed
            }
        }

        let remaining = max(0, maxLength - prefix.count - rawMatch.count)
        var suffix = rawAfter
        var truncatedEnd = windowEnd < text.endIndex
        if suffix.count > remaining {
            let cut = suffix.index(suffix.startIndex, offsetBy: remaining)
            let snapped = snapToWordEnd(in: suffix, upTo: cut)
            let hadLeadingSpace = suffix.hasPrefix(" ")
            let trimmed = String(suffix[..<snapped]).trimmingCharacters(in: .whitespaces)
            suffix = trimmed.isEmpty ? "" : (hadLeadingSpace ? " " + trimmed : trimmed)
            truncatedEnd = true
        } else {
            let hadLeadingSpace = suffix.hasPrefix(" ")
            let trimmed = suffix.trimmingCharacters(in: .whitespaces)
            suffix = trimmed.isEmpty ? "" : (hadLeadingSpace ? " " + trimmed : trimmed)
        }

        let core = (prefix + rawMatch + suffix).trimmingCharacters(in: .whitespaces)
        return (truncatedStart ? "…" : "") + core + (truncatedEnd ? "…" : "")
    }

    // MARK: Private

    private static func bestBodyMatch(in document: MeetingSearchDocument, headerFields: [String],
                                      words: [String], trimmedQuery: String, locale: Locale) -> MeetingSearchSnippet? {
        // Prefer a single source that contains every word, in Summary → Notes → Transcript order.
        for source in MeetingSearchSource.allCases {
            guard let content = document.text(for: source) else { continue }
            if words.allSatisfy({ content.range(of: $0, options: compareOptions, locale: locale) != nil }) {
                return makeSnippet(source: source, content: content, preferredWords: words,
                                   trimmedQuery: trimmedQuery, locale: locale)
            }
        }

        // Otherwise allow words to be split across header and body sources.
        let allFields = headerFields + MeetingSearchSource.allCases.compactMap { document.text(for: $0) }
        guard words.allSatisfy({ word in contains(word, inAnyOf: allFields, locale: locale) }) else {
            return nil
        }

        let bodyOnlyWords = words.filter { !contains($0, inAnyOf: headerFields, locale: locale) }
        let targetWords = bodyOnlyWords.isEmpty ? words : bodyOnlyWords
        for source in MeetingSearchSource.allCases {
            guard let content = document.text(for: source) else { continue }
            if let snippet = makeSnippet(source: source, content: content, preferredWords: targetWords,
                                         trimmedQuery: trimmedQuery, locale: locale) {
                return snippet
            }
        }
        return nil
    }

    private static func makeSnippet(source: MeetingSearchSource, content: String, preferredWords: [String],
                                    trimmedQuery: String, locale: Locale) -> MeetingSearchSnippet? {
        if let exact = content.range(of: trimmedQuery, options: compareOptions, locale: locale) {
            return MeetingSearchSnippet(source: source, text: snippet(in: content, around: exact), matchTerm: trimmedQuery)
        }
        var earliest: (word: String, range: Range<String.Index>)?
        for word in preferredWords {
            if let range = content.range(of: word, options: compareOptions, locale: locale) {
                if earliest == nil || range.lowerBound < earliest!.range.lowerBound {
                    earliest = (word, range)
                }
            }
        }
        guard let earliest else { return nil }
        return MeetingSearchSnippet(source: source, text: snippet(in: content, around: earliest.range),
                                    matchTerm: earliest.word)
    }

    private static func contains(_ word: String, inAnyOf fields: [String], locale: Locale) -> Bool {
        fields.contains { $0.range(of: word, options: compareOptions, locale: locale) != nil }
    }

    private static func normalizeWhitespace(_ text: String, trimLeading: Bool, trimTrailing: Bool) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var inWhitespace = false
        for char in text {
            if char.isWhitespace || char.isNewline {
                if !inWhitespace {
                    result.append(" ")
                    inWhitespace = true
                }
            } else {
                result.append(char)
                inWhitespace = false
            }
        }
        if trimLeading, result.first == " " { result.removeFirst() }
        if trimTrailing, result.last == " " { result.removeLast() }
        return result
    }

    private static func snapToWordStart(in text: String, from index: String.Index) -> String.Index {
        guard index > text.startIndex else { return text.startIndex }
        if text[index] == " " { return text.index(after: index) }
        if text[text.index(before: index)] == " " { return index }
        if let space = text[index...].firstIndex(of: " ") {
            let next = text.index(after: space)
            if next < text.endIndex { return next }
        }
        return index
    }

    private static func snapToWordEnd(in text: String, upTo index: String.Index) -> String.Index {
        guard index < text.endIndex else { return text.endIndex }
        if text[index] == " " { return index }
        if let space = text[..<index].lastIndex(of: " ") {
            return space
        }
        return index
    }
}
