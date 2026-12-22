import AppKit

/// What shows in place of a meeting: the text, and the buttons for the next step. The first button
/// is the main one.
@MainActor
struct MeetingViewerMessage {
    var text: String
    var buttons: [(title: String, action: () -> Void)] = []
}

/// Displays one meeting's summary and transcript/notes, switching between a two-card split
/// and a compact 3-tab single card at `compactBreakpoint`.
@MainActor
final class MeetingViewerDetailController: NSViewController {
    enum CompactTab: Int, CaseIterable {
        case summary = 0
        case transcript = 1
        case notes = 2
    }

    static let compactBreakpoint: CGFloat = 700
    private static let margin: CGFloat = 12
    private static let gutter: CGFloat = 12
    private static let highlightColor = NSColor(srgbRed: 0.39, green: 0.56, blue: 1.0, alpha: 0.28)

    private let services: MeetingViewerServices
    private let scheduleHighlightClear: (@escaping @MainActor () -> Void) -> () -> Void
    private(set) var meeting: MeetingFolder?
    /// The last read of `meeting`'s files. Nil until the first read ends.
    private(set) var files: MeetingViewerFiles?
    private(set) var isRecording = false
    /// Fires when the meeting, its files, or its recording state changes.
    var onChange: (() -> Void)?
    private(set) var loadTask: Task<Void, Never>?
    private var emptyMessage: MeetingViewerMessage?
    private var messageActions: [() -> Void] = []
    /// The job state that the page of a failed meeting was written with, or nil for another page.
    private var writtenJobStatus: MeetingJobStatus?
    private var pendingHighlight: MeetingSearchSnippet?
    private(set) var highlightedSource: MeetingSearchSource?
    private(set) var highlightedRange: NSRange?
    private var highlightClearCancel: (() -> Void)?
    private var renderedTranscriptLines: [RenderedTranscript.LineRange] = []

    private(set) var isCompactLayout = false
    private(set) var isInspectorVisible = true
    private(set) var compactTab: CompactTab = .summary

    var pane: MeetingViewerPane { panes.selectedSegment == 1 ? .notes : .transcript }
    var canShowFind: Bool {
        guard case .meeting = content else { return false }
        return focusedFindTarget() != nil
    }
    var summaryTextView: NSTextView { summaryColumn.bodyTextView }
    var summaryTitleTextView: NSTextView { summaryColumn.titleTextView }
    var executiveSummaryView: MeetingExecutiveSummaryView { summaryColumn.executiveSummaryView }
    var summaryFindClient: MultiTextViewFinderClient { summaryColumn.findClient }
    var summaryFindIndex: MultiTextViewFindIndex<SummaryFindSection> { summaryColumn.findIndex }
    var transcriptTextView: NSTextView { transcriptView }
    var embeddedNotesView: MeetingTypedNotesView? { notesView }
    var isSummaryFindBarVisible: Bool { summaryColumn.isFindBarVisible }
    var isTranscriptFindBarVisible: Bool { transcriptScroll.isFindBarVisible }
    var isNotesFindBarVisible: Bool { notesView?.isFindBarVisible == true }
    var isUpdateNotesBarVisible: Bool { !updateNotesBar.isHidden }
    var headerMoreMenu: NSMenu? { headerBar.actions?.moreMenu }
    /// The buttons below the message that shows in place of a meeting.
    private(set) var messageButtons: [NSButton] = []
    let jobStatusBar = MeetingJobStatusBar()
    /// Fires when `keyViews` can be different.
    var onKeyViewsChanged: (() -> Void)?
    /// The controls and the texts in reading order, for Tab. AppKit steps over the hidden ones.
    var keyViews: [NSView] {
        let summary: [NSView] = [summaryTitleTextView, executiveSummaryView.headerButton, executiveSummaryView.expandedTextView,
                                 summaryTextView, failureDetailsButton, failureDetailsTextView]
        let card: [NSView] = isCompactLayout
            ? [compactTabs, updateNotesButton] + summary
            : summary + [panes, updateNotesButton]
        return headerBar.keyViews + messageButtons + card + [transcriptView] + (notesView?.keyViews ?? [])
    }
    var failureDetailsButton: NSButton { summaryColumn.detailsButton }
    var failureDetailsTextView: NSTextView { summaryColumn.detailsTextView }

    let headerBar = MeetingDetailHeaderBar()
    var listToggleButton: MeetingHeaderIconButton { headerBar.listToggleButton }
    var metadataLabel: NSTextField { headerBar.metadataLabel }
    var filedPill: MeetingHeaderFiledPill { headerBar.filedPill }
    var retryButton: MeetingHeaderPillButton { headerBar.retryButton }
    var checkWordsButton: MeetingHeaderPillButton { headerBar.checkWordsButton }
    var sendToKBButton: MeetingHeaderIconButton { headerBar.sendToKBButton }
    var copySummaryButton: MeetingHeaderIconButton { headerBar.copySummaryButton }
    var moreButton: MeetingHeaderIconButton { headerBar.moreButton }
    var inspectorToggleButton: MeetingHeaderIconButton { headerBar.inspectorToggleButton }
    let compactTabs = NSSegmentedControl(labels: ["Summary", "Transcript", "Notes"],
                                         trackingMode: .selectOne, target: nil, action: nil)
    var processingCard: MeetingProcessingCardView { ensureProcessingCard() }
    private var processingCardView: MeetingProcessingCardView?
    private var activeProcessingStep: MeetingProcessingCardView.Step?

    private let background = SettingsBackground()
    private let summaryCard = SettingsGlass(radius: 14)
    private let inspectorCard = SettingsGlass(radius: 14)
    private let summaryContentView = NSView()
    private let inspectorContentView = NSView()
    private let compactHeader = NSView()
    private let wideInspectorHeader = NSView()
    private let summaryColumn = MeetingSummaryColumnView()
    private let transcriptScroll = NSTextView.scrollableTextView()
    private let transcriptView: NSTextView
    private let panes = NSSegmentedControl(labels: ["Transcript", "Notes"], trackingMode: .selectOne,
                                           target: nil, action: nil)
    private let notesHolder = NSView()
    private let notesMessage = NSTextField.makeWrappingLabel(size: 13, color: .secondaryLabelColor)
    private let wholeMessage = NSTextField.makeWrappingLabel(size: 15, color: .secondaryLabelColor)
    private let messageButtonRow = NSStackView()
    private lazy var messageStack = NSStackView(views: [wholeMessage, messageButtonRow])
    private let bodyGuide = NSLayoutGuide()
    private var notesView: MeetingTypedNotesView?
    /// Shown above transcript/notes in wide mode and below the 3-tab bar in compact mode while Update Notes is pending.
    private let updateNotesBar = NSView()
    private lazy var updateNotesButton = NSButton(title: "Update Notes", target: self, action: #selector(updateNotesClicked))
    private var headerState = MeetingDetailHeaderState()
    private var isMeetingsListVisible: (() -> Bool)?
    private var displayOptions: SettingsDisplayOptions?
    private var isInLayoutPass = false

    private var topLayoutConstraints: [NSLayoutConstraint] = []
    private var appliedTopLayout: (header: Bool, jobStatus: Bool)?
    private var appliedLayout: (compact: Bool, inspectorVisible: Bool, showUpdateNotesBar: Bool)?
    private var wideSplitConstraints: [NSLayoutConstraint] = []
    private var fullWidthSummaryConstraints: [NSLayoutConstraint] = []
    private var summaryTopConstraint: NSLayoutConstraint?
    private var inspectorContentConstraints: [NSLayoutConstraint] = []
    private var updateNotesBarConstraints: [NSLayoutConstraint] = []
    private var panesAtInspectorTop: [NSLayoutConstraint] = []
    private var panesBelowUpdateNotesBar: [NSLayoutConstraint] = []

    init(services: MeetingViewerServices,
         scheduleHighlightClear: @escaping (@escaping @MainActor () -> Void) -> () -> Void = MeetingViewerDetailController.afterHighlightDelay) {
        self.services = services
        self.scheduleHighlightClear = scheduleHighlightClear
        transcriptView = transcriptScroll.documentView as! NSTextView
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let root = MeetingDetailCanvasView(frame: .zero)
        root.onSizeChanged = { [weak self] in
            self?.handleCanvasResize()
        }
        view = root
        SettingsLayout.fill(background, in: root)
        let safe = root.safeAreaLayoutGuide

        Self.makeReadOnly(transcriptView, label: "Transcript")
        transcriptView.textContainerInset = NSSize(width: 14, height: 10)
        transcriptScroll.drawsBackground = false
        transcriptScroll.findBarPosition = .aboveContent
        // The glass card already sits below the toolbar and header bar.
        transcriptScroll.automaticallyAdjustsContentInsets = false

        panes.selectedSegment = 0
        panes.target = self
        panes.action = #selector(paneChanged)
        panes.setAccessibilityLabel("Transcript or notes")
        panes.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(490), for: .horizontal)

        compactTabs.selectedSegment = compactTab.rawValue
        compactTabs.target = self
        compactTabs.action = #selector(compactTabChanged)
        compactTabs.setAccessibilityLabel("Meeting sections")
        compactTabs.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(490), for: .horizontal)

        notesMessage.alignment = .center
        notesMessage.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        wholeMessage.alignment = .center
        wholeMessage.preferredMaxLayoutWidth = 440
        wholeMessage.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messageButtonRow.orientation = .horizontal
        messageButtonRow.spacing = 8
        messageStack.orientation = .vertical
        messageStack.alignment = .centerX
        messageStack.spacing = 14
        messageStack.detachesHiddenViews = true
        messageStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messageStack.isHidden = true

        headerBar.onToggleInspector = { [weak self] in self?.toggleInspector() }
        buildUpdateNotesBar()
        buildWideInspectorHeader()
        buildCompactHeader()

        summaryColumn.translatesAutoresizingMaskIntoConstraints = false
        summaryContentView.addSubview(summaryColumn)
        for child in [transcriptScroll, notesHolder, notesMessage] {
            child.translatesAutoresizingMaskIntoConstraints = false
            inspectorContentView.addSubview(child)
        }
        updateNotesBar.translatesAutoresizingMaskIntoConstraints = false
        for child in [compactHeader, summaryContentView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            summaryCard.content.addSubview(child)
        }
        wideInspectorHeader.translatesAutoresizingMaskIntoConstraints = false
        inspectorCard.content.addSubview(wideInspectorHeader)

        for child in [headerBar, jobStatusBar, summaryCard, inspectorCard, messageStack] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        root.addLayoutGuide(bodyGuide)

        let wholeMessageLeading = messageStack.leadingAnchor.constraint(greaterThanOrEqualTo: bodyGuide.leadingAnchor, constant: 24)
        wholeMessageLeading.priority = NSLayoutConstraint.Priority(480)
        let wholeMessageTrailing = messageStack.trailingAnchor.constraint(lessThanOrEqualTo: bodyGuide.trailingAnchor, constant: -24)
        wholeMessageTrailing.priority = NSLayoutConstraint.Priority(480)

        let inspectorProportional = inspectorCard.widthAnchor.constraint(equalTo: bodyGuide.widthAnchor, multiplier: 0.38)
        inspectorProportional.priority = NSLayoutConstraint.Priority(480)
        let inspectorMin = inspectorCard.widthAnchor.constraint(greaterThanOrEqualToConstant: 280)
        inspectorMin.priority = NSLayoutConstraint.Priority(490)
        let inspectorMax = inspectorCard.widthAnchor.constraint(lessThanOrEqualToConstant: 480)

        wideSplitConstraints = [
            summaryCard.trailingAnchor.constraint(equalTo: inspectorCard.leadingAnchor, constant: -Self.gutter),
            inspectorProportional,
            inspectorMin,
            inspectorMax,
        ]
        fullWidthSummaryConstraints = [
            summaryCard.trailingAnchor.constraint(equalTo: bodyGuide.trailingAnchor),
        ]

        var constraints: [NSLayoutConstraint] = [
            bodyGuide.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: Self.margin),
            bodyGuide.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -Self.margin),
            bodyGuide.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Self.margin),

            summaryCard.topAnchor.constraint(equalTo: bodyGuide.topAnchor),
            summaryCard.leadingAnchor.constraint(equalTo: bodyGuide.leadingAnchor),
            summaryCard.bottomAnchor.constraint(equalTo: bodyGuide.bottomAnchor),

            inspectorCard.topAnchor.constraint(equalTo: bodyGuide.topAnchor),
            inspectorCard.trailingAnchor.constraint(equalTo: bodyGuide.trailingAnchor),
            inspectorCard.bottomAnchor.constraint(equalTo: bodyGuide.bottomAnchor),

            compactHeader.topAnchor.constraint(equalTo: summaryCard.content.topAnchor),
            compactHeader.leadingAnchor.constraint(equalTo: summaryCard.content.leadingAnchor),
            compactHeader.trailingAnchor.constraint(equalTo: summaryCard.content.trailingAnchor),

            summaryContentView.leadingAnchor.constraint(equalTo: summaryCard.content.leadingAnchor),
            summaryContentView.trailingAnchor.constraint(equalTo: summaryCard.content.trailingAnchor),
            summaryContentView.bottomAnchor.constraint(equalTo: summaryCard.content.bottomAnchor),

            summaryColumn.topAnchor.constraint(equalTo: summaryContentView.topAnchor),
            summaryColumn.leadingAnchor.constraint(equalTo: summaryContentView.leadingAnchor),
            summaryColumn.trailingAnchor.constraint(equalTo: summaryContentView.trailingAnchor),
            summaryColumn.bottomAnchor.constraint(equalTo: summaryContentView.bottomAnchor),

            wideInspectorHeader.topAnchor.constraint(equalTo: inspectorCard.content.topAnchor),
            wideInspectorHeader.leadingAnchor.constraint(equalTo: inspectorCard.content.leadingAnchor),
            wideInspectorHeader.trailingAnchor.constraint(equalTo: inspectorCard.content.trailingAnchor),

            notesMessage.centerYAnchor.constraint(equalTo: notesHolder.centerYAnchor),
            notesMessage.leadingAnchor.constraint(equalTo: inspectorContentView.leadingAnchor, constant: 24),
            notesMessage.trailingAnchor.constraint(equalTo: inspectorContentView.trailingAnchor, constant: -24),

            messageStack.centerXAnchor.constraint(equalTo: bodyGuide.centerXAnchor),
            messageStack.centerYAnchor.constraint(equalTo: bodyGuide.centerYAnchor),
            messageStack.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
            wholeMessageLeading,
            wholeMessageTrailing,
        ]

        for paneView in [transcriptScroll, notesHolder] {
            constraints += [
                paneView.leadingAnchor.constraint(equalTo: inspectorContentView.leadingAnchor),
                paneView.trailingAnchor.constraint(equalTo: inspectorContentView.trailingAnchor),
                paneView.bottomAnchor.constraint(equalTo: inspectorContentView.bottomAnchor),
            ]
            panesAtInspectorTop.append(paneView.topAnchor.constraint(equalTo: inspectorContentView.topAnchor))
        }

        NSLayoutConstraint.activate(constraints)
        updateTopLayoutConstraints()
        if let displayOptions {
            applyDisplayOptions(displayOptions)
        }
        updateLayout()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        isInLayoutPass = true
        defer { isInLayoutPass = false }
        updateResponsiveLayoutIfNeeded()
    }

    func configureHeader(actions: MeetingDetailHeaderActions?) {
        headerBar.actions = actions
        guard isViewLoaded else { return }
        updateTopLayoutConstraints()
        applyHeaderState()
    }

    func updateHeader(_ state: MeetingDetailHeaderState) {
        headerState = state
        guard isViewLoaded else { return }
        updateTopLayoutConstraints()
        applyHeaderState()
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        background.apply(options)
        summaryCard.apply(options)
        inspectorCard.apply(options)
        summaryColumn.applyDisplayOptions(options)
        headerBar.applyDisplayOptions(options)
        jobStatusBar.applyDisplayOptions(options)
        if let step = activeProcessingStep, let card = processingCardView {
            card.show(step: step, isWaiting: card.isWaiting, reducedMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }
    }

    func toggleInspector() {
        isInspectorVisible.toggle()
        guard isViewLoaded else { return }
        updateLayout()
        view.needsLayout = true
    }

    func selectCompactTab(_ tab: CompactTab) {
        setCompactTab(tab)
        if isViewLoaded {
            switch tab {
            case .summary: break
            case .transcript: panes.selectedSegment = 0
            case .notes: panes.selectedSegment = 1
            }
            updateLayout()
            if tab == .notes { focusNotes() }
        }
    }

    /// Shows `meeting` and reads its files. The task ends when the files are on screen.
    @discardableResult
    func show(_ meeting: MeetingFolder,
              pane: MeetingViewerPane,
              highlight: MeetingSearchSnippet? = nil,
              preserveCompactTab: Bool = false) -> Task<Void, Never>? {
        loadViewIfNeeded()
        updateResponsiveLayoutIfNeeded()
        clearHighlights()
        if meeting != self.meeting {
            leave()
            self.meeting = meeting
            summaryColumn.clear()
            transcriptView.string = ""
        }
        pendingHighlight = highlight
        panes.selectedSegment = pane == .notes ? 1 : 0
        if let source = highlight?.source {
            switch source {
            case .summary:
                setCompactTab(.summary)
            case .transcript:
                setCompactTab(.transcript)
                isInspectorVisible = true
            case .notes:
                setCompactTab(.notes)
                isInspectorVisible = true
            }
        } else if !preserveCompactTab {
            if pane == .notes {
                setCompactTab(.notes)
                isInspectorVisible = true
            } else {
                setCompactTab(.summary)
            }
        }
        return reload()
    }

    /// Stops showing the meeting, so the notes can go back to their owner.
    func leave() {
        clearHighlights()
        hideFindBars()
        pendingHighlight = nil
        renderedTranscriptLines = []
        guard let meeting else { return }
        loadTask?.cancel()
        loadTask = nil
        notesView?.onTimestampClick = nil
        notesView?.onRowsChanged = nil
        notesView?.removeFromSuperview()
        notesView = nil
        self.meeting = nil
        files = nil
        isRecording = false
        emptyMessage = nil
        updateLayout()
        services.leftNotes(meeting)
    }

    /// Shows no meeting: only `message` in the middle, or nothing while it is nil.
    func showNothing(message: MeetingViewerMessage?) {
        loadViewIfNeeded()
        leave()
        emptyMessage = message
        updateLayout()
        onChange?()
    }

    /// Reads the meeting's files again, and asks for its notes when the Notes pane is selected.
    @discardableResult
    func reload() -> Task<Void, Never>? {
        guard let meeting else { return nil }
        isRecording = services.recordingMeeting() == meeting
        updateLayout()
        onChange?()
        loadTask?.cancel()
        let knownWords = services.knownWords()
        let task = Task { [weak self] in
            let files = await MeetingViewerFiles.read(meeting, knownWords: knownWords)
            // The cancel and this check both run on the main actor, so only the latest read gets here.
            guard let self, !Task.isCancelled else { return }
            apply(files)
        }
        loadTask = task
        return task
    }

    func focusNotes() {
        if isCompactLayout {
            if compactTab != .notes {
                selectCompactTab(.notes)
                return
            }
        } else if !isInspectorVisible {
            isInspectorVisible = true
            updateLayout()
        }
        notesView?.focus()
    }

    func showFind() {
        guard canShowFind, let target = focusedFindTarget() else { return }
        hideFindBars(except: target)
        switch target {
        case .summary: summaryColumn.showFind()
        case .transcript: showFindBar(in: transcriptView)
        case .notes: notesView?.showFind()
        }
    }

    func jumpToTranscript(at timestamp: TimeInterval) {
        guard case .meeting = content else { return }
        clearHighlights()
        var layoutChanged = false
        if isCompactLayout {
            if compactTab != .transcript {
                setCompactTab(.transcript)
                layoutChanged = true
            }
            if pane != .transcript {
                panes.selectedSegment = 0
                layoutChanged = true
            }
        } else {
            if !isInspectorVisible {
                isInspectorVisible = true
                layoutChanged = true
            }
            if pane != .transcript {
                panes.selectedSegment = 0
                layoutChanged = true
            }
        }
        if layoutChanged {
            updateLayout()
        }
        view.layoutSubtreeIfNeeded()
        view.window?.makeFirstResponder(transcriptView)
        guard let range = RenderedTranscript.lineRange(atOrBefore: timestamp, in: renderedTranscriptLines) else { return }
        highlight(range, source: .transcript, in: transcriptView)
        highlightClearCancel = scheduleHighlightClear { [weak self] in
            self?.clearHighlights()
        }
    }

    private enum FindTarget: CaseIterable {
        case summary
        case transcript
        case notes
    }

    private func visibleInspectorFindTarget() -> FindTarget? {
        switch pane {
        case .transcript: return .transcript
        case .notes: return notesView != nil ? .notes : nil
        }
    }

    private func focusedFindTarget() -> FindTarget? {
        guard case .meeting = content else { return nil }
        if isCompactLayout {
            switch compactTab {
            case .summary: return summaryColumn.isHidden ? nil : .summary
            case .transcript: return .transcript
            case .notes: return notesView != nil ? .notes : nil
            }
        }
        let summaryAvailable = !summaryColumn.isHidden
        guard isInspectorVisible else {
            return summaryAvailable ? .summary : nil
        }
        if let responder = view.window?.firstResponder as? NSView {
            if !transcriptScroll.isHidden, responder === transcriptView || responder.isDescendant(of: transcriptScroll) {
                return .transcript
            }
            if !notesHolder.isHidden, notesView != nil, responder.isDescendant(of: notesHolder) {
                return .notes
            }
            if summaryAvailable, responder.isDescendant(of: summaryColumn) {
                return .summary
            }
            if responder.isDescendant(of: inspectorCard), let target = visibleInspectorFindTarget() {
                return target
            }
        }
        return summaryAvailable ? .summary : visibleInspectorFindTarget()
    }

    private func showFindBar(in textView: NSTextView) {
        view.window?.makeFirstResponder(textView)
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        textView.performFindPanelAction(item)
    }

    private func hideFindBar(for target: FindTarget) {
        switch target {
        case .summary: summaryColumn.hideFindBar()
        case .transcript: hideFindBar(in: transcriptView, scroll: transcriptScroll)
        case .notes: notesView?.hideFindBar()
        }
    }

    private func hideFindBar(in textView: NSTextView, scroll: NSScrollView) {
        guard scroll.isFindBarVisible else { return }
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.hideFindInterface.rawValue
        textView.performFindPanelAction(item)
        scroll.isFindBarVisible = false
    }

    func hideFindBars() {
        hideFindBars(except: nil)
    }

    private func hideFindBars(except kept: FindTarget?) {
        for target in FindTarget.allCases where target != kept {
            hideFindBar(for: target)
        }
    }

    private func apply(_ new: MeetingViewerFiles) {
        let old = files
        files = new
        let jobStatus: MeetingJobStatus? = if case .failed = new.stage { meeting.flatMap(services.jobStatus) } else { nil }
        if old?.summary != new.summary || old?.stage != new.stage || old?.title != new.title || old?.failure != new.failure
            || old?.actionItemOverrides != new.actionItemOverrides || jobStatus != writtenJobStatus {
            writtenJobStatus = jobStatus
            applySummaryContent(new, keepingPlace: old != nil)
        }
        if old?.transcript != new.transcript || old?.stage != new.stage {
            let rendered = renderedTranscript(new)
            renderedTranscriptLines = rendered.lines
            setText(rendered.text, in: transcriptScroll, keepingPlace: old != nil)
        }
        updateLayout()
        applyPendingHighlightIfReady()
        onChange?()
    }

    private func clearHighlights() {
        highlightClearCancel?()
        highlightClearCancel = nil
        summaryColumn.clearSearchHighlight()
        let length = (transcriptView.string as NSString).length
        if length > 0 {
            transcriptView.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
        }
        notesView?.clearSearchHighlight()
        highlightedSource = nil
        highlightedRange = nil
    }

    private func applyPendingHighlightIfReady() {
        guard let highlight = pendingHighlight else { return }
        pendingHighlight = nil
        guard case .meeting = content else { return }
        switch highlight.source {
        case .summary:
            if let range = summaryColumn.highlightFirstMatch(for: highlight.matchTerm,
                                                             snippetText: highlight.text,
                                                             color: Self.highlightColor) {
                highlightedSource = .summary
                highlightedRange = range
            }
        case .transcript:
            guard pane == .transcript else { return }
            applyTextHighlight(highlight.matchTerm, source: .transcript, in: transcriptView)
        case .notes:
            guard pane == .notes, let notesView else { return }
            if let range = notesView.highlightFirstMatch(for: highlight.matchTerm) {
                highlightedSource = .notes
                highlightedRange = range
            }
        }
    }

    private func applyTextHighlight(_ term: String, source: MeetingSearchSource, in textView: NSTextView) {
        guard let range = MeetingSearch.firstMatchRange(for: term, in: textView.string) else { return }
        highlight(range, source: source, in: textView)
    }

    private func highlight(_ range: NSRange, source: MeetingSearchSource, in textView: NSTextView) {
        textView.layoutManager?.addTemporaryAttribute(.backgroundColor, value: Self.highlightColor, forCharacterRange: range)
        textView.scrollRangeToVisible(range)
        textView.showFindIndicator(for: range)
        highlightedSource = source
        highlightedRange = range
    }

    private func applySummaryContent(_ files: MeetingViewerFiles, keepingPlace: Bool) {
        let rendered = summaryContent(files)
        summaryColumn.show(title: rendered.title,
                           executiveSummary: rendered.executiveSummary,
                           body: rendered.body,
                           details: rendered.details,
                           keepingPlace: keepingPlace)
    }

    private typealias SummaryContent = (title: String, executiveSummary: SummaryPage.ExecutiveSummary?,
                                        body: NSAttributedString, details: NSAttributedString?)

    /// The plain words come first. The text of `error.md` can be raw tool output, so it is only in the details.
    private func failureContent(_ files: MeetingViewerFiles, step: MeetingStep) -> SummaryContent {
        let appName = Bundle.main.appName
        var sentences: [String]
        if case .failed(let text) = writtenJobStatus {
            sentences = [text]
        } else {
            switch step {
            case .transcribe:
                sentences = ["\(appName) could not turn the recording into text. The recording is safe. To try again, click Retry."]
            case .summarize:
                sentences = ["\(appName) could not write the summary. The transcript is ready. To try again, click Retry."]
            }
        }
        var details: NSAttributedString?
        switch files.failure {
        case .page(let reason, _): details = MeetingDocumentRenderer.failureDetails(reason)
        case .unreadable(let why): sentences.append("\(appName) could not read the reason. \(why)")
        case .missing: sentences.append("\(appName) could not read the reason.")
        }
        return (files.title, nil, MeetingDocumentRenderer.failureBody(heading: step.failureHeading, sentences: sentences), details)
    }

    private func summaryContent(_ files: MeetingViewerFiles) -> SummaryContent {
        let appName = Bundle.main.appName
        if case .failed(let step) = files.stage { return failureContent(files, step: step) }
        switch files.summary {
        case .page(let page, _):
            let split = page.splitExecutiveSummary()
            let blocks = MeetingActionItems.applyingOverrides(files.actionItemOverrides, to: split.bodyBlocks)
            return (page.title ?? files.title, split.executiveSummary, MeetingDocumentRenderer.summaryBody(blocks), nil)
        case .unreadable(let reason):
            return (files.title, nil, MeetingDocumentRenderer.summaryMessageBody("\(appName) could not read summary.md. \(reason)"), nil)
        case .missing:
            return (files.title, nil, MeetingDocumentRenderer.summaryMessageBody("The summary is not ready yet."), nil)
        }
    }

    private func renderedTranscript(_ files: MeetingViewerFiles) -> RenderedTranscript {
        switch files.transcript {
        case .page(let page, _):
            return MeetingDocumentRenderer.renderedTranscript(page)
        case .unreadable(let reason):
            return RenderedTranscript(text: MeetingDocumentRenderer.message("\(Bundle.main.appName) could not read transcript.md. \(reason)"), lines: [])
        case .missing:
            let text = MeetingDocumentRenderer.message(files.stage == .done ? "This meeting has no transcript."
                                                                            : "The transcript is not ready yet.")
            return RenderedTranscript(text: text, lines: [])
        }
    }

    /// A new read of the same meeting keeps the scroll position. Another meeting starts at the top.
    private func setText(_ text: NSAttributedString, in scroll: NSScrollView, keepingPlace: Bool) {
        let origin = scroll.contentView.bounds.origin
        (scroll.documentView as? NSTextView)?.textStorage?.setAttributedString(text)
        scroll.contentView.scroll(to: keepingPlace ? origin : NSPoint(x: 0, y: -scroll.contentInsets.top))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private enum Content {
        case nothing(message: MeetingViewerMessage?)
        case recording
        case folderMissing
        case meeting(MeetingFolder)
    }

    private var content: Content {
        guard let meeting else { return .nothing(message: emptyMessage) }
        if isRecording { return .recording }
        if files?.folderExists == false { return .folderMissing }
        return .meeting(meeting)
    }

    private var shouldShowHeaderBar: Bool {
        headerBar.actions != nil || headerBar.onToggleList != nil || !headerState.metadataText.isEmpty || !headerState.filedInNames.isEmpty
    }

    func configureListToggle(isVisible: @escaping () -> Bool, onToggle: @escaping () -> Void) {
        isMeetingsListVisible = isVisible
        headerBar.onToggleList = onToggle
        refreshHeaderBar()
    }

    func refreshHeaderBar() {
        applyHeaderState()
    }

    private func buildUpdateNotesBar() {
        let updateNotesNote = NSTextField.makeWrappingLabel(size: 12, color: .secondaryLabelColor)
        updateNotesNote.stringValue =
            "The known-words list learned words from this meeting. Update Notes applies them to the transcript."
        updateNotesNote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        updateNotesButton.keyEquivalent = ""
        updateNotesButton.toolTip = "Makes the transcript and the summary again with the known words. It replaces changes that you made to the transcript by hand."
        let updateNotesEdge = MeetingPanelFill(color: .separatorColor, rounded: .none)
        for child in [updateNotesNote, updateNotesButton, updateNotesEdge] {
            child.translatesAutoresizingMaskIntoConstraints = false
            updateNotesBar.addSubview(child)
        }
        NSLayoutConstraint.activate([
            updateNotesNote.topAnchor.constraint(equalTo: updateNotesBar.topAnchor, constant: 10),
            updateNotesNote.leadingAnchor.constraint(equalTo: updateNotesBar.leadingAnchor, constant: 14),
            updateNotesNote.trailingAnchor.constraint(equalTo: updateNotesBar.trailingAnchor, constant: -14),
            updateNotesButton.topAnchor.constraint(equalTo: updateNotesNote.bottomAnchor, constant: 6),
            updateNotesButton.leadingAnchor.constraint(equalTo: updateNotesNote.leadingAnchor),
            updateNotesEdge.topAnchor.constraint(equalTo: updateNotesButton.bottomAnchor, constant: 10),
            updateNotesEdge.leadingAnchor.constraint(equalTo: updateNotesBar.leadingAnchor),
            updateNotesEdge.trailingAnchor.constraint(equalTo: updateNotesBar.trailingAnchor),
            updateNotesEdge.bottomAnchor.constraint(equalTo: updateNotesBar.bottomAnchor),
            updateNotesEdge.heightAnchor.constraint(equalToConstant: 0.5),
        ])
    }

    private func buildWideInspectorHeader() {
        let edge = MeetingPanelFill(color: .separatorColor, rounded: .none)
        for child in [panes, edge] {
            child.translatesAutoresizingMaskIntoConstraints = false
            wideInspectorHeader.addSubview(child)
        }
        NSLayoutConstraint.activate([
            panes.topAnchor.constraint(equalTo: wideInspectorHeader.topAnchor, constant: 10),
            panes.centerXAnchor.constraint(equalTo: wideInspectorHeader.centerXAnchor),
            panes.leadingAnchor.constraint(greaterThanOrEqualTo: wideInspectorHeader.leadingAnchor, constant: 10),
            panes.trailingAnchor.constraint(lessThanOrEqualTo: wideInspectorHeader.trailingAnchor, constant: -10),
            edge.topAnchor.constraint(equalTo: panes.bottomAnchor, constant: 10),
            edge.leadingAnchor.constraint(equalTo: wideInspectorHeader.leadingAnchor),
            edge.trailingAnchor.constraint(equalTo: wideInspectorHeader.trailingAnchor),
            edge.bottomAnchor.constraint(equalTo: wideInspectorHeader.bottomAnchor),
            edge.heightAnchor.constraint(equalToConstant: 0.5),
        ])
    }

    private func buildCompactHeader() {
        let edge = MeetingPanelFill(color: .separatorColor, rounded: .none)
        for child in [compactTabs, edge] {
            child.translatesAutoresizingMaskIntoConstraints = false
            compactHeader.addSubview(child)
        }
        NSLayoutConstraint.activate([
            compactTabs.topAnchor.constraint(equalTo: compactHeader.topAnchor, constant: 10),
            compactTabs.centerXAnchor.constraint(equalTo: compactHeader.centerXAnchor),
            compactTabs.leadingAnchor.constraint(greaterThanOrEqualTo: compactHeader.leadingAnchor, constant: 10),
            compactTabs.trailingAnchor.constraint(lessThanOrEqualTo: compactHeader.trailingAnchor, constant: -10),
            edge.topAnchor.constraint(equalTo: compactTabs.bottomAnchor, constant: 10),
            edge.leadingAnchor.constraint(equalTo: compactHeader.leadingAnchor),
            edge.trailingAnchor.constraint(equalTo: compactHeader.trailingAnchor),
            edge.bottomAnchor.constraint(equalTo: compactHeader.bottomAnchor),
            edge.heightAnchor.constraint(equalToConstant: 0.5),
        ])
    }

    private func updateTopLayoutConstraints() {
        guard isViewLoaded else { return }
        let showHeader = shouldShowHeaderBar
        let showJobStatus = !jobStatusBar.isHidden
        if let appliedTopLayout, appliedTopLayout == (showHeader, showJobStatus) {
            return
        }
        appliedTopLayout = (showHeader, showJobStatus)
        NSLayoutConstraint.deactivate(topLayoutConstraints)
        topLayoutConstraints = []
        let safe = view.safeAreaLayoutGuide
        headerBar.isHidden = !showHeader

        var top: (anchor: NSLayoutYAxisAnchor, gap: CGFloat) = (safe.topAnchor, Self.margin)
        if showHeader {
            topLayoutConstraints += [
                headerBar.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
                headerBar.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: Self.margin),
                headerBar.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -Self.margin),
            ]
            top = (headerBar.bottomAnchor, 8)
        }
        if showJobStatus {
            topLayoutConstraints += [
                jobStatusBar.topAnchor.constraint(equalTo: top.anchor, constant: top.gap),
                jobStatusBar.leadingAnchor.constraint(equalTo: bodyGuide.leadingAnchor),
                jobStatusBar.trailingAnchor.constraint(equalTo: bodyGuide.trailingAnchor),
            ]
            top = (jobStatusBar.bottomAnchor, 8)
        }
        topLayoutConstraints.append(bodyGuide.topAnchor.constraint(equalTo: top.anchor, constant: top.gap))
        NSLayoutConstraint.activate(topLayoutConstraints)
    }

    private func setCompactTab(_ tab: CompactTab) {
        compactTab = tab
        if isViewLoaded {
            compactTabs.selectedSegment = tab.rawValue
        }
    }

    private func handleCanvasResize() {
        isInLayoutPass = true
        defer { isInLayoutPass = false }
        updateResponsiveLayoutIfNeeded()
    }

    private func updateResponsiveLayoutIfNeeded() {
        let width = view.bounds.width
        guard width > 0 else { return }
        let compact = width < Self.compactBreakpoint
        guard compact != isCompactLayout else { return }

        let window = view.window
        let inspectorResponder = focusedInspectorResponder(in: window)

        if compact {
            if isInspectorVisible && (inspectorResponder != nil || pane == .notes) {
                setCompactTab(pane == .notes ? .notes : .transcript)
            } else {
                setCompactTab(.summary)
            }
        } else {
            switch compactTab {
            case .summary:
                break
            case .transcript:
                panes.selectedSegment = 0
                isInspectorVisible = true
            case .notes:
                panes.selectedSegment = 1
                isInspectorVisible = true
            }
        }

        isCompactLayout = compact
        updateLayout()

        if let inspectorResponder, !inspectorResponder.isHiddenOrHasHiddenAncestor {
            window?.makeFirstResponder(inspectorResponder)
        }
    }

    private func focusedInspectorResponder(in window: NSWindow?) -> NSView? {
        guard let responder = window?.firstResponder as? NSView else { return nil }
        guard responder === inspectorContentView || responder.isDescendant(of: inspectorContentView) else { return nil }
        return responder
    }

    private func applyLayout(showUpdateNotesBar: Bool) {
        guard isViewLoaded else { return }
        if let applied = appliedLayout,
           applied.compact == isCompactLayout,
           applied.inspectorVisible == isInspectorVisible,
           applied.showUpdateNotesBar == showUpdateNotesBar {
            return
        }
        appliedLayout = (isCompactLayout, isInspectorVisible, showUpdateNotesBar)

        NSLayoutConstraint.deactivate(wideSplitConstraints)
        NSLayoutConstraint.deactivate(fullWidthSummaryConstraints)
        NSLayoutConstraint.deactivate(panesAtInspectorTop)
        NSLayoutConstraint.deactivate(panesBelowUpdateNotesBar)
        panesBelowUpdateNotesBar = []
        NSLayoutConstraint.deactivate(updateNotesBarConstraints)
        updateNotesBarConstraints = []
        NSLayoutConstraint.deactivate(inspectorContentConstraints)
        inspectorContentConstraints = []
        summaryTopConstraint?.isActive = false
        summaryTopConstraint = nil

        updateNotesBar.isHidden = !showUpdateNotesBar

        if isCompactLayout {
            compactHeader.isHidden = false
            NSLayoutConstraint.activate(fullWidthSummaryConstraints)

            reparent(updateNotesBar, into: summaryCard.content)
            updateNotesBarConstraints = [
                updateNotesBar.topAnchor.constraint(equalTo: compactHeader.bottomAnchor),
                updateNotesBar.leadingAnchor.constraint(equalTo: summaryCard.content.leadingAnchor),
                updateNotesBar.trailingAnchor.constraint(equalTo: summaryCard.content.trailingAnchor),
            ]
            NSLayoutConstraint.activate(updateNotesBarConstraints)

            let bodyTop = showUpdateNotesBar ? updateNotesBar.bottomAnchor : compactHeader.bottomAnchor
            summaryTopConstraint = summaryContentView.topAnchor.constraint(equalTo: bodyTop)
            summaryTopConstraint?.isActive = true

            mountInspectorContent(in: summaryCard.content, below: bodyTop)
            NSLayoutConstraint.activate(panesAtInspectorTop)
        } else {
            compactHeader.isHidden = true
            summaryTopConstraint = summaryContentView.topAnchor.constraint(equalTo: summaryCard.content.topAnchor)
            summaryTopConstraint?.isActive = true
            NSLayoutConstraint.activate(isInspectorVisible ? wideSplitConstraints : fullWidthSummaryConstraints)

            mountInspectorContent(in: inspectorCard.content, below: wideInspectorHeader.bottomAnchor)
            reparent(updateNotesBar, into: inspectorContentView)
            updateNotesBarConstraints = [
                updateNotesBar.topAnchor.constraint(equalTo: inspectorContentView.topAnchor),
                updateNotesBar.leadingAnchor.constraint(equalTo: inspectorContentView.leadingAnchor),
                updateNotesBar.trailingAnchor.constraint(equalTo: inspectorContentView.trailingAnchor),
            ]
            NSLayoutConstraint.activate(updateNotesBarConstraints)

            panesBelowUpdateNotesBar = [transcriptScroll, notesHolder].map {
                $0.topAnchor.constraint(equalTo: updateNotesBar.bottomAnchor)
            }
            NSLayoutConstraint.activate(showUpdateNotesBar ? panesBelowUpdateNotesBar : panesAtInspectorTop)
        }
    }

    private func reparent(_ child: NSView, into container: NSView) {
        guard child.superview !== container else { return }
        child.removeFromSuperview()
        child.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(child)
    }

    private func mountInspectorContent(in container: NSView, below topAnchor: NSLayoutYAxisAnchor) {
        if inspectorContentView.superview !== container {
            let window = view.window
            let previousResponder = focusedInspectorResponder(in: window)
            inspectorContentView.removeFromSuperview()
            inspectorContentView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(inspectorContentView)
            if let previousResponder, !previousResponder.isHiddenOrHasHiddenAncestor {
                window?.makeFirstResponder(previousResponder)
            }
        }
        inspectorContentConstraints = [
            inspectorContentView.topAnchor.constraint(equalTo: topAnchor),
            inspectorContentView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            inspectorContentView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            inspectorContentView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ]
        NSLayoutConstraint.activate(inspectorContentConstraints)
    }

    private func applyHeaderState() {
        guard isViewLoaded else { return }
        let isShowingMeeting: Bool
        if case .meeting = content {
            isShowingMeeting = true
        } else {
            isShowingMeeting = false
        }
        headerBar.update(headerState,
                         isCompactLayout: isCompactLayout,
                         isShowingMeeting: isShowingMeeting,
                         isInspectorVisible: isInspectorVisible,
                         isListVisible: isMeetingsListVisible?())
    }

    private func updateLayout() {
        let shown: MeetingFolder?
        let message: MeetingViewerMessage?
        switch content {
        case .nothing(let empty):
            (shown, message) = (nil, empty)
        case .recording:
            (shown, message) = (nil, MeetingViewerMessage(
                text: "This meeting is recording now. Its notes are in the floating meeting panel.",
                buttons: [("Show Meeting Controls", services.showMeetingControls)]))
        case .folderMissing:
            (shown, message) = (nil, MeetingViewerMessage(
                text: "\(Bundle.main.appName) cannot find this meeting. Its folder was moved or deleted, or it cannot be read."))
        case .meeting(let meeting):
            (shown, message) = (meeting, nil)
        }
        showMessage(message)

        let jobStatus = shown.flatMap(services.jobStatus)
        let jobFailed = if case .failed = jobStatus { true } else { false }
        let processingStep: MeetingProcessingCardView.Step?
        if shown != nil, files?.summary == .missing, !jobFailed {
            switch files?.stage {
            case .pending(.transcribe): processingStep = .transcribing
            case .pending(.summarize): processingStep = .summarizing
            default: processingStep = nil
            }
        } else {
            processingStep = nil
        }
        activeProcessingStep = processingStep

        // The progress card and the page of a failed meeting already say it.
        let pageFailed = if case .failed = files?.stage { true } else { false }
        jobStatusBar.show(files == nil || processingStep != nil || (pageFailed && jobFailed) ? nil : jobStatus)
        updateTopLayoutConstraints()

        let needsUpdateNotes = shown.map { files?.needsUpdateNotes == true && !services.hasJob($0) } ?? false
        applyLayout(showUpdateNotesBar: needsUpdateNotes)

        summaryCard.isHidden = shown == nil
        inspectorCard.isHidden = shown == nil || isCompactLayout || !isInspectorVisible

        let showingSummary = shown != nil && (!isCompactLayout || compactTab == .summary)
        let showingInspectorContent = shown != nil && (isCompactLayout ? (compactTab != .summary) : isInspectorVisible)
        let showingNotes = showingInspectorContent && (isCompactLayout ? compactTab == .notes : pane == .notes)
        let showingTranscript = showingInspectorContent && !showingNotes

        summaryContentView.isHidden = !showingSummary
        if let processingStep {
            let card = ensureProcessingCard()
            card.show(step: processingStep,
                      isWaiting: jobStatus == .waiting,
                      reducedMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            card.isHidden = !showingSummary
            summaryColumn.isHidden = true
        } else {
            processingCardView?.isHidden = true
            summaryColumn.isHidden = !showingSummary
        }

        inspectorContentView.isHidden = !showingInspectorContent
        transcriptScroll.isHidden = !showingTranscript
        notesHolder.isHidden = !showingNotes

        if shown == nil {
            hideFindBars()
        } else {
            if !showingSummary { hideFindBar(for: .summary) }
            if !showingTranscript { hideFindBar(for: .transcript) }
            if !showingNotes { hideFindBar(for: .notes) }
        }

        if showingNotes, let shown {
            requestNotesView(for: shown)
            notesMessage.isHidden = notesView != nil
        } else {
            notesMessage.isHidden = true
        }

        applyHeaderState()
        onKeyViewsChanged?()
    }

    /// Keeps the buttons while their titles stay the same, so that a refresh does not take the keyboard focus.
    private func showMessage(_ message: MeetingViewerMessage?) {
        messageStack.isHidden = message == nil
        wholeMessage.stringValue = message?.text ?? ""
        let buttons = message?.buttons ?? []
        messageActions = buttons.map(\.action)
        guard messageButtons.map(\.title) != buttons.map(\.title) else { return }
        for button in messageButtons { button.removeFromSuperview() }
        messageButtons = buttons.enumerated().map { index, item in
            let button = NSButton(title: item.title, target: self, action: #selector(messageButtonClicked(_:)))
            button.bezelStyle = .rounded
            button.keyEquivalent = ""
            button.tag = index
            if index == 0 {
                button.bezelColor = .controlAccentColor
                button.tintProminence = .primary
            }
            button.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(490), for: .horizontal)
            messageButtonRow.addArrangedSubview(button)
            return button
        }
        messageButtonRow.isHidden = messageButtons.isEmpty
    }

    @objc private func messageButtonClicked(_ sender: NSButton) {
        guard messageActions.indices.contains(sender.tag) else { return }
        messageActions[sender.tag]()
    }

    private func ensureProcessingCard() -> MeetingProcessingCardView {
        if let processingCardView { return processingCardView }
        loadViewIfNeeded()
        let card = MeetingProcessingCardView()
        card.isHidden = true
        card.translatesAutoresizingMaskIntoConstraints = false
        summaryContentView.addSubview(card)
        let leading = card.leadingAnchor.constraint(greaterThanOrEqualTo: summaryContentView.leadingAnchor, constant: 16)
        leading.priority = NSLayoutConstraint.Priority(480)
        let trailing = card.trailingAnchor.constraint(lessThanOrEqualTo: summaryContentView.trailingAnchor, constant: -16)
        trailing.priority = NSLayoutConstraint.Priority(480)
        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: summaryContentView.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: summaryContentView.centerYAnchor),
            leading,
            trailing,
        ])
        processingCardView = card
        return card
    }

    /// Call only while the Notes pane shows, because a notes session locks the notes of its meeting.
    private func requestNotesView(for meeting: MeetingFolder) {
        guard notesView == nil else { return }
        do {
            if let view = try services.notesView(meeting) {
                embed(view)
            } else {
                notesMessage.stringValue = "The notes of this meeting are open in the floating meeting panel."
            }
        } catch {
            notesMessage.stringValue = error.localizedDescription
        }
    }

    /// Frames, not constraints, because the meeting panel also lays this view out by frame.
    private func embed(_ view: MeetingTypedNotesView) {
        notesView = view
        view.onTimestampClick = { [weak self] position in
            self?.jumpToTranscript(at: position)
        }
        view.onRowsChanged = { [weak self] in self?.onKeyViewsChanged?() }
        if notesHolder.bounds.isEmpty, !isInLayoutPass, self.view.bounds.width > 0 {
            self.view.layoutSubtreeIfNeeded()
        }
        view.translatesAutoresizingMaskIntoConstraints = true
        view.autoresizingMask = [.width, .height]
        view.frame = notesHolder.bounds
        view.isHidden = false
        notesHolder.addSubview(view)
    }

    @objc private func updateNotesClicked() {
        if let meeting { services.updateNotes(meeting) }
    }

    @objc private func paneChanged() {
        if compactTab != .summary {
            setCompactTab(pane == .notes ? .notes : .transcript)
        }
        updateLayout()
        if pane == .notes { focusNotes() }
    }

    @objc private func compactTabChanged() {
        guard let tab = CompactTab(rawValue: compactTabs.selectedSegment) else { return }
        selectCompactTab(tab)
    }

    private static func makeReadOnly(_ text: NSTextView, label: String) {
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = true
        text.drawsBackground = false
        text.isAutomaticLinkDetectionEnabled = false
        text.usesFindBar = true
        text.isIncrementalSearchingEnabled = true
        text.setAccessibilityLabel(label)
    }

    nonisolated private static func afterHighlightDelay(_ action: @escaping @MainActor () -> Void) -> () -> Void {
        let timer = Timer(timeInterval: 1.5, repeats: false) { _ in MainActor.assumeIsolated { action() } }
        RunLoop.main.add(timer, forMode: .common)
        return { timer.invalidate() }
    }
}

@MainActor
private final class MeetingDetailCanvasView: NSView {
    var onSizeChanged: (() -> Void)?

    override func setFrameSize(_ newSize: NSSize) {
        let previousWidth = frame.width
        super.setFrameSize(newSize)
        if newSize.width != previousWidth {
            onSizeChanged?()
        }
    }
}
