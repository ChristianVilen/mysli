import Foundation

struct PreviousMeetingPrep: Equatable, Sendable {
    let folder: MeetingFolder
    let title: String
    let date: Date?
    /// Plain-text UI excerpt (unlike `summaryBody`, which holds bounded markdown for AI Prep Brief).
    let summaryExcerpt: String
    let summaryBody: String
    /// Unchecked checklist action items from `summary.md` with `action-items.json` overrides applied.
    let openActionItems: [MeetingActionItem]
    /// Deduplicated "Still open" / "Not mentioned" items from `## Previous action items` not in `openActionItems`.
    let carriedOverItems: [CarriedOverActionItem]

    init(folder: MeetingFolder,
         title: String,
         date: Date?,
         summaryExcerpt: String,
         summaryBody: String? = nil,
         openActionItems: [MeetingActionItem],
         carriedOverItems: [CarriedOverActionItem] = []) {
        self.folder = folder
        self.title = title
        self.date = date
        self.summaryExcerpt = summaryExcerpt
        self.summaryBody = summaryBody ?? summaryExcerpt
        self.openActionItems = openActionItems
        self.carriedOverItems = carriedOverItems
    }

    var totalOpenCount: Int {
        openActionItems.count + carriedOverItems.count
    }
}

struct PrepRelatedDoc: Equatable, Hashable, Sendable {
    let vaultName: String
    let relativePath: String
    let title: String
    let excerpt: String
    let fileURL: URL?
    /// Only docs from knowledge bases opted into AI sharing (`useForSummaryContext` or `useForAsk`) may reach AI Prep Brief.
    let allowForAI: Bool

    init(vaultName: String,
         relativePath: String,
         title: String? = nil,
         excerpt: String,
         fileURL: URL?,
         allowForAI: Bool = true) {
        self.vaultName = vaultName
        self.relativePath = relativePath
        self.title = title ?? URL(fileURLWithPath: relativePath).deletingPathExtension().lastPathComponent
        self.excerpt = excerpt
        self.fileURL = fileURL
        self.allowForAI = allowForAI
    }
}

struct MeetingPrepContext: Equatable, Sendable {
    let lastMeeting: PreviousMeetingPrep?
    let relatedDocs: [PrepRelatedDoc]

    static let empty = MeetingPrepContext(lastMeeting: nil, relatedDocs: [])

    var isEmpty: Bool {
        lastMeeting == nil && relatedDocs.isEmpty
    }
}

struct MeetingPrepLoader: Sendable {
    static let maximumRelatedDocs = 3
    static let maximumExcerptLength = 240
    static let maximumSummaryReadBytes = MeetingActionItems.maximumSummaryBytes
    static let maximumSummaryBodyBytes = 8_192
    private static let fallbackPageReadBytes = 2_048

    private let makeStore: @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore

    init(makeStore: @escaping @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore = { KnowledgeBaseStoreFactory.makeStore(for: $0) }) {
        self.makeStore = makeStore
    }

    @concurrent
    func load(occurrence: CalendarOccurrence,
              meetingsRoot: URL,
              knowledgeBases: [KnowledgeBaseProfile],
              calendar: Calendar = .current,
              locale: Locale = .current) async -> MeetingPrepContext {
        if Task.isCancelled { return .empty }

        let lastMeeting = loadPreviousMeeting(for: occurrence, in: meetingsRoot, calendar: calendar)
        if Task.isCancelled { return .empty }

        let relatedDocs = await loadRelatedDocs(
            for: occurrence,
            lastMeeting: lastMeeting,
            knowledgeBases: knowledgeBases,
            locale: locale
        )
        if Task.isCancelled { return .empty }
        return MeetingPrepContext(lastMeeting: lastMeeting, relatedDocs: relatedDocs)
    }

    private func loadPreviousMeeting(for occurrence: CalendarOccurrence,
                                     in meetingsRoot: URL,
                                     calendar: Calendar) -> PreviousMeetingPrep? {
        guard let seriesID = occurrence.seriesID,
              let folder = MeetingFolder.latestSummarized(inSeries: seriesID,
                                                          in: meetingsRoot,
                                                          before: occurrence.start,
                                                          calendar: calendar) else {
            return nil
        }
        guard case .loaded(let markdown) = RegularTextFile.read(folder.url(for: .summary),
                                                                maxBytes: Self.maximumSummaryReadBytes),
              !markdown.utf8.contains(0) else {
            return nil
        }

        let title = folder.title
        let date = folder.start(calendar: calendar)
        let overrides = MeetingActionItemStateStore.readOverrides(for: folder)
        let parsedChecklist = MeetingActionItems.parse(
            markdown: markdown,
            meeting: folder,
            meetingTitle: title,
            meetingStart: date,
            overrides: overrides
        )
        let openChecklist = parsedChecklist.filter { !$0.isDone }
        let checklistKeys = Set(parsedChecklist.map {
            MeetingActionItems.itemKey(owner: $0.owner, task: $0.task, occurrence: 0)
        })
        let carriedOver = MeetingActionItems.openItems(in: folder).filter { item in
            let key = MeetingActionItems.itemKey(owner: item.owner, task: item.task, occurrence: 0)
            return !checklistKeys.contains(key)
        }

        let excerpt = Self.summaryExcerpt(from: markdown, maxLength: Self.maximumExcerptLength)
        let boundedBody = KnowledgeBaseContextProvider.truncateUTF8(
            markdown.trimmingCharacters(in: .whitespacesAndNewlines),
            maxBytes: Self.maximumSummaryBodyBytes
        )

        return PreviousMeetingPrep(
            folder: folder,
            title: title,
            date: date,
            summaryExcerpt: excerpt,
            summaryBody: boundedBody,
            openActionItems: openChecklist,
            carriedOverItems: carriedOver
        )
    }

    private func loadRelatedDocs(for occurrence: CalendarOccurrence,
                                 lastMeeting: PreviousMeetingPrep?,
                                 knowledgeBases: [KnowledgeBaseProfile],
                                 locale: Locale) async -> [PrepRelatedDoc] {
        let enabledProfiles = knowledgeBases.filter(\.isEnabled)
        guard !enabledProfiles.isEmpty else { return [] }

        var queryParts: [String] = []
        if let normalizedTitle = MeetingTitle.normalized(occurrence.title) {
            queryParts.append(normalizedTitle)
        }
        if let lastTitle = lastMeeting?.title,
           queryParts.first?.caseInsensitiveCompare(lastTitle) != .orderedSame {
            queryParts.append(lastTitle)
        }
        let keywords = KnowledgeBaseTextSearch.keywords(
            from: queryParts.joined(separator: " "),
            limit: 20,
            locale: locale
        )
        guard !keywords.isEmpty else { return [] }

        struct Candidate {
            let store: any KnowledgeBaseStore
            let page: KnowledgeBasePageSummary
            let allowForAI: Bool
        }

        var candidates: [(item: Candidate, titleTokens: [String], allTokens: [String])] = []
        for profile in enabledProfiles {
            if Task.isCancelled { return [] }
            let store = makeStore(profile)
            let allowForAI = profile.useForSummaryContext || profile.useForAsk
            let pages: [KnowledgeBasePageSummary]
            do {
                pages = try await store.listPages()
            } catch {
                Log.knowledgeBase.error("Could not list knowledge base pages for meeting prep: \(ErrorTag(error), privacy: .public)")
                continue
            }
            for page in pages {
                let tokens = KnowledgeBaseTextSearch.pageTokens(for: page, locale: locale)
                candidates.append((
                    item: Candidate(store: store, page: page, allowForAI: allowForAI),
                    titleTokens: tokens.titleTokens,
                    allTokens: tokens.allTokens
                ))
            }
        }

        guard !candidates.isEmpty else { return [] }
        let ranked = KnowledgeBaseTextSearch.rank(candidates, keywords: keywords)
        let chosen = Array(ranked.prefix(Self.maximumRelatedDocs))

        var docs: [PrepRelatedDoc] = []
        docs.reserveCapacity(chosen.count)
        for candidate in chosen {
            if Task.isCancelled { return [] }
            let rawExcerpt: String
            if !candidate.page.searchableExcerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                rawExcerpt = candidate.page.searchableExcerpt
            } else if let rawPage = try? await candidate.store.readPage(
                id: candidate.page.id,
                maxBytes: Self.fallbackPageReadBytes
            ) {
                rawExcerpt = MarkdownFrontmatter.parse(rawPage, fallbackTitle: candidate.page.title).body
            } else {
                rawExcerpt = ""
            }
            let cleanExcerpt = Self.plainMarkdownExcerpt(from: rawExcerpt, maxLength: Self.maximumExcerptLength)
            docs.append(PrepRelatedDoc(
                vaultName: candidate.page.knowledgeBaseName,
                relativePath: candidate.page.relativePath,
                title: candidate.page.title,
                excerpt: cleanExcerpt,
                fileURL: candidate.page.openURL,
                allowForAI: candidate.allowForAI
            ))
        }
        return docs
    }

    /// Extracts a concise plain-text summary excerpt from `summary.md`, skipping headings and
    /// carried-over / action-item checklists when prose or bullet blocks exist.
    static func summaryExcerpt(from markdown: String, maxLength: Int = maximumExcerptLength) -> String {
        extractPlainExcerpt(from: markdown, preferProseOverActions: true, maxLength: maxLength)
    }

    static func plainMarkdownExcerpt(from markdown: String, maxLength: Int = maximumExcerptLength) -> String {
        let cleaned = markdown.replacingOccurrences(of: "\0", with: "")
        let body = MarkdownFrontmatter.parse(cleaned, fallbackTitle: "").body
        return extractPlainExcerpt(from: body, preferProseOverActions: false, maxLength: maxLength)
    }

    private static func extractPlainExcerpt(from markdown: String,
                                            preferProseOverActions: Bool,
                                            maxLength: Int) -> String {
        let page = SummaryPage(markdown: markdown)
        let previousSectionTitle = CarriedOverActionItem.sectionHeading.lowercased()
        var inPreviousSection = false
        var primary: [String] = []
        var fallback: [String] = []

        for block in page.blocks {
            switch block {
            case .heading(let heading):
                let plain = normalizePlain(SummaryPage.stripInlineMarkdown(heading))
                if preferProseOverActions {
                    inPreviousSection = plain.lowercased() == previousSectionTitle
                } else if !plain.isEmpty {
                    fallback.append(plain)
                }
            case .paragraph(let text):
                let plain = normalizePlain(SummaryPage.stripInlineMarkdown(text))
                if !plain.isEmpty { primary.append(plain) }
            case .bullet(let text, _):
                let plain = normalizePlain(SummaryPage.stripInlineMarkdown(text))
                guard !plain.isEmpty else { continue }
                if preferProseOverActions && inPreviousSection {
                    fallback.append(plain)
                } else {
                    primary.append(plain)
                }
            case .action(_, let owner, let task):
                let cleanTask = normalizePlain(SummaryPage.stripInlineMarkdown(task))
                guard !cleanTask.isEmpty else { continue }
                let formatted: String
                if let owner {
                    let cleanOwner = normalizePlain(SummaryPage.stripInlineMarkdown(owner))
                    formatted = cleanOwner.isEmpty ? cleanTask : "\(cleanOwner): \(cleanTask)"
                } else {
                    formatted = cleanTask
                }
                if preferProseOverActions {
                    fallback.append(formatted)
                } else {
                    primary.append(formatted)
                }
            }
        }

        let joined = (primary.isEmpty ? fallback : primary).joined(separator: " ")
        return truncatePlain(joined, maxLength: maxLength)
    }

    private static func normalizePlain(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    private static func truncatePlain(_ text: String, maxLength: Int) -> String {
        guard maxLength > 1, text.count > maxLength else { return text }
        let limit = text.index(text.startIndex, offsetBy: maxLength - 1)
        let prefix = text[..<limit]
        let cut: Substring
        if let lastSpace = prefix.lastIndex(of: " "), lastSpace > prefix.startIndex {
            cut = prefix[..<lastSpace]
        } else {
            cut = prefix
        }
        return cut.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}
