import AppKit

/// Identifies each text view in the summary column in vertical document order.
enum SummaryFindSection: Equatable, Hashable, CaseIterable {
    case title
    case executiveSummary
    case body
}

extension NSTextView {
    /// Configures a read-only, non-resizable text view whose frame height is laid out explicitly by its container.
    func configureStaticRichText(accessibilityLabel: String) {
        isEditable = false
        isSelectable = true
        isRichText = true
        drawsBackground = false
        isAutomaticLinkDetectionEnabled = false
        usesFindBar = false
        isIncrementalSearchingEnabled = false
        isVerticallyResizable = false
        isHorizontallyResizable = false
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = false
        setAccessibilityLabel(accessibilityLabel)
    }

    func measuredHeight(forWidth width: CGFloat) -> CGFloat {
        guard let container = textContainer, let layoutManager else { return 0 }
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        return ceil(layoutManager.usedRect(for: container).height)
    }
}

/// The summary reading view of the meeting viewer: scrollable stack of meeting title,
/// optional collapsible Executive Summary card, and rendered summary body, with unified `Cmd+F` find.
@MainActor
final class MeetingSummaryColumnView: NSView {
    /// The longest summary line, for comfortable reading.
    private static let readingWidth: CGFloat = 680

    var titleTextView: NSTextView { titleView }
    var executiveSummaryView: MeetingExecutiveSummaryView { executiveSummary }
    var bodyTextView: NSTextView { bodyView }
    var isFindBarVisible: Bool { scroll.isFindBarVisible }
    let findClient = MultiTextViewFinderClient()

    private let scroll = SummaryScrollView()
    private let document = SummaryDocumentContainerView()
    private let titleView = NSTextView()
    private let executiveSummary = MeetingExecutiveSummaryView()
    private let bodyView = NSTextView()
    private let textFinder = NSTextFinder()
    private var isLayingOutDocument = false

    override init(frame: NSRect) {
        super.init(frame: frame)

        titleView.configureStaticRichText(accessibilityLabel: "Meeting title")
        bodyView.configureStaticRichText(accessibilityLabel: "Summary")

        executiveSummary.isHidden = true
        executiveSummary.onToggle = { [weak self] in
            guard let self else { return }
            self.relayoutDocument()
            if self.scroll.isFindBarVisible {
                self.textFinder.noteClientStringWillChange()
            }
        }

        document.addSubview(titleView)
        document.addSubview(executiveSummary)
        document.addSubview(bodyView)

        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.findBarPosition = .aboveContent
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.onLayout = { [weak self] in
            self?.relayoutDocument()
        }
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        findClient.bind(
            fallbackView: { [weak self] in self ?? NSView() },
            index: { [weak self] in self?.findIndex ?? MultiTextViewFindIndex(sections: []) },
            textView: { [weak self] in self?.textView(for: $0) },
            focused: { [weak self] in self?.focusedSection() },
            visible: { [weak self] in self?.visibleSections() ?? [] },
            prepareReveal: { [weak self] section in
                if section == .executiveSummary { self?.ensureExecutiveSummaryExpanded() }
            },
            scrollToMatch: { [weak self] section, localRange in
                self?.scrollMatchToVisible(section: section, localRange: localRange)
            }
        )
        textFinder.client = findClient
        textFinder.findBarContainer = scroll
        textFinder.isIncrementalSearchingEnabled = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        relayoutDocument()
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        executiveSummary.applyDisplayOptions(options)
    }

    func clear() {
        findClient.clearSelection()
        textFinder.noteClientStringWillChange()
        titleView.string = ""
        executiveSummary.configure(nil, expanded: false)
        executiveSummary.isHidden = true
        bodyView.string = ""
        relayoutDocument()
    }

    func show(title: String, executiveSummary executive: SummaryPage.ExecutiveSummary?,
              body: NSAttributedString, keepingPlace: Bool) {
        let origin = scroll.contentView.bounds.origin
        findClient.clearSelection()
        textFinder.noteClientStringWillChange()
        titleView.textStorage?.setAttributedString(MeetingDocumentRenderer.summaryTitleText(title))
        if let executive {
            let expanded = keepingPlace ? executiveSummary.isExpanded : false
            executiveSummary.configure(executive, expanded: expanded)
            executiveSummary.isHidden = false
        } else {
            executiveSummary.configure(nil, expanded: false)
            executiveSummary.isHidden = true
        }
        bodyView.textStorage?.setAttributedString(body)
        relayoutDocument()
        scroll.contentView.scroll(to: keepingPlace ? origin : NSPoint(x: 0, y: -scroll.contentInsets.top))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func showFind() {
        findClient.resetSelectionFromFocusedView()
        textFinder.performAction(.showFindInterface)
    }

    func hideFindBar() {
        findClient.clearSelection()
        guard scroll.isFindBarVisible else { return }
        textFinder.performAction(.hideFindInterface)
        scroll.isFindBarVisible = false
    }

    func clearSearchHighlight() {
        for textView in [titleView, executiveSummary.expandedTextView, bodyView] {
            let length = (textView.string as NSString).length
            guard length > 0 else { continue }
            textView.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
        }
    }

    @discardableResult
    func highlightFirstMatch(for term: String, snippetText: String? = nil, color: NSColor) -> NSRange? {
        let order = sectionOrder(preferringSnippet: snippetText)
        for section in order {
            guard let textView = textView(for: section),
                  let range = MeetingSearch.firstMatchRange(for: term, in: textView.string) else { continue }
            if section == .executiveSummary {
                ensureExecutiveSummaryExpanded()
            }
            textView.layoutManager?.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: range)
            textView.scrollRangeToVisible(range)
            textView.showFindIndicator(for: range)
            return range
        }
        return nil
    }

    var findIndex: MultiTextViewFindIndex<SummaryFindSection> {
        var sections: [(section: SummaryFindSection, text: String)] = [
            (.title, titleView.string),
        ]
        if !executiveSummary.isHidden {
            sections.append((.executiveSummary, executiveSummary.expandedTextView.string))
        }
        sections.append((.body, bodyView.string))
        return MultiTextViewFindIndex(sections: sections)
    }

    private func textView(for section: SummaryFindSection) -> NSTextView? {
        switch section {
        case .title: return titleView
        case .executiveSummary: return executiveSummary.isHidden ? nil : executiveSummary.expandedTextView
        case .body: return bodyView
        }
    }

    private func focusedSection() -> (section: SummaryFindSection, range: NSRange)? {
        guard let responder = window?.firstResponder as? NSTextView else { return nil }
        for section in SummaryFindSection.allCases {
            if let textView = textView(for: section), textView === responder {
                return (section, textView.selectedRange())
            }
        }
        return nil
    }

    private func visibleSections() -> Set<SummaryFindSection> {
        let visibleRect = scroll.documentVisibleRect
        var result: Set<SummaryFindSection> = []
        if !titleView.string.isEmpty, visibleRect.intersects(titleView.frame) {
            result.insert(.title)
        }
        if !executiveSummary.isHidden, executiveSummary.isExpanded, visibleRect.intersects(executiveSummary.frame) {
            result.insert(.executiveSummary)
        }
        if !bodyView.string.isEmpty, visibleRect.intersects(bodyView.frame) {
            result.insert(.body)
        }
        return result
    }

    private func ensureExecutiveSummaryExpanded() {
        guard !executiveSummary.isHidden, !executiveSummary.isExpanded else { return }
        executiveSummary.setExpanded(true)
        relayoutDocument()
    }

    private func scrollMatchToVisible(section: SummaryFindSection, localRange: NSRange) {
        if section == .executiveSummary {
            ensureExecutiveSummaryExpanded()
        }
        textView(for: section)?.scrollRangeToVisible(localRange)
    }

    private func sectionOrder(preferringSnippet snippetText: String?) -> [SummaryFindSection] {
        let defaultOrder: [SummaryFindSection] = [.executiveSummary, .body, .title]
        guard let snippetText else { return defaultOrder }
        let core = snippetText.trimmingCharacters(in: CharacterSet(charactersIn: "…").union(.whitespacesAndNewlines))
        guard !core.isEmpty else { return defaultOrder }
        for section in SummaryFindSection.allCases {
            guard let textView = textView(for: section),
                  textView.string.range(of: core, options: [.caseInsensitive, .diacriticInsensitive]) != nil else { continue }
            return [section] + defaultOrder.filter { $0 != section }
        }
        return defaultOrder
    }

    private func relayoutDocument() {
        guard !isLayingOutDocument else { return }
        let viewport = scroll.contentSize
        guard viewport.width > 0 else { return }
        isLayingOutDocument = true
        defer { isLayingOutDocument = false }
        let minSide: CGFloat = viewport.width < 460 ? 18 : 26
        let side = max(minSide, floor((viewport.width - Self.readingWidth) / 2))
        let contentWidth = max(1, viewport.width - 2 * side)
        var y: CGFloat = 18

        if !titleView.string.isEmpty {
            let titleHeight = titleView.measuredHeight(forWidth: contentWidth)
            titleView.frame = NSRect(x: side, y: y, width: contentWidth, height: titleHeight)
            y += titleHeight
        } else {
            titleView.frame = .zero
        }

        if !executiveSummary.isHidden {
            y += 12
            let execHeight = executiveSummary.fittingHeight(forWidth: contentWidth)
            executiveSummary.frame = NSRect(x: side, y: y, width: contentWidth, height: execHeight)
            executiveSummary.layoutSubtreeIfNeeded()
            y += execHeight
        } else {
            executiveSummary.frame = .zero
        }

        if !bodyView.string.isEmpty {
            y += executiveSummary.isHidden ? 14 : 16
            let bodyHeight = bodyView.measuredHeight(forWidth: contentWidth)
            bodyView.frame = NSRect(x: side, y: y, width: contentWidth, height: bodyHeight)
            y += bodyHeight
        } else {
            bodyView.frame = .zero
        }

        let visibleHeight = max(0, viewport.height - scroll.contentInsets.top - scroll.contentInsets.bottom)
        let totalHeight = max(visibleHeight, y + 24)
        let targetFrame = NSRect(x: 0, y: 0, width: viewport.width, height: totalHeight)
        if document.frame != targetFrame {
            document.frame = targetFrame
        }
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}

/// Scroll view that notifies its owner when tiling changes its content size (for example,
/// when the find bar opens or closes).
private final class SummaryScrollView: NSScrollView {
    var onLayout: (() -> Void)?

    override func layout() {
        super.layout()
        onLayout?()
    }
}

/// Flipped document container inside `MeetingSummaryColumnView` that stacks the title,
/// expandable executive summary, and notes body.
private final class SummaryDocumentContainerView: NSView {
    override var isFlipped: Bool { true }
}
