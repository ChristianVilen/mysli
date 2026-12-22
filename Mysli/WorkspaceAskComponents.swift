import AppKit

/// One completed question-and-answer turn kept strictly in memory for the current Ask session.
struct MeetingAskTurn: Equatable {
    let question: String
    let answer: MeetingAskAnswer
}

/// Starter prompt shown on the idle Ask canvas so the user immediately sees what Ask can do.
struct MeetingAskStarter: Equatable, Sendable {
    let kicker: String
    let prompt: String

    static func defaults(for scope: MeetingAskScope, knowledgeBaseNames: [String]) -> [MeetingAskStarter] {
        let kbLabel = knowledgeBaseNames.first ?? "your knowledge base"
        switch scope {
        case .meetings:
            return [
                MeetingAskStarter(kicker: "Follow-ups", prompt: "What action items are still open from recent meetings?"),
                MeetingAskStarter(kicker: "Decisions", prompt: "Summarize the key decisions we made this week"),
                MeetingAskStarter(kicker: "Blockers", prompt: "What blockers or open risks came up recently?"),
                MeetingAskStarter(kicker: "Catch-up", prompt: "Give me a quick catch-up on our last few calls")
            ]
        case .knowledgeBase:
            return [
                MeetingAskStarter(kicker: "Overview", prompt: "Summarize the main architecture and goals in \(kbLabel)"),
                MeetingAskStarter(kicker: "Ownership", prompt: "Who owns the key workstreams in \(kbLabel)?"),
                MeetingAskStarter(kicker: "Checklist", prompt: "What are our current priorities and open milestones in \(kbLabel)?"),
                MeetingAskStarter(kicker: "Glossary", prompt: "Explain the key terms and projects in \(kbLabel)")
            ]
        case .both:
            return [
                MeetingAskStarter(kicker: "Cross-check", prompt: "What changed in recent meetings that isn't reflected in \(kbLabel) yet?"),
                MeetingAskStarter(kicker: "Follow-ups", prompt: "What action items are still open from recent meetings?"),
                MeetingAskStarter(kicker: "Decisions", prompt: "Summarize decisions made this week across calls and docs"),
                MeetingAskStarter(kicker: "Status", prompt: "Where do we stand on our current workstreams?")
            ]
        }
    }
}

/// Reads `summary.md` for meetings (never transcripts or typed notes) or the local KB Markdown file.
/// `excerpt(for:)` reads cited sources for inspector snippets; `load(_:)` loads the full preview on click.
enum MeetingAskSourceLoader {
    private static let maxBytes = 131_072

    enum Loaded: Equatable, Sendable {
        case markdown(String)
        case unavailable(String)
    }

    @concurrent
    static func load(_ source: MeetingAskSource) async -> Loaded {
        switch source.target {
        case .meeting(let folder):
            let url = folder.url(for: .summary)
            switch RegularTextFile.read(url, maxBytes: maxBytes) {
            case .loaded(let text):
                return .markdown(text)
            case .missing:
                return .unavailable("This meeting's summary file is no longer in the meetings folder.")
            case .tooLarge:
                return .unavailable("This summary is too large to preview inline. Open it in Meetings instead.")
            case .unreadable:
                return .unavailable("Could not read this meeting's summary.")
            }
        case .knowledgeBasePage(_, _, let url):
            guard let url else {
                return .unavailable("This knowledge base page has no readable local file path.")
            }
            switch RegularTextFile.read(url, maxBytes: maxBytes) {
            case .loaded(let text):
                return .markdown(stripFrontmatter(text))
            case .missing:
                return .unavailable("This file could not be found in the knowledge base.")
            case .tooLarge:
                return .unavailable("This document is too large to preview inline. Open it in your default editor.")
            case .unreadable:
                return .unavailable("Could not read this knowledge base page.")
            }
        }
    }

    /// Removes leading YAML frontmatter (`--- ... ---`) so inline KB previews start cleanly at the document body.
    static func stripFrontmatter(_ markdown: String) -> String {
        let lines = markdown.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return markdown }
        for index in 1..<lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." {
                return lines[(index + 1)...].joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return markdown
    }

    /// Short plain-text excerpt for a cited source card on the inspector list.
    @concurrent
    static func excerpt(for source: MeetingAskSource, maxChars: Int = 150) async -> String {
        guard case .markdown(let raw) = await load(source) else { return "" }
        let page = SummaryPage(markdown: raw)
        let pieces: [String] = page.blocks.compactMap { block in
            switch block {
            case .paragraph(let text): return SummaryPage.stripInlineMarkdown(text)
            case .bullet(let text, _): return SummaryPage.stripInlineMarkdown(text)
            case .action(_, _, let task): return SummaryPage.stripInlineMarkdown(task)
            case .heading: return nil
            }
        }
        let joined = pieces.joined(separator: " ")
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard joined.count > maxChars else { return joined }
        let cut = joined.index(joined.startIndex, offsetBy: maxChars)
        return String(joined[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}

/// Interactive starter-prompt tile shown on the idle Ask canvas.
@MainActor
final class AskStarterCardButton: HoverRowButton {
    let starter: MeetingAskStarter

    init(starter: MeetingAskStarter) {
        self.starter = starter
        super.init(cornerRadius: 12)

        let kicker = NSTextField(labelWithString: starter.kicker.uppercased())
        kicker.font = .systemFont(ofSize: 10, weight: .semibold)
        kicker.textColor = ReadableColor.quiet

        let prompt = NSTextField(wrappingLabelWithString: starter.prompt)
        prompt.font = .systemFont(ofSize: 12.5, weight: .medium)
        prompt.textColor = .labelColor
        prompt.maximumNumberOfLines = 2
        prompt.lineBreakMode = .byWordWrapping
        prompt.cell?.wraps = true
        prompt.cell?.truncatesLastVisibleLine = true
        prompt.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = SettingsLayout.stack(spacing: 5)
        SettingsLayout.add(kicker, to: stack)
        SettingsLayout.add(prompt, to: stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -12)
        ])
        Self.hideInternalAccessibility(in: stack)

        setAccessibilityLabel("\(starter.kicker): \(starter.prompt)")
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(isHovered ? 0.08 : 0.04).cgColor
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(isHovered ? 0.18 : 0.10).cgColor
            layer?.borderWidth = 0.75
        }
    }
}

/// Interactive source card inside the right-hand Sources Inspector.
@MainActor
final class AskSourceCardButton: HoverRowButton {
    let source: MeetingAskSource
    var isSelectedSource = false {
        didSet {
            guard isSelectedSource != oldValue else { return }
            updateAppearance()
        }
    }

    private let excerptLabel = NSTextField(wrappingLabelWithString: "")

    init(source: MeetingAskSource, metaText: String) {
        self.source = source
        super.init(cornerRadius: 10)
        tag = source.number

        let meta = NSTextField(labelWithString: metaText)
        meta.font = .systemFont(ofSize: 10.5, weight: .medium)
        meta.textColor = .secondaryLabelColor
        meta.lineBreakMode = .byTruncatingMiddle
        meta.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let title = NSTextField(wrappingLabelWithString: source.title)
        title.font = .systemFont(ofSize: 12.5, weight: .semibold)
        title.textColor = .labelColor
        title.maximumNumberOfLines = 2
        title.lineBreakMode = .byWordWrapping
        title.cell?.wraps = true
        title.cell?.truncatesLastVisibleLine = true
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        excerptLabel.font = .systemFont(ofSize: 11.5)
        excerptLabel.textColor = .secondaryLabelColor
        excerptLabel.maximumNumberOfLines = 3
        excerptLabel.lineBreakMode = .byWordWrapping
        excerptLabel.cell?.wraps = true
        excerptLabel.cell?.truncatesLastVisibleLine = true
        excerptLabel.isHidden = true
        excerptLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let actionCue = NSTextField(labelWithString: "Read here ›")
        actionCue.font = .systemFont(ofSize: 11, weight: .medium)
        actionCue.textColor = ReadableColor.text(.controlAccentColor, onFillAlpha: 0)

        let stack = SettingsLayout.stack(spacing: 4)
        SettingsLayout.add(meta, to: stack)
        SettingsLayout.add(title, to: stack)
        SettingsLayout.add(excerptLabel, to: stack)
        stack.setCustomSpacing(6, after: excerptLabel)
        SettingsLayout.add(actionCue, to: stack)
        SettingsLayout.fill(stack, in: self, insets: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        Self.hideInternalAccessibility(in: stack)

        setAccessibilityLabel("[\(source.number)] \(source.title). Read source inline.")
        toolTip = "Read \(source.title) inline"
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setExcerpt(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        excerptLabel.stringValue = trimmed
        excerptLabel.isHidden = trimmed.isEmpty
    }

    override func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelectedSource {
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
                layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.45).cgColor
            } else {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(isHovered ? 0.08 : 0.04).cgColor
                layer?.borderColor = NSColor.labelColor.withAlphaComponent(isHovered ? 0.18 : 0.10).cgColor
            }
            layer?.borderWidth = 0.75
        }
    }
}

/// Right-hand Tahoe Liquid Glass inspector for Ask:
/// - Idle: displays what Ask searches right now (recent summaries + Ask-enabled KBs) and privacy note.
/// - Answered: lists cited sources with excerpts; clicking any source opens it in the inline reader.
/// - Reading: displays the full rendered `summary.md` or KB Markdown page beside the answer,
///   with `‹ All Sources` and `Open in Meetings ›` / `Open in Editor ↗`.
@MainActor
final class AskSourceInspectorView: NSView {
    let glass = SettingsGlass(radius: 14)
    let backToSourcesButton = NSButton(title: "All Sources", target: nil, action: nil)
    let openFullSourceButton = NSButton(title: "Open in Meetings ›", target: nil, action: nil)
    let readerTextView = NSTextView()
    private(set) var sourceCards: [AskSourceCardButton] = []
    private(set) var readingSource: MeetingAskSource?

    /// The controls in reading order, for Tab. AppKit steps over the hidden ones.
    var keyViews: [NSView] { sourceCards + [backToSourcesButton, openFullSourceButton, readerTextView] }

    var onSelectSource: ((MeetingAskSource) -> Void)?
    var onOpenFullSource: ((MeetingAskSource) -> Void)?
    var onCloseReader: (() -> Void)?

    private let listScroll = NSScrollView()
    private let listContent = SettingsLayout.stack(spacing: 12)
    private let readerContainer = NSView()
    private let readerMetaLabel = NSTextField(labelWithString: "")
    private let readerTitleLabel = NSTextField(wrappingLabelWithString: "")
    private let readerScroll = NSScrollView()
    private let readerSpinner = NSProgressIndicator()
    private let now: () -> Date
    private var displayedSources: [MeetingAskSource] = []
    private var knowledgeBaseNames: [String] = []
    private var excerptTask: Task<Void, Never>?
    private var readerTask: Task<Void, Never>?

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
        super.init(frame: .zero)
        buildUI()
        showIdle(knowledgeBaseNames: [])
    }

    isolated deinit {
        excerptTask?.cancel()
        readerTask?.cancel()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        glass.apply(options)
    }

    func showIdle(knowledgeBaseNames: [String]) {
        if displayedSources.isEmpty,
           readingSource == nil,
           !listContent.arrangedSubviews.isEmpty,
           self.knowledgeBaseNames == knowledgeBaseNames {
            return
        }
        self.knowledgeBaseNames = knowledgeBaseNames
        displayedSources = []
        readingSource = nil
        excerptTask?.cancel()
        readerTask?.cancel()
        sourceCards = []

        readerContainer.isHidden = true
        listScroll.isHidden = false
        clearListContent()

        let heading = makeSectionHeading("Searchable right now")
        SettingsLayout.add(heading, to: listContent)

        let meetingsCard = makeInfoCard(
            title: "Finished Meetings",
            meta: "Up to 30 recent summaries, or fewer when they are long",
            detail: "Matches keywords locally first, or uses your newest summaries when nothing matches directly."
        )
        SettingsLayout.add(meetingsCard, to: listContent)

        for kbName in knowledgeBaseNames {
            let kbCard = makeInfoCard(
                title: kbName,
                meta: "Knowledge base · Include in Ask is on",
                detail: "\(Bundle.main.appName) picks the pages that match on this Mac when Knowledge Base or Both is selected."
            )
            SettingsLayout.add(kbCard, to: listContent)
        }

        let privacy = SettingsLayout.label(
            "Never sends transcripts, typed notes, or audio. Questions and answers stay in memory until you quit \(Bundle.main.appName) or click Clear.",
            size: 11,
            secondary: true
        )
        SettingsLayout.add(privacy, to: listContent)
    }

    func showSources(_ newSources: [MeetingAskSource], knowledgeBaseNames: [String]) {
        self.knowledgeBaseNames = knowledgeBaseNames
        guard !newSources.isEmpty else {
            showIdle(knowledgeBaseNames: knowledgeBaseNames)
            return
        }
        if newSources == displayedSources, !sourceCards.isEmpty {
            return
        }
        displayedSources = newSources
        readingSource = nil
        excerptTask?.cancel()
        readerTask?.cancel()

        readerContainer.isHidden = true
        listScroll.isHidden = false
        clearListContent()

        let heading = makeSectionHeading("Cited sources (\(newSources.count))")
        SettingsLayout.add(heading, to: listContent)

        var cards: [AskSourceCardButton] = []
        for source in newSources {
            let card = AskSourceCardButton(source: source, metaText: sourceMetaText(for: source))
            card.target = self
            card.action = #selector(sourceCardClicked(_:))
            SettingsLayout.add(card, to: listContent)
            cards.append(card)
        }
        sourceCards = cards

        let captured = newSources
        excerptTask = Task { @MainActor [weak self] in
            for source in captured {
                if Task.isCancelled { return }
                let snippet = await MeetingAskSourceLoader.excerpt(for: source)
                guard !Task.isCancelled, let self else { return }
                self.sourceCards.first { $0.source == source }?.setExcerpt(snippet)
            }
        }
    }

    @discardableResult
    func openReader(for source: MeetingAskSource) -> Task<Void, Never> {
        readingSource = source
        for card in sourceCards {
            card.isSelectedSource = (card.source == source)
        }

        listScroll.isHidden = true
        readerContainer.isHidden = false

        backToSourcesButton.title = displayedSources.count > 1 ? "All Sources (\(displayedSources.count))" : "All Sources"
        switch source.target {
        case .meeting:
            openFullSourceButton.title = "Open in Meetings ›"
            openFullSourceButton.setAccessibilityLabel("Open \(source.title) in Meetings")
            openFullSourceButton.isHidden = false
        case .knowledgeBasePage(_, _, let url):
            openFullSourceButton.title = "Open in Editor ↗"
            openFullSourceButton.setAccessibilityLabel("Open \(source.title) in default editor")
            openFullSourceButton.isHidden = (url == nil)
        }

        readerMetaLabel.stringValue = sourceMetaText(for: source)
        readerTitleLabel.stringValue = source.title
        readerTextView.string = ""
        readerSpinner.isHidden = false
        readerSpinner.startAnimation(nil)

        readerTask?.cancel()
        let task = Task { @MainActor [weak self] in
            let loaded = await MeetingAskSourceLoader.load(source)
            guard !Task.isCancelled, let self, self.readingSource == source else { return }
            self.readerSpinner.stopAnimation(nil)
            self.readerSpinner.isHidden = true
            switch loaded {
            case .markdown(let text):
                let page = SummaryPage(markdown: text)
                var blocks = page.blocks
                let normalizedSourceTitle = source.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if case .heading(let firstHeading) = blocks.first,
                   SummaryPage.stripInlineMarkdown(firstHeading)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(normalizedSourceTitle) == .orderedSame {
                    blocks.removeFirst()
                }
                if let rawTitle = page.title {
                    let cleanTitle = SummaryPage.stripInlineMarkdown(rawTitle)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanTitle.isEmpty,
                       cleanTitle.caseInsensitiveCompare(normalizedSourceTitle) != .orderedSame {
                        blocks.insert(.heading(rawTitle), at: 0)
                    }
                }
                let rendered = MeetingDocumentRenderer.summaryBody(blocks)
                self.readerTextView.textStorage?.setAttributedString(rendered)
            case .unavailable(let reason):
                let fallback = NSAttributedString(
                    string: reason,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 12.5),
                        .foregroundColor: NSColor.secondaryLabelColor
                    ]
                )
                self.readerTextView.textStorage?.setAttributedString(fallback)
            }
            self.readerScroll.contentView.scroll(to: .zero)
            self.readerScroll.reflectScrolledClipView(self.readerScroll.contentView)
        }
        readerTask = task
        return task
    }

    func closeReader() {
        readerTask?.cancel()
        readerTask = nil
        readingSource = nil
        for card in sourceCards {
            card.isSelectedSource = false
        }
        readerContainer.isHidden = true
        listScroll.isHidden = false
    }

    private func buildUI() {
        SettingsLayout.fill(glass, in: self)

        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.drawsBackground = false
        listScroll.borderType = .noBorder
        let listDoc = FlippedView()
        listDoc.translatesAutoresizingMaskIntoConstraints = false
        listScroll.documentView = listDoc
        listContent.translatesAutoresizingMaskIntoConstraints = false
        listDoc.addSubview(listContent)
        NSLayoutConstraint.activate([
            listContent.topAnchor.constraint(equalTo: listDoc.topAnchor, constant: 16),
            listContent.bottomAnchor.constraint(equalTo: listDoc.bottomAnchor, constant: -16),
            listContent.leadingAnchor.constraint(equalTo: listDoc.leadingAnchor, constant: 16),
            listContent.trailingAnchor.constraint(equalTo: listDoc.trailingAnchor, constant: -16),
            listDoc.widthAnchor.constraint(equalTo: listScroll.contentView.widthAnchor)
        ])

        backToSourcesButton.bezelStyle = .accessoryBarAction
        backToSourcesButton.isBordered = false
        backToSourcesButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        backToSourcesButton.symbolConfiguration = NSImage.SymbolConfiguration(scale: .small)
        backToSourcesButton.imagePosition = .imageLeading
        backToSourcesButton.imageHugsTitle = true
        backToSourcesButton.font = .systemFont(ofSize: 12, weight: .medium)
        backToSourcesButton.contentTintColor = .labelColor
        backToSourcesButton.keyEquivalent = ""
        backToSourcesButton.target = self
        backToSourcesButton.action = #selector(backClicked)
        backToSourcesButton.setAccessibilityLabel("Back to cited sources")

        openFullSourceButton.bezelStyle = .rounded
        openFullSourceButton.controlSize = .small
        openFullSourceButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        openFullSourceButton.contentTintColor = .controlAccentColor
        openFullSourceButton.keyEquivalent = ""
        openFullSourceButton.target = self
        openFullSourceButton.action = #selector(openFullClicked)

        let topSpacer = NSView()
        topSpacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        let topBar = NSStackView(views: [backToSourcesButton, topSpacer, openFullSourceButton])
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = 8
        topBar.setContentHuggingPriority(.required, for: .vertical)

        let topSep = MeetingPanelFill(color: .separatorColor, rounded: .none)

        readerMetaLabel.font = .systemFont(ofSize: 11, weight: .medium)
        readerMetaLabel.textColor = .secondaryLabelColor
        readerMetaLabel.lineBreakMode = .byTruncatingMiddle
        readerMetaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        readerMetaLabel.setContentHuggingPriority(.required, for: .vertical)

        readerTitleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        readerTitleLabel.textColor = .labelColor
        readerTitleLabel.lineBreakMode = .byWordWrapping
        readerTitleLabel.cell?.wraps = true
        readerTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        readerTitleLabel.setContentHuggingPriority(.required, for: .vertical)

        readerSpinner.style = .spinning
        readerSpinner.controlSize = .small
        readerSpinner.isDisplayedWhenStopped = false
        readerSpinner.isHidden = true

        readerTextView.isEditable = false
        readerTextView.isSelectable = true
        readerTextView.isRichText = true
        readerTextView.drawsBackground = false
        readerTextView.textContainerInset = NSSize(width: 0, height: 4)
        readerTextView.textContainer?.lineFragmentPadding = 0
        readerTextView.isVerticallyResizable = true
        readerTextView.isHorizontallyResizable = false
        readerTextView.autoresizingMask = [.width]
        readerTextView.textContainer?.widthTracksTextView = true
        readerTextView.setAccessibilityLabel("Source preview")

        readerScroll.documentView = readerTextView
        readerScroll.hasVerticalScroller = true
        readerScroll.autohidesScrollers = true
        readerScroll.borderType = .noBorder
        readerScroll.drawsBackground = false
        readerScroll.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        readerScroll.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .vertical)

        for child in [topBar, topSep, readerMetaLabel, readerTitleLabel, readerSpinner, readerScroll] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            readerContainer.addSubview(child)
        }

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: readerContainer.topAnchor, constant: 14),
            topBar.leadingAnchor.constraint(equalTo: readerContainer.leadingAnchor, constant: 16),
            topBar.trailingAnchor.constraint(equalTo: readerContainer.trailingAnchor, constant: -16),

            topSep.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 10),
            topSep.leadingAnchor.constraint(equalTo: readerContainer.leadingAnchor, constant: 16),
            topSep.trailingAnchor.constraint(equalTo: readerContainer.trailingAnchor, constant: -16),
            topSep.heightAnchor.constraint(equalToConstant: 1),

            readerMetaLabel.topAnchor.constraint(equalTo: topSep.bottomAnchor, constant: 14),
            readerMetaLabel.leadingAnchor.constraint(equalTo: readerContainer.leadingAnchor, constant: 16),
            readerMetaLabel.trailingAnchor.constraint(equalTo: readerContainer.trailingAnchor, constant: -16),

            readerTitleLabel.topAnchor.constraint(equalTo: readerMetaLabel.bottomAnchor, constant: 4),
            readerTitleLabel.leadingAnchor.constraint(equalTo: readerContainer.leadingAnchor, constant: 16),
            readerTitleLabel.trailingAnchor.constraint(equalTo: readerContainer.trailingAnchor, constant: -16),

            readerSpinner.topAnchor.constraint(equalTo: readerTitleLabel.bottomAnchor, constant: 14),
            readerSpinner.leadingAnchor.constraint(equalTo: readerContainer.leadingAnchor, constant: 16),

            readerScroll.topAnchor.constraint(equalTo: readerTitleLabel.bottomAnchor, constant: 12),
            readerScroll.leadingAnchor.constraint(equalTo: readerContainer.leadingAnchor, constant: 16),
            readerScroll.trailingAnchor.constraint(equalTo: readerContainer.trailingAnchor, constant: -16),
            readerScroll.bottomAnchor.constraint(equalTo: readerContainer.bottomAnchor, constant: -16)
        ])

        readerContainer.isHidden = true
        SettingsLayout.fill(listScroll, in: glass.content)
        SettingsLayout.fill(readerContainer, in: glass.content)
    }

    private func clearListContent() {
        for view in listContent.arrangedSubviews {
            listContent.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    private func makeSectionHeading(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title.uppercased())
        label.font = .systemFont(ofSize: 10.5, weight: .semibold)
        label.textColor = ReadableColor.quiet
        return label
    }

    private func makeInfoCard(title: String, meta: String, detail: String) -> NSView {
        let card = TintedCardView(
            cornerRadius: 10,
            fillColor: .labelColor,
            fillAlpha: 0.04,
            borderColor: .labelColor,
            borderAlpha: 0.09
        )

        let titleLabel = NSTextField(wrappingLabelWithString: title)
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .labelColor

        let metaLabel = NSTextField(wrappingLabelWithString: meta)
        metaLabel.font = .systemFont(ofSize: 11)
        metaLabel.textColor = .secondaryLabelColor

        let detailLabel = NSTextField(wrappingLabelWithString: detail)
        detailLabel.font = .systemFont(ofSize: 11.5)
        detailLabel.textColor = .secondaryLabelColor

        let stack = SettingsLayout.stack(spacing: 4)
        SettingsLayout.add(titleLabel, to: stack)
        SettingsLayout.add(metaLabel, to: stack)
        stack.setCustomSpacing(6, after: metaLabel)
        SettingsLayout.add(detailLabel, to: stack)
        SettingsLayout.fill(stack, in: card, insets: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        return card
    }

    private func sourceMetaText(for source: MeetingAskSource) -> String {
        switch source.target {
        case .meeting:
            let dateText = MeetingLibrary.dateText(source.start, now: now(), calendar: .current, locale: .current)
            return dateText.isEmpty ? "[\(source.number)] · Meeting" : "[\(source.number)] · Meeting · \(dateText)"
        case .knowledgeBasePage(let kbName, let relativePath, _):
            return "[\(source.number)] · \(kbName) · \(relativePath)"
        }
    }

    @objc private func sourceCardClicked(_ sender: NSButton) {
        guard let card = sender as? AskSourceCardButton else { return }
        let source = card.source
        _ = openReader(for: source)
        onSelectSource?(source)
    }

    @objc private func backClicked() {
        closeReader()
        onCloseReader?()
    }

    @objc private func openFullClicked() {
        guard let readingSource else { return }
        onOpenFullSource?(readingSource)
    }
}
