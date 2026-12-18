import AppKit

enum MeetingViewerPane: Equatable {
    case transcript
    case notes
}

/// What the viewer reads from a meeting folder. The stage comes from the files at each read.
struct MeetingViewerFiles: Equatable {
    enum Document<Page: Equatable>: Equatable {
        case page(Page, markdown: String)
        case missing
        case unreadable(String)

        var markdown: String? {
            guard case .page(_, let markdown) = self else { return nil }
            return markdown
        }
    }

    var folderExists: Bool
    var stage: MeetingStage?
    var title: String
    var summary: Document<SummaryPage>
    var transcript: Document<TranscriptPage>
    /// `error.md`, read only while the stage is failed. Missing at any other stage.
    var failure: Document<FailureReason>
    var needsUpdateNotes: Bool
    var actionItemOverrides: [String: Bool] = [:]

    @concurrent
    static func read(_ meeting: MeetingFolder, knownWords: KnownWordsList) async -> MeetingViewerFiles {
        var isFolder: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: meeting.url.path, isDirectory: &isFolder) && isFolder.boolValue
        let stage = meeting.stage()
        var failure = Document<FailureReason>.missing
        if case .failed = stage { failure = document(.failure, of: meeting, parse: FailureReason.init(markdown:)) }
        return MeetingViewerFiles(folderExists: exists, stage: stage, title: meeting.title,
                                  summary: document(.summary, of: meeting, parse: SummaryPage.init(markdown:)),
                                  transcript: document(.transcript, of: meeting, parse: TranscriptPage.init(markdown:)),
                                  failure: failure,
                                  needsUpdateNotes: meeting.needsUpdateNotes(knownWords: knownWords),
                                  actionItemOverrides: MeetingActionItemStateStore.readOverrides(for: meeting))
    }

    private static func document<Page>(_ document: MeetingDocument, of meeting: MeetingFolder,
                                       parse: (String) -> Page) -> Document<Page> {
        do {
            let markdown = try meeting.read(document)
            return .page(parse(markdown), markdown: markdown)
        } catch CocoaError.fileReadNoSuchFile {
            return .missing
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }
}

/// The viewer's content for one meeting: the summary column, and a card on the right with the
/// transcript or the typed notes. It is a view controller of its own, so a split view can hold it
/// beside a list of meetings.
@MainActor
final class MeetingViewerDetailController: NSViewController {
    private static let margin: CGFloat = 10
    private static let highlightColor = NSColor(srgbRed: 0.39, green: 0.56, blue: 1.0, alpha: 0.28)

    private let services: MeetingViewerServices
    private let now: () -> Date
    private let scheduleHighlightClear: (@escaping @MainActor () -> Void) -> () -> Void
    private(set) var meeting: MeetingFolder?
    /// The last read of `meeting`'s files. Nil until the first read ends.
    private(set) var files: MeetingViewerFiles?
    private(set) var isRecording = false
    /// Fires when the meeting, its files, or its recording state changes.
    var onChange: (() -> Void)?
    /// The read of the files that runs now, or the last one.
    private(set) var loadTask: Task<Void, Never>?
    /// What the detail says while it shows no meeting.
    private var emptyMessage: String?
    /// A search match waiting to be scrolled to and highlighted once the document is rendered.
    private var pendingHighlight: MeetingSearchSnippet?
    /// The last search or timestamp-jump highlight applied in the detail view.
    private(set) var highlightedSource: MeetingSearchSource?
    private(set) var highlightedRange: NSRange?
    private var highlightClearCancel: (() -> Void)?
    private var renderedTranscriptLines: [RenderedTranscript.LineRange] = []

    var pane: MeetingViewerPane { panes.selectedSegment == 1 ? .notes : .transcript }
    var canShowFind: Bool {
        if case .meeting = content { return true }
        return false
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

    private let summaryColumn = MeetingSummaryColumnView()
    private let transcriptScroll = NSTextView.scrollableTextView()
    private let transcriptView: NSTextView
    private let panes = NSSegmentedControl(labels: ["Transcript", "Notes"], trackingMode: .selectOne,
                                           target: nil, action: nil)
    private let card = MeetingViewerCard()
    private let notesHolder = NSView()
    private let notesMessage = NSTextField.makeWrappingLabel(size: 13, color: .secondaryLabelColor)
    private let wholeMessage = NSTextField.makeWrappingLabel(size: 15, color: .secondaryLabelColor)
    let processingCard = MeetingProcessingCardView()
    /// Installed lazily the first time Ask opens so ordinary meeting viewing pays no glass/text setup cost.
    private var askViewStorage: MeetingAskView?
    var hasAskView: Bool { askViewStorage != nil }
    var configureAskView: ((MeetingAskView) -> Void)?
    var askView: MeetingAskView {
        if let existing = askViewStorage { return existing }
        let created = MeetingAskView(now: now)
        askViewStorage = created
        configureAskView?(created)
        if isViewLoaded { installAskView(created) }
        return created
    }
    private(set) var isAskVisible = false
    private let bodyGuide = NSLayoutGuide()
    private var notesView: MeetingTypedNotesView?
    /// Between the pane control and the pane, while the meeting needs Update Notes.
    private let updateNotesBar = NSView()
    private lazy var updateNotesButton = NSButton(title: "Update Notes", target: self, action: #selector(updateNotesClicked))
    private var panesBelowControl: [NSLayoutConstraint] = []
    private var panesBelowUpdateNotesBar: [NSLayoutConstraint] = []
    private var contentWithoutAsk: [NSLayoutConstraint] = []
    private var contentBelowAsk: [NSLayoutConstraint] = []

    init(services: MeetingViewerServices,
         now: @escaping () -> Date = Date.init,
         scheduleHighlightClear: @escaping (@escaping @MainActor () -> Void) -> () -> Void = MeetingViewerDetailController.afterHighlightDelay) {
        self.services = services
        self.now = now
        self.scheduleHighlightClear = scheduleHighlightClear
        transcriptView = transcriptScroll.documentView as! NSTextView
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let root = MeetingViewerBackground(frame: NSRect(x: 0, y: 0, width: 1100, height: 700))
        view = root
        let safe = root.safeAreaLayoutGuide

        Self.makeReadOnly(transcriptView, label: "Transcript")
        transcriptView.textContainerInset = NSSize(width: 14, height: 10)
        transcriptScroll.drawsBackground = false
        transcriptScroll.findBarPosition = .aboveContent
        // The card already sits below the toolbar.
        transcriptScroll.automaticallyAdjustsContentInsets = false

        panes.selectedSegment = 0
        panes.target = self
        panes.action = #selector(paneChanged)
        panes.setAccessibilityLabel("Transcript or notes")
        notesMessage.alignment = .center
        wholeMessage.alignment = .center
        wholeMessage.preferredMaxLayoutWidth = 440
        wholeMessage.isHidden = true
        processingCard.isHidden = true

        let edge = MeetingPanelFill(color: .separatorColor, rounded: .none)
        let updateNotesNote = NSTextField.makeWrappingLabel(size: 12, color: .secondaryLabelColor)
        updateNotesNote.stringValue =
            "The known-words list learned words from this meeting. Update Notes applies them to the transcript."
        updateNotesButton.toolTip = "Makes the transcript and the summary again with the known words. It replaces changes that you made to the transcript by hand."
        let updateNotesEdge = MeetingPanelFill(color: .separatorColor, rounded: .none)
        for child in [updateNotesNote, updateNotesButton, updateNotesEdge] {
            child.translatesAutoresizingMaskIntoConstraints = false
            updateNotesBar.addSubview(child)
        }
        for child in [panes, edge, updateNotesBar, transcriptScroll, notesHolder, notesMessage] {
            child.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(child)
        }
        for child in [summaryColumn, processingCard, card, wholeMessage] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        root.addLayoutGuide(bodyGuide)

        let cardWidth = card.widthAnchor.constraint(equalTo: safe.widthAnchor, multiplier: 0.4)
        cardWidth.priority = .defaultHigh
        contentWithoutAsk = [
            summaryColumn.topAnchor.constraint(equalTo: root.topAnchor),
            card.topAnchor.constraint(equalTo: safe.topAnchor, constant: Self.margin),
            bodyGuide.topAnchor.constraint(equalTo: safe.topAnchor),
        ]
        var constraints = [
            bodyGuide.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            bodyGuide.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            bodyGuide.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            summaryColumn.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            summaryColumn.trailingAnchor.constraint(equalTo: card.leadingAnchor, constant: -Self.margin / 2),
            summaryColumn.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            processingCard.centerXAnchor.constraint(equalTo: summaryColumn.centerXAnchor),
            processingCard.centerYAnchor.constraint(equalTo: summaryColumn.centerYAnchor),
            processingCard.leadingAnchor.constraint(greaterThanOrEqualTo: summaryColumn.leadingAnchor, constant: 24),
            processingCard.trailingAnchor.constraint(lessThanOrEqualTo: summaryColumn.trailingAnchor, constant: -24),
            card.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -Self.margin),
            card.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Self.margin),
            cardWidth,
            card.widthAnchor.constraint(greaterThanOrEqualToConstant: 320),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
            panes.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            panes.centerXAnchor.constraint(equalTo: card.centerXAnchor),
            edge.topAnchor.constraint(equalTo: panes.bottomAnchor, constant: 10),
            edge.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            edge.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            edge.heightAnchor.constraint(equalToConstant: 0.5),
            notesMessage.centerYAnchor.constraint(equalTo: notesHolder.centerYAnchor),
            notesMessage.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
            notesMessage.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24),
            wholeMessage.centerXAnchor.constraint(equalTo: bodyGuide.centerXAnchor),
            wholeMessage.centerYAnchor.constraint(equalTo: bodyGuide.centerYAnchor),
            wholeMessage.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
            wholeMessage.leadingAnchor.constraint(greaterThanOrEqualTo: bodyGuide.leadingAnchor, constant: 40),
            updateNotesBar.topAnchor.constraint(equalTo: edge.bottomAnchor),
            updateNotesBar.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            updateNotesBar.trailingAnchor.constraint(equalTo: card.trailingAnchor),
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
        ]
        for pane in [transcriptScroll, notesHolder] {
            constraints += [
                pane.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                pane.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                pane.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            ]
            panesBelowControl.append(pane.topAnchor.constraint(equalTo: edge.bottomAnchor))
            panesBelowUpdateNotesBar.append(pane.topAnchor.constraint(equalTo: updateNotesBar.bottomAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        if let existing = askViewStorage {
            installAskView(existing)
        }
        NSLayoutConstraint.activate(isAskVisible ? contentBelowAsk : contentWithoutAsk)
        updateLayout()
    }

    private func installAskView(_ ask: MeetingAskView) {
        guard ask.superview == nil else { return }
        let safe = view.safeAreaLayoutGuide
        ask.translatesAutoresizingMaskIntoConstraints = false
        ask.isHidden = !isAskVisible
        view.addSubview(ask)
        contentBelowAsk = [
            summaryColumn.topAnchor.constraint(equalTo: ask.bottomAnchor),
            card.topAnchor.constraint(equalTo: ask.bottomAnchor, constant: Self.margin),
            bodyGuide.topAnchor.constraint(equalTo: ask.bottomAnchor),
        ]
        NSLayoutConstraint.activate([
            ask.topAnchor.constraint(equalTo: safe.topAnchor, constant: Self.margin),
            ask.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: Self.margin),
            ask.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -Self.margin),
        ])
    }

    func setAskVisible(_ visible: Bool) {
        guard visible || hasAskView else { return }
        loadViewIfNeeded()
        let ask = askView
        if isAskVisible != visible {
            isAskVisible = visible
            ask.isHidden = !visible
            NSLayoutConstraint.deactivate(visible ? contentWithoutAsk : contentBelowAsk)
            NSLayoutConstraint.activate(visible ? contentBelowAsk : contentWithoutAsk)
            view.needsLayout = true
            onChange?()
        }
        if visible {
            ask.focusQuestionField()
        }
    }

    /// Shows `meeting` and reads its files. The task ends when the files are on screen.
    @discardableResult
    func show(_ meeting: MeetingFolder, pane: MeetingViewerPane, highlight: MeetingSearchSnippet? = nil) -> Task<Void, Never>? {
        loadViewIfNeeded()
        clearHighlights()
        if meeting != self.meeting {
            leave()
            self.meeting = meeting
            summaryColumn.clear()
            transcriptView.string = ""
        }
        pendingHighlight = highlight
        panes.selectedSegment = pane == .notes ? 1 : 0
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
    func showNothing(message: String?) {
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
        notesView?.focus()
    }

    /// Opens the native AppKit find bar on whichever detail pane currently has focus,
    /// defaulting to Summary when focus is outside the detail panes (for example in the sidebar).
    func showFind() {
        guard canShowFind else { return }
        let target = focusedFindTarget()
        hideFindBars(except: target)
        switch target {
        case .summary: summaryColumn.showFind()
        case .transcript: showFindBar(in: transcriptView)
        case .notes: notesView?.showFind()
        }
    }

    /// Switches the right-hand pane to Transcript and scrolls to (with a brief highlight)
    /// the nearest spoken line at or before `timestamp`.
    func jumpToTranscript(at timestamp: TimeInterval) {
        guard case .meeting = content else { return }
        clearHighlights()
        if pane != .transcript {
            panes.selectedSegment = 0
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

    private func focusedFindTarget() -> FindTarget {
        guard let responder = view.window?.firstResponder as? NSView else { return .summary }
        if !transcriptScroll.isHidden, responder === transcriptView || responder.isDescendant(of: transcriptScroll) {
            return .transcript
        }
        if !notesHolder.isHidden, notesView != nil, responder.isDescendant(of: notesHolder) {
            return .notes
        }
        if responder.isDescendant(of: summaryColumn) {
            return .summary
        }
        if responder.isDescendant(of: card) {
            if pane == .notes, notesView != nil { return .notes }
            if pane == .transcript { return .transcript }
        }
        return .summary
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

    private func hideFindBars(except kept: FindTarget? = nil) {
        for target in FindTarget.allCases where target != kept {
            hideFindBar(for: target)
        }
    }

    private func apply(_ new: MeetingViewerFiles) {
        let old = files
        files = new
        if old?.summary != new.summary || old?.stage != new.stage || old?.title != new.title || old?.failure != new.failure {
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
                           keepingPlace: keepingPlace)
    }

    private func summaryContent(_ files: MeetingViewerFiles) -> (title: String, executiveSummary: SummaryPage.ExecutiveSummary?, body: NSAttributedString) {
        if case .failed(let step) = files.stage {
            var reason: FailureReason
            switch files.failure {
            case .page(let found, _):
                reason = found
            case .unreadable(let why):
                reason = FailureReason(markdown: "Mysli could not read the reason. \(why)")
            case .missing:
                reason = FailureReason(markdown: "Mysli could not read the reason.")
            }
            reason.heading = reason.heading ?? step.failureHeading
            return (files.title, nil, MeetingDocumentRenderer.failureBody(reason))
        }
        switch files.summary {
        case .page(let page, _):
            let split = page.splitExecutiveSummary()
            let blocks = MeetingActionItems.applyingOverrides(files.actionItemOverrides, to: split.bodyBlocks)
            return (page.title ?? files.title, split.executiveSummary, MeetingDocumentRenderer.summaryBody(blocks))
        case .unreadable(let reason):
            return (files.title, nil, MeetingDocumentRenderer.summaryMessageBody("\(Bundle.main.appName) could not read summary.md. \(reason)"))
        case .missing:
            return (files.title, nil, MeetingDocumentRenderer.summaryMessageBody("The summary is not ready yet."))
        }
    }

    private func renderedTranscript(_ files: MeetingViewerFiles) -> RenderedTranscript {
        switch files.transcript {
        case .page(let page, _):
            return MeetingDocumentRenderer.renderedTranscript(page)
        case .unreadable(let reason):
            return RenderedTranscript(text: MeetingDocumentRenderer.message("Mysli could not read transcript.md. \(reason)"), lines: [])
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

    /// What the detail shows.
    private enum Content {
        /// No meeting: only the message in the middle, or nothing while it is nil.
        case nothing(message: String?)
        case recording
        case folderMissing
        /// The summary column and the card.
        case meeting(MeetingFolder)
    }

    private var content: Content {
        guard let meeting else { return .nothing(message: emptyMessage) }
        if isRecording { return .recording }
        if files?.folderExists == false { return .folderMissing }
        return .meeting(meeting)
    }

    private func updateLayout() {
        let shown: MeetingFolder?
        let message: String?
        switch content {
        case .nothing(let text):
            (shown, message) = (nil, text)
        case .recording:
            (shown, message) = (nil, "This meeting is recording now. Its notes are in the floating meeting panel.")
        case .folderMissing:
            (shown, message) = (nil, "Mysli cannot find this meeting. Its folder was moved or deleted.")
        case .meeting(let meeting):
            (shown, message) = (meeting, nil)
        }
        wholeMessage.stringValue = message ?? ""
        wholeMessage.isHidden = message == nil
        let processingStep: MeetingProcessingCardView.Step?
        if shown != nil, files?.summary == .missing {
            switch files?.stage {
            case .pending(.transcribe): processingStep = .transcribing
            case .pending(.summarize): processingStep = .summarizing
            default: processingStep = nil
            }
        } else {
            processingStep = nil
        }
        if let processingStep {
            processingCard.show(step: processingStep,
                                reducedMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            processingCard.isHidden = false
            summaryColumn.isHidden = true
        } else {
            processingCard.isHidden = true
            summaryColumn.isHidden = shown == nil
        }
        card.isHidden = shown == nil
        // A job for the meeting can be the Update Notes that the bar asked for.
        let needsUpdateNotes = shown.map { files?.needsUpdateNotes == true && !services.hasJob($0) } ?? false
        updateNotesBar.isHidden = !needsUpdateNotes
        NSLayoutConstraint.deactivate(needsUpdateNotes ? panesBelowControl : panesBelowUpdateNotesBar)
        NSLayoutConstraint.activate(needsUpdateNotes ? panesBelowUpdateNotesBar : panesBelowControl)
        let showsNotes = pane == .notes
        transcriptScroll.isHidden = showsNotes
        notesHolder.isHidden = !showsNotes
        if shown == nil {
            hideFindBars()
        } else {
            hideFindBar(for: showsNotes ? .transcript : .notes)
        }
        if showsNotes, let shown {
            requestNotesView(for: shown)
            notesMessage.isHidden = notesView != nil
        } else {
            notesMessage.isHidden = true
        }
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
        self.view.layoutSubtreeIfNeeded()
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
        updateLayout()
        if pane == .notes { focusNotes() }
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

/// The reading surface behind the summary.
private final class MeetingViewerBackground: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
    }
}

/// The transcript and the notes sit on the drawer's solid colour, as in the meeting panel.
private final class MeetingViewerCard: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = MeetingControlsPanel.Layout.cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = MeetingControlsPanel.Colors.drawer.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}
