import Foundation

/// Shared folding, tokenization, and keyword ranking used by KB context selection, Ask, and duplicate checks.
enum KnowledgeBaseTextSearch {
    private static let stopWords: Set<String> = [
        "about", "after", "all", "also", "am", "an", "and", "any", "are", "as", "at",
        "be", "been", "before", "being", "between", "both", "but", "by",
        "can", "could", "did", "do", "does", "doing", "done", "during",
        "each", "for", "from", "get", "got",
        "had", "has", "have", "having", "he", "her", "here", "hers", "him", "his", "how",
        "if", "in", "into", "is", "it", "its",
        "just", "me", "more", "most", "my",
        "no", "nor", "not", "now", "of", "on", "only", "or", "other", "our", "ours", "out", "over",
        "said", "same", "say", "she", "should", "so", "some", "such",
        "than", "that", "the", "their", "theirs", "them", "then", "there", "these", "they", "this", "those", "through", "to", "too",
        "under", "until", "up", "us", "very",
        "was", "we", "were", "what", "when", "where", "which", "while", "who", "whom", "why", "will", "with", "would",
        "yes", "yet", "you", "your", "yours",
    ]

    static func tokenize(_ text: String, locale: Locale = .current) -> [String] {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
        return folded.matches(of: /[\p{L}\p{N}]+(?:\.[\p{N}]+)*/).map { String($0.output) }
    }

    static func keywords(from text: String, limit: Int = 40, locale: Locale = .current) -> [String] {
        var counts: [String: Int] = [:]
        var firstOrder: [String: Int] = [:]
        var position = 0
        for token in tokenize(text, locale: locale) {
            guard token.count >= 2, !stopWords.contains(token) else { continue }
            counts[token, default: 0] += 1
            if firstOrder[token] == nil {
                firstOrder[token] = position
                position += 1
            }
        }
        return counts.keys.sorted { lhs, rhs in
            let lCount = counts[lhs, default: 0]
            let rCount = counts[rhs, default: 0]
            if lCount != rCount { return lCount > rCount }
            return firstOrder[lhs, default: 0] < firstOrder[rhs, default: 0]
        }.prefix(limit).map { $0 }
    }

    static func tokenMatches(_ token: String, keyword: String) -> Bool {
        if token == keyword { return true }
        if keyword.count >= 4, token.hasPrefix(keyword) { return true }
        if token.count >= 4, keyword.hasPrefix(token) { return true }
        return false
    }

    static func pageTokens(for page: KnowledgeBasePageSummary,
                           locale: Locale = .current) -> (titleTokens: [String], allTokens: [String]) {
        let title = tokenize(page.title, locale: locale)
        let path = tokenize(page.relativePath, locale: locale)
        let headings = page.headings.flatMap { tokenize($0, locale: locale) }
        let tags = page.tags.flatMap { tokenize($0, locale: locale) }
        let body = tokenize(page.searchableExcerpt, locale: locale)
        let titleAndPath = title + path
        return (titleTokens: titleAndPath, allTokens: titleAndPath + headings + tags + body)
    }

    /// Ranks items by distinct keyword hits, title hits, capped occurrences, then original order.
    static func rank<Item>(_ items: [(item: Item, titleTokens: [String], allTokens: [String])],
                           keywords: [String]) -> [Item] {
        guard !keywords.isEmpty else { return [] }
        return items.enumerated().compactMap { index, entry -> (order: Int, item: Item, distinct: Int, titleHits: Int, occurrences: Int)? in
            var distinct = 0
            var titleHits = 0
            var occurrences = 0
            for keyword in keywords {
                let count = entry.allTokens.count { tokenMatches($0, keyword: keyword) }
                if count > 0 {
                    distinct += 1
                    occurrences += min(count, 5)
                    if entry.titleTokens.contains(where: { tokenMatches($0, keyword: keyword) }) {
                        titleHits += 1
                    }
                }
            }
            guard distinct > 0 else { return nil }
            return (order: index, item: entry.item, distinct: distinct, titleHits: titleHits, occurrences: occurrences)
        }.sorted { lhs, rhs in
            if lhs.distinct != rhs.distinct { return lhs.distinct > rhs.distinct }
            if lhs.titleHits != rhs.titleHits { return lhs.titleHits > rhs.titleHits }
            if lhs.occurrences != rhs.occurrences { return lhs.occurrences > rhs.occurrences }
            return lhs.order < rhs.order
        }.map(\.item)
    }
}

/// Bounded relevant-page context gathered from opt-in KBs for meeting summaries.
struct KnowledgeBaseContextProvider: Sendable {
    static let maximumContextBytes = 16_384
    static let maximumSelectedPages = 6
    static let perPageReadBytes = 8_192

    private let makeStore: @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore

    init(makeStore: @escaping @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore = { KnowledgeBaseStoreFactory.makeStore(for: $0) }) {
        self.makeStore = makeStore
    }

    @concurrent
    func collectContext(profiles: [KnowledgeBaseProfile],
                        title: String,
                        transcript: String,
                        typedNotes: String) async -> String? {
        let activeProfiles = profiles.filter { $0.isEnabled && $0.useForSummaryContext }
        guard !activeProfiles.isEmpty else { return nil }

        let queryText = [title, typedNotes, String(transcript.prefix(12_000))].joined(separator: "\n")
        let keywords = KnowledgeBaseTextSearch.keywords(from: queryText, limit: 35)

        struct RankedCandidate {
            let store: any KnowledgeBaseStore
            let page: KnowledgeBasePageSummary
            let isGlossary: Bool
            let score: Int
        }

        var ranked: [RankedCandidate] = []
        for profile in activeProfiles {
            if Task.isCancelled { return nil }
            let store = makeStore(profile)
            let pages: [KnowledgeBasePageSummary]
            do {
                pages = try await store.listPages()
            } catch {
                Log.knowledgeBase.error("Could not list knowledge base pages: \(ErrorTag(error), privacy: .public)")
                continue
            }
            let glossarySet = Set(profile.glossaryFiles.map { $0.lowercased() })
            for page in pages {
                let isGlossary = glossarySet.contains(page.relativePath.lowercased())
                let score = Self.score(page: page, keywords: keywords)
                if score > 0 || isGlossary {
                    ranked.append(RankedCandidate(store: store, page: page, isGlossary: isGlossary, score: score))
                }
            }
        }

        guard !ranked.isEmpty else { return nil }
        ranked.sort { lhs, rhs in
            if lhs.isGlossary != rhs.isGlossary { return lhs.isGlossary && !rhs.isGlossary }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.page.relativePath.localizedStandardCompare(rhs.page.relativePath) == .orderedAscending
        }

        var blocks: [String] = []
        var usedBytes = 0
        for candidate in ranked {
            if Task.isCancelled { return nil }
            if blocks.count >= Self.maximumSelectedPages { break }
            let remaining = Self.maximumContextBytes - usedBytes
            guard remaining > 256 else { break }

            let readLimit = min(Self.perPageReadBytes, remaining)
            guard let raw = try? await candidate.store.readPage(id: candidate.page.id, maxBytes: readLimit) else {
                continue
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.utf8.contains(0) else { continue }

            let header = "### [\(candidate.page.knowledgeBaseName)] \(candidate.page.title) (\(candidate.page.relativePath))\n\n"
            let separatorBytes = blocks.isEmpty ? 0 : 7 // "\n\n---\n\n"
            let maxBodyBytes = remaining - header.utf8.count - separatorBytes
            guard maxBodyBytes > 100 else { break }

            let body = Self.truncateUTF8(trimmed, maxBytes: maxBodyBytes)
            let block = header + body
            usedBytes += block.utf8.count + separatorBytes
            blocks.append(block)
        }

        guard !blocks.isEmpty else { return nil }
        return blocks.joined(separator: "\n\n---\n\n")
    }

    private static func score(page: KnowledgeBasePageSummary, keywords: [String]) -> Int {
        guard !keywords.isEmpty else { return 0 }
        let titleTokens = KnowledgeBaseTextSearch.tokenize(page.title)
        let pathTokens = KnowledgeBaseTextSearch.tokenize(page.relativePath)
        let headingTokens = page.headings.flatMap { KnowledgeBaseTextSearch.tokenize($0) }
        let tagTokens = page.tags.flatMap { KnowledgeBaseTextSearch.tokenize($0) }
        let bodyTokens = KnowledgeBaseTextSearch.tokenize(page.searchableExcerpt)
        var score = 0
        for keyword in keywords {
            if titleTokens.contains(where: { KnowledgeBaseTextSearch.tokenMatches($0, keyword: keyword) }) {
                score += 6
            }
            if tagTokens.contains(where: { KnowledgeBaseTextSearch.tokenMatches($0, keyword: keyword) }) {
                score += 4
            }
            if headingTokens.contains(where: { KnowledgeBaseTextSearch.tokenMatches($0, keyword: keyword) }) {
                score += 3
            }
            if pathTokens.contains(where: { KnowledgeBaseTextSearch.tokenMatches($0, keyword: keyword) }) {
                score += 2
            }
            if bodyTokens.contains(where: { KnowledgeBaseTextSearch.tokenMatches($0, keyword: keyword) }) {
                score += 1
            }
        }
        return score
    }

    static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes, maxBytes > 16 else { return text }
        var end = text.startIndex
        var bytes = 0
        let limit = maxBytes - 4
        for index in text.indices {
            let charBytes = String(text[index]).utf8.count
            if bytes + charBytes > limit { break }
            bytes += charBytes
            end = text.index(after: index)
        }
        return String(text[..<end]).trimmingCharacters(in: .whitespacesAndNewlines) + "\n…"
    }
}

/// Candidate canonical spelling extracted locally from configured KB glossary or people Markdown files.
struct KnowledgeBaseGlossaryCandidate: Equatable, Hashable, Sendable {
    let term: String
    let sourcePath: String
    let detail: String?
}

/// Pure deterministic extractor for terms and names from Markdown glossaries, tables, and bullet lists.
enum KnowledgeBaseGlossaryExtractor {
    private static let genericHeadings: Set<String> = [
        "overview", "introduction", "notes", "summary", "table of contents", "contents",
        "references", "links", "glossary", "terminology", "acronyms", "people", "team",
        "stakeholders", "members", "contacts", "changelog", "history", "appendix",
        "open questions", "decisions", "action items", "general", "other", "misc",
    ]

    private static let nonGlossaryTerms: Set<String> = [
        "date", "when", "status", "state", "owner", "owners", "source", "sources",
        "update", "updates", "note", "notes", "context", "background", "risk", "risks",
        "blocker", "blockers", "blocked", "next", "next step", "next steps", "todo",
        "action", "actions", "impact", "timeline", "target", "priority", "result",
        "outcome", "details", "detail", "example", "examples", "link", "links",
        "reference", "references", "see also", "open", "closed", "tbd", "wip", "done",
        "later", "today", "yesterday", "yes", "no", "item", "items", "issue", "issues",
        "question", "questions", "decision", "decisions", "topic", "topics",
    ]

    private static let glossaryTableHeaderLabels: Set<String> = [
        "term", "name", "acronym", "person", "people", "stakeholder", "vendor",
        "product", "system", "word", "abbreviation", "member", "contact", "alias",
        "service", "component", "organization", "org", "company", "who",
    ]

    private static let nonGlossaryTableHeaderLabels: Set<String> = [
        "date", "when", "status", "state", "item", "open item", "issue", "task",
        "action", "action item", "topic", "question", "decision", "risk", "milestone",
        "id", "#", "area", "category", "priority", "update", "note", "notes",
        "change", "version", "phase", "step", "deliverable", "metric", "summary",
    ]

    static func extract(from files: [(relativePath: String, markdown: String)],
                        excluding existing: KnownWordsList) -> (candidates: [KnowledgeBaseGlossaryCandidate], skippedKnownCount: Int) {
        var seenTokens: Set<[String]> = []
        var candidates: [KnowledgeBaseGlossaryCandidate] = []
        var skippedKnownCount = 0

        for file in files {
            let parsed = MarkdownFrontmatter.parse(file.markdown, fallbackTitle: "")
            let lines = parsed.body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
            var inFence = false
            var inTable = false
            var skipCurrentTable = false

            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    inFence.toggle()
                    inTable = false
                    skipCurrentTable = false
                    continue
                }
                guard !inFence, !trimmed.isEmpty else {
                    inTable = false
                    skipCurrentTable = false
                    continue
                }

                let entry: (term: String, detail: String?)?
                if trimmed.hasPrefix("|") {
                    if !inTable {
                        inTable = true
                        let firstHeader = tableFirstCell(trimmed)?.lowercased() ?? ""
                        skipCurrentTable = nonGlossaryTableHeaderLabels.contains(firstHeader)
                    }
                    entry = skipCurrentTable ? nil : extractFromTableRow(trimmed)
                } else {
                    inTable = false
                    skipCurrentTable = false
                    entry = extractFromBullet(trimmed) ?? extractFromHeading(trimmed)
                }

                if let entry {
                    guard let cleaned = cleanTerm(entry.term) else { continue }
                    guard (try? KnownWordAddition.correctAsHeard(cleaned)) != nil else { continue }
                    guard let phrase = Phrase(cleaned) else { continue }
                    guard seenTokens.insert(phrase.tokens).inserted else { continue }

                    if existing.knows(cleaned) {
                        skippedKnownCount += 1
                    } else {
                        candidates.append(KnowledgeBaseGlossaryCandidate(
                            term: cleaned,
                            sourcePath: file.relativePath,
                            detail: entry.detail
                        ))
                    }
                }
            }
        }

        return (candidates, skippedKnownCount)
    }

    private static func tableFirstCell(_ line: String) -> String? {
        let cells = line.split(separator: "|", omittingEmptySubsequences: false)
            .dropFirst()
            .dropLast(line.hasSuffix("|") ? 1 : 0)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard cells.count >= 2 else { return nil }
        return stripMarkdownEmphasis(cells[0])
    }

    private static func extractFromTableRow(_ line: String) -> (term: String, detail: String?)? {
        guard line.hasPrefix("|") else { return nil }
        let cells = line.split(separator: "|", omittingEmptySubsequences: false)
            .dropFirst()
            .dropLast(line.hasSuffix("|") ? 1 : 0)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard cells.count >= 2 else { return nil }
        let first = stripMarkdownEmphasis(cells[0])
        let second = stripMarkdownEmphasis(cells[1])
        // Skip separator rows (| --- | --- |) and header rows (| Term | Definition |)
        if first.allSatisfy({ $0 == "-" || $0 == ":" || $0 == " " }) { return nil }
        let lowerFirst = first.lowercased()
        if glossaryTableHeaderLabels.contains(lowerFirst) || nonGlossaryTableHeaderLabels.contains(lowerFirst) {
            return nil
        }
        return (first, second.isEmpty ? nil : second)
    }

    private static func extractFromBullet(_ line: String) -> (term: String, detail: String?)? {
        let prefixes = ["- ", "* ", "+ "]
        guard let prefix = prefixes.first(where: { line.hasPrefix($0) }) else { return nil }
        let rest = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        // Prefer bold lead-in: `- **Term** — detail` or `- **Term**: detail`
        if rest.hasPrefix("**"), let closing = rest.range(of: "**", range: rest.index(rest.startIndex, offsetBy: 2)..<rest.endIndex) {
            let rawTerm = String(rest[rest.index(rest.startIndex, offsetBy: 2)..<closing.lowerBound])
            let tail = String(rest[closing.upperBound...])
                .trimmingCharacters(in: CharacterSet(charactersIn: " :-—–"))
            return (rawTerm, tail.isEmpty ? nil : tail)
        }
        for separator in [" — ", " – ", " - ", ": "] {
            if let range = rest.range(of: separator) {
                let rawTerm = stripMarkdownEmphasis(String(rest[..<range.lowerBound]))
                let tail = String(rest[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                let wordCount = rawTerm.split(whereSeparator: \.isWhitespace).count
                if rawTerm.count <= 40, wordCount <= 3 {
                    return (rawTerm, tail.isEmpty ? nil : tail)
                }
            }
        }
        return nil
    }

    private static func extractFromHeading(_ line: String) -> (term: String, detail: String?)? {
        guard line.hasPrefix("## ") || line.hasPrefix("### ") else { return nil }
        let raw = line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
        let cleaned = stripMarkdownEmphasis(raw)
        guard !genericHeadings.contains(cleaned.lowercased()) else { return nil }
        return (cleaned, nil)
    }

    private static func stripMarkdownEmphasis(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespaces)
        // Strip [[wikilinks|alias]] -> alias or target
        if value.hasPrefix("[[") && value.hasSuffix("]]") {
            let inner = String(value.dropFirst(2).dropLast(2))
            value = inner.split(separator: "|").last.map(String.init) ?? inner
        }
        // Strip markdown links [label](url)
        if value.hasPrefix("["), let mid = value.range(of: "]("), value.hasSuffix(")") {
            value = String(value[value.index(after: value.startIndex)..<mid.lowerBound])
        }
        for wrapper in ["**", "__", "`", "*", "_"] {
            if value.hasPrefix(wrapper) && value.hasSuffix(wrapper) && value.count > wrapper.count * 2 {
                value = String(value.dropFirst(wrapper.count).dropLast(wrapper.count))
            }
        }
        return value.trimmingCharacters(in: .whitespaces)
    }

    private static func looksLikeDateOrNumeric(_ text: String) -> Bool {
        guard let first = text.first else { return true }
        if first.isNumber || first == "#" { return true }
        // Reject ISO or slash dates anywhere inside the term (e.g. 2026-10-21, 10/21/2026).
        let bytes = Array(text.utf8)
        if bytes.count >= 7 {
            for i in 0...(bytes.count - 7) {
                let d0 = bytes[i], d1 = bytes[i + 1], d2 = bytes[i + 2], d3 = bytes[i + 3]
                let sep = bytes[i + 4]
                let m0 = bytes[i + 5], m1 = bytes[i + 6]
                let isDigit: (UInt8) -> Bool = { $0 >= 48 && $0 <= 57 }
                if isDigit(d0) && isDigit(d1) && isDigit(d2) && isDigit(d3)
                    && (sep == 45 || sep == 47) && isDigit(m0) && isDigit(m1) {
                    return true
                }
            }
        }
        return false
    }

    private static func cleanTerm(_ raw: String) -> String? {
        var term = stripMarkdownEmphasis(raw)
        // Drop parenthetical glosses at the end like "API (Application Programming Interface)"
        if let paren = term.firstIndex(of: "(") {
            term = String(term[..<paren]).trimmingCharacters(in: .whitespaces)
        }
        term = term.trimmingCharacters(in: CharacterSet(charactersIn: " :;,.-—–\"'"))
        guard term.count >= 2, term.count <= 48 else { return nil }
        guard term.contains(where: \.isLetter) else { return nil }
        guard !looksLikeDateOrNumeric(term) else { return nil }
        guard !term.contains(","), !term.contains(";") else { return nil }
        let words = term.split(whereSeparator: \.isWhitespace)
        guard words.count <= 4 else { return nil }
        let lower = term.lowercased()
        guard !genericHeadings.contains(lower), !nonGlossaryTerms.contains(lower) else { return nil }
        return term
    }
}
