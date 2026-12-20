import AppKit

/// Owns the in-memory cross-meeting Ask session: view state, in-flight task cancellation, and folder changes.
@MainActor
final class MeetingAskController {
    let view: MeetingAskView
    private(set) var task: Task<Void, Never>?

    private let services: MeetingViewerServices
    private var root: URL?

    init(services: MeetingViewerServices,
         style: MeetingAskView.Style = .panel,
         now: @escaping () -> Date = Date.init,
         onClose: @escaping () -> Void = {},
         onOpenMeeting: @escaping (MeetingFolder) -> Void) {
        self.services = services
        view = MeetingAskView(style: style, now: now)
        view.onSubmit = { [weak self] question in self?.submit(question) }
        view.onCancel = { [weak self] in self?.cancel() }
        view.onClose = onClose
        view.onOpenMeeting = onOpenMeeting
        view.onOpenExternalURL = { [services] url in services.openURL(url) }
        refreshKnowledgeBases()
    }

    func refreshKnowledgeBases() {
        let hasKBs = !services.askKnowledgeBases().isEmpty
        view.setKnowledgeBasesAvailable(hasKBs)
    }

    func focus() {
        view.focusQuestionField()
    }

    func cancel() {
        task?.cancel()
        task = nil
        if view.isAsking {
            view.showState(.idle)
        }
    }

    func reset() {
        task?.cancel()
        task = nil
        root = nil
        view.reset()
    }

    func meetingsFolderChanged(to newRoot: URL) {
        guard let root, root != newRoot else { return }
        task?.cancel()
        task = nil
        self.root = nil
        view.showState(.idle)
    }

    /// Starts one cross-meeting question request. Call only on an explicit user action.
    @discardableResult
    func submit(_ explicitQuestion: String? = nil) -> Task<Void, Never>? {
        let question = (explicitQuestion ?? view.questionText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return nil }
        if explicitQuestion != nil {
            view.setQuestion(question)
        }
        task?.cancel()
        let folder = services.meetingsFolder()
        let knowledgeBases = services.askKnowledgeBases()
        let scope: MeetingAskScope = knowledgeBases.isEmpty ? .meetings : view.selectedScope
        root = folder
        view.showState(.loading)
        let running = Task { @MainActor [weak self] in
            guard let self else { return }
            let engines = await self.services.summaryEngines()
            guard !Task.isCancelled else { return }
            let outcome = await self.services.asker.ask(question,
                                                        in: folder,
                                                        knowledgeBases: knowledgeBases,
                                                        scope: scope,
                                                        engines: engines)
            guard !Task.isCancelled else { return }
            self.task = nil
            self.apply(outcome)
        }
        task = running
        return running
    }

    private func apply(_ outcome: MeetingAskOutcome) {
        switch outcome {
        case .answered(let answer):
            view.showState(.answered(answer))
        case .noSummaries:
            view.showState(.noSummaries)
        case .failed(let failures):
            let message = failures.isEmpty
                ? "Could not answer the question."
                : failures.map(\.description).joined(separator: "\n")
            view.showState(.failed(message))
        case .cancelled:
            if view.isAsking {
                view.showState(.idle)
            }
        }
    }
}

/// Question/answer view for Ask (`.panel` or `.fullPage`). Sends nothing while typing; requests start only on Return or Ask.
@MainActor
final class MeetingAskView: NSView, NSTextFieldDelegate, NSTextViewDelegate {
    enum Style: Equatable {
        case panel
        case fullPage
    }

    enum State: Equatable {
        case idle
        case loading
        case answered(MeetingAskAnswer)
        case noSummaries
        case failed(String)
    }

    private static let sourceLinkScheme = "mysli-ask-source"
    private static let minAnswerHeight: CGFloat = 24
    private var maxAnswerHeight: CGFloat { style == .fullPage ? 420 : 180 }

    let style: Style

    let questionField = NSTextField()
    let scopeControl = NSSegmentedControl(labels: MeetingAskScope.allCases.map(\.title),
                                          trackingMode: .selectOne, target: nil, action: nil)
    let askButton = NSButton(title: "Ask", target: nil, action: nil)
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let closeButton = NSButton()
    let answerTextView = NSTextView()
    private(set) var sourceButtons: [NSButton] = []
    private(set) var state: State = .idle
    private(set) var hasKnowledgeBases = false

    var selectedScope: MeetingAskScope {
        let index = scopeControl.selectedSegment
        guard hasKnowledgeBases, MeetingAskScope.allCases.indices.contains(index) else { return .meetings }
        return MeetingAskScope.allCases[index]
    }

    var isAsking: Bool { state == .loading }
    var questionText: String { questionField.stringValue }

    var onSubmit: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var onClose: (() -> Void)?
    var onOpenMeeting: ((MeetingFolder) -> Void)?
    var onOpenExternalURL: ((URL) -> Void)?

    private var currentAnswer: MeetingAskAnswer? {
        guard case .answered(let answer) = state else { return nil }
        return answer
    }

    private let glass = SettingsGlass(radius: 14)
    private let iconView = NSImageView()
    private let separator = MeetingPanelFill(color: .separatorColor, rounded: .none)
    private let resultStack = NSStackView()
    private let loadingRow = NSStackView()
    private let progressIndicator = NSProgressIndicator()
    private let loadingLabel = NSTextField(labelWithString: "Searching summaries and asking…")
    private let answerScroll = NSScrollView()
    private lazy var answerScrollHeight = answerScroll.heightAnchor.constraint(equalToConstant: Self.minAnswerHeight)
    private let sourcesContainer = NSView()
    private let sourcesTitleLabel = NSTextField(labelWithString: "Sources")
    private let sourcesFlow = MeetingAskSourcesFlowView()
    private let footnoteLabel = NSTextField(wrappingLabelWithString: "")
    private let messageRow = NSStackView()
    private let messageIcon = NSImageView()
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private var displayOptionsObserver: NSObjectProtocol?
    private let now: () -> Date

    init(style: Style = .panel, now: @escaping () -> Date = Date.init) {
        self.style = style
        self.now = now
        super.init(frame: .zero)
        buildView()
        observeDisplayOptions()
        applyState()
    }

    isolated deinit {
        if let displayOptionsObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(displayOptionsObserver)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setQuestion(_ text: String) {
        questionField.stringValue = text
        updateAskButtonState()
    }

    func focusQuestionField() {
        guard let window, window.isVisible else { return }
        window.makeFirstResponder(questionField)
    }

    func showState(_ newState: State) {
        state = newState
        applyState()
    }

    func reset() {
        questionField.stringValue = ""
        state = .idle
        applyState()
    }

    func setKnowledgeBasesAvailable(_ available: Bool) {
        hasKnowledgeBases = available
        scopeControl.isHidden = !available
        if !available {
            scopeControl.selectedSegment = 0
        }
        updateScopeCopy()
    }

    func selectScope(_ scope: MeetingAskScope) {
        guard let index = MeetingAskScope.allCases.firstIndex(of: scope) else { return }
        scopeControl.selectedSegment = index
        updateScopeCopy()
    }

    override func layout() {
        super.layout()
        updateAnswerScrollHeight()
    }

    func controlTextDidChange(_ obj: Notification) {
        updateAskButtonState()
    }

    /// Submits only on explicit Return; focus loss never starts a request.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            submitIfPossible()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if isAsking { onCancel?() } else { onClose?() }
            return true
        }
        return false
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL else { return true }
        if url.scheme == Self.sourceLinkScheme,
           let host = url.host,
           let number = Int(host),
           let source = currentAnswer?.sources.first(where: { $0.number == number }) {
            openSource(source)
            return true
        }
        if ["http", "https", "mailto"].contains(url.scheme?.lowercased()) {
            onOpenExternalURL?(url)
        }
        return true
    }

    @objc private func askClicked() { submitIfPossible() }
    @objc private func cancelClicked() { onCancel?() }
    @objc private func closeClicked() { onClose?() }
    @objc private func scopeChanged() { updateScopeCopy() }

    @objc private func sourceButtonClicked(_ sender: NSButton) {
        guard let source = currentAnswer?.sources.first(where: { $0.number == sender.tag }) else { return }
        openSource(source)
    }

    private func openSource(_ source: MeetingAskSource) {
        switch source.target {
        case .meeting(let folder):
            onOpenMeeting?(folder)
        case .knowledgeBasePage(_, _, let url):
            if let url { onOpenExternalURL?(url) }
        }
    }

    private func updateScopeCopy() {
        switch selectedScope {
        case .meetings:
            questionField.placeholderString = "Ask a question across past meeting summaries…"
            loadingLabel.stringValue = "Searching summaries and asking…"
        case .knowledgeBase:
            questionField.placeholderString = "Ask a question across your knowledge bases…"
            loadingLabel.stringValue = "Searching knowledge bases and asking…"
        case .both:
            questionField.placeholderString = "Ask across meeting summaries and knowledge bases…"
            loadingLabel.stringValue = "Searching meetings and knowledge bases…"
        }
    }

    private func submitIfPossible() {
        let trimmed = questionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAsking else { return }
        onSubmit?(trimmed)
    }

    private func updateAskButtonState() {
        let hasText = !questionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        askButton.isEnabled = hasText && !isAsking
    }

    private func observeDisplayOptions() {
        displayOptionsObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshDisplayOptions()
            }
        }
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        glass.apply(options)
        if isAsking {
            syncProgressIndicator()
        }
    }

    private func refreshDisplayOptions() {
        applyDisplayOptions(.current)
    }

    private func syncProgressIndicator() {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        progressIndicator.isHidden = reduceMotion
        if isAsking && !reduceMotion {
            progressIndicator.startAnimation(nil)
        } else {
            progressIndicator.stopAnimation(nil)
        }
    }

    private func buildView() {
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        let sparkleConfig = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.controlAccentColor]))
        iconView.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)?
            .withSymbolConfiguration(sparkleConfig)
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        iconView.setAccessibilityElement(false)

        questionField.placeholderString = "Ask a question across past meeting summaries…"
        questionField.bezelStyle = .roundedBezel
        questionField.usesSingleLineMode = true
        questionField.lineBreakMode = .byTruncatingTail
        questionField.font = .systemFont(ofSize: NSFont.systemFontSize)
        questionField.delegate = self
        questionField.setAccessibilityLabel("Ask across meetings")
        questionField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        askButton.bezelStyle = .push
        askButton.keyEquivalent = ""
        askButton.target = self
        askButton.action = #selector(askClicked)
        askButton.setContentHuggingPriority(.required, for: .horizontal)
        askButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let closeConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.secondaryLabelColor]))
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close Ask")?
            .withSymbolConfiguration(closeConfig)
        closeButton.title = ""
        closeButton.isBordered = false
        closeButton.keyEquivalent = ""
        closeButton.toolTip = "Close Ask"
        closeButton.setAccessibilityLabel("Close Ask")
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        closeButton.isHidden = style == .fullPage

        scopeControl.segmentStyle = .automatic
        scopeControl.controlSize = .small
        scopeControl.selectedSegment = 0
        scopeControl.isHidden = true
        scopeControl.target = self
        scopeControl.action = #selector(scopeChanged)
        scopeControl.setAccessibilityLabel("Ask scope")
        scopeControl.setContentHuggingPriority(.required, for: .horizontal)
        scopeControl.setContentCompressionResistancePriority(.required, for: .horizontal)

        let inputRow = NSStackView(views: [iconView, questionField, scopeControl, askButton, closeButton])
        inputRow.orientation = .horizontal
        inputRow.alignment = .centerY
        inputRow.spacing = 8
        inputRow.detachesHiddenViews = true

        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false
        loadingLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
        loadingLabel.textColor = .secondaryLabelColor
        cancelButton.bezelStyle = .push
        cancelButton.controlSize = .small
        cancelButton.keyEquivalent = ""
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        let loadingSpacer = NSView()
        loadingSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        loadingRow.setViews([progressIndicator, loadingLabel, loadingSpacer, cancelButton], in: .leading)
        loadingRow.orientation = .horizontal
        loadingRow.alignment = .centerY
        loadingRow.spacing = 8

        answerTextView.isEditable = false
        answerTextView.isSelectable = true
        answerTextView.isRichText = true
        answerTextView.drawsBackground = false
        answerTextView.isAutomaticLinkDetectionEnabled = false
        answerTextView.textContainerInset = NSSize(width: 0, height: 2)
        answerTextView.textContainer?.lineFragmentPadding = 0
        answerTextView.isVerticallyResizable = true
        answerTextView.isHorizontallyResizable = false
        answerTextView.autoresizingMask = [.width]
        answerTextView.textContainer?.widthTracksTextView = true
        answerTextView.delegate = self
        answerTextView.setAccessibilityLabel("Answer")
        answerTextView.linkTextAttributes = [
            .foregroundColor: NSColor.linkColor,
            .cursor: NSCursor.pointingHand,
        ]

        answerScroll.documentView = answerTextView
        answerScroll.hasVerticalScroller = true
        answerScroll.hasHorizontalScroller = false
        answerScroll.autohidesScrollers = true
        answerScroll.borderType = .noBorder
        answerScroll.drawsBackground = false

        sourcesTitleLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        sourcesTitleLabel.textColor = .secondaryLabelColor
        sourcesTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        sourcesFlow.translatesAutoresizingMaskIntoConstraints = false
        sourcesContainer.addSubview(sourcesTitleLabel)
        sourcesContainer.addSubview(sourcesFlow)
        NSLayoutConstraint.activate([
            sourcesTitleLabel.topAnchor.constraint(equalTo: sourcesContainer.topAnchor),
            sourcesTitleLabel.leadingAnchor.constraint(equalTo: sourcesContainer.leadingAnchor),
            sourcesTitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: sourcesContainer.trailingAnchor),
            sourcesFlow.topAnchor.constraint(equalTo: sourcesTitleLabel.bottomAnchor, constant: 5),
            sourcesFlow.leadingAnchor.constraint(equalTo: sourcesContainer.leadingAnchor),
            sourcesFlow.trailingAnchor.constraint(equalTo: sourcesContainer.trailingAnchor),
            sourcesFlow.bottomAnchor.constraint(equalTo: sourcesContainer.bottomAnchor),
        ])

        footnoteLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        footnoteLabel.textColor = .secondaryLabelColor

        messageIcon.setContentHuggingPriority(.required, for: .horizontal)
        messageIcon.setContentCompressionResistancePriority(.required, for: .horizontal)
        messageIcon.setAccessibilityElement(false)
        messageLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.isSelectable = true
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messageRow.setViews([messageIcon, messageLabel], in: .leading)
        messageRow.orientation = .horizontal
        messageRow.alignment = .top
        messageRow.spacing = 8

        resultStack.orientation = .vertical
        resultStack.alignment = .leading
        resultStack.spacing = 10
        resultStack.setViews([loadingRow, answerScroll, sourcesContainer, footnoteLabel, messageRow], in: .top)

        let outer = NSStackView(views: [inputRow, separator, resultStack])
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 10
        outer.translatesAutoresizingMaskIntoConstraints = false
        glass.content.addSubview(outer)

        NSLayoutConstraint.activate([
            outer.topAnchor.constraint(equalTo: glass.content.topAnchor, constant: 10),
            outer.bottomAnchor.constraint(equalTo: glass.content.bottomAnchor, constant: -10),
            outer.leadingAnchor.constraint(equalTo: glass.content.leadingAnchor, constant: 12),
            outer.trailingAnchor.constraint(equalTo: glass.content.trailingAnchor, constant: -12),
            inputRow.widthAnchor.constraint(equalTo: outer.widthAnchor),
            separator.widthAnchor.constraint(equalTo: outer.widthAnchor),
            separator.heightAnchor.constraint(equalToConstant: 0.5),
            resultStack.widthAnchor.constraint(equalTo: outer.widthAnchor),
            loadingRow.widthAnchor.constraint(equalTo: resultStack.widthAnchor),
            answerScroll.widthAnchor.constraint(equalTo: resultStack.widthAnchor),
            answerScrollHeight,
            sourcesContainer.widthAnchor.constraint(equalTo: resultStack.widthAnchor),
            footnoteLabel.widthAnchor.constraint(equalTo: resultStack.widthAnchor),
            messageRow.widthAnchor.constraint(equalTo: resultStack.widthAnchor),
        ])
    }

    private func applyState() {
        updateAskButtonState()
        syncProgressIndicator()

        let isIdle = state == .idle
        separator.isHidden = isIdle
        resultStack.isHidden = isIdle
        loadingRow.isHidden = !isAsking
        answerScroll.isHidden = true
        sourcesContainer.isHidden = true
        footnoteLabel.isHidden = true
        messageRow.isHidden = true

        switch state {
        case .idle, .loading:
            clearRenderedOutput()
        case .answered(let answer):
            messageLabel.stringValue = ""
            answerScroll.isHidden = false
            answerTextView.textStorage?.setAttributedString(Self.renderAnswer(answer))
            answerScroll.contentView.scroll(to: .zero)
            answerScroll.reflectScrolledClipView(answerScroll.contentView)
            rebuildSources(answer.sources)
            sourcesContainer.isHidden = answer.sources.isEmpty
            if answer.usedFallback {
                let n = answer.checkedSummaryCount
                let noun: String = switch answer.scope {
                case .meetings: n == 1 ? "summary" : "summaries"
                case .knowledgeBase: n == 1 ? "knowledge base page" : "knowledge base pages"
                case .both: n == 1 ? "source" : "sources"
                }
                footnoteLabel.stringValue = "No direct keyword match — answered from the \(n) most recent \(noun)."
                footnoteLabel.isHidden = false
            } else {
                footnoteLabel.stringValue = ""
            }
            updateAnswerScrollHeight()
        case .noSummaries:
            clearRenderedOutput()
            let emptyText: String = switch selectedScope {
            case .meetings:
                "There are no finished meeting summaries to search in this folder yet."
            case .knowledgeBase:
                "No readable Markdown pages were found in your enabled knowledge bases."
            case .both:
                "No finished meeting summaries or readable knowledge base pages were found."
            }
            showMessage(symbol: "doc.text.magnifyingglass", iconColor: .secondaryLabelColor,
                        textColor: .secondaryLabelColor,
                        text: emptyText)
        case .failed(let message):
            clearRenderedOutput()
            showMessage(symbol: "exclamationmark.triangle.fill", iconColor: .systemOrange,
                        textColor: .labelColor, text: message)
        }
        needsLayout = true
    }

    private func clearRenderedOutput() {
        answerTextView.string = ""
        footnoteLabel.stringValue = ""
        messageLabel.stringValue = ""
        rebuildSources([])
    }

    private func showMessage(symbol: String, iconColor: NSColor, textColor: NSColor, text: String) {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [iconColor]))
        messageIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        messageLabel.textColor = textColor
        messageLabel.stringValue = text
        messageRow.isHidden = false
    }

    private func rebuildSources(_ sources: [MeetingAskSource]) {
        sourceButtons = sources.map { source in
            let label: String
            let accessibility: String
            switch source.target {
            case .meeting:
                let dateText = MeetingLibrary.dateText(source.start, now: now(), calendar: .current, locale: .current)
                label = dateText.isEmpty
                    ? "[\(source.number)] \(source.title)"
                    : "[\(source.number)] \(source.title) · \(dateText)"
                accessibility = "Open meeting \(source.title)"
            case .knowledgeBasePage(let kbName, _, _):
                label = "[\(source.number)] \(source.title) · \(kbName)"
                accessibility = "Open knowledge base page \(source.title) in \(kbName)"
            }
            let button = NSButton(title: label, target: self, action: #selector(sourceButtonClicked(_:)))
            button.tag = source.number
            button.bezelStyle = .accessoryBarAction
            button.controlSize = .small
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            button.lineBreakMode = .byTruncatingTail
            button.keyEquivalent = ""
            button.toolTip = "Open \(source.title)"
            button.setAccessibilityLabel(accessibility)
            return button
        }
        sourcesFlow.setButtons(sourceButtons)
    }

    private func updateAnswerScrollHeight() {
        guard !answerScroll.isHidden else { return }
        let width = max(120, answerScroll.contentSize.width)
        guard let container = answerTextView.textContainer, let layoutManager = answerTextView.layoutManager else { return }
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        let used = ceil(layoutManager.usedRect(for: container).height) + 6
        let clamped = min(maxAnswerHeight, max(Self.minAnswerHeight, used))
        if abs(answerScrollHeight.constant - clamped) > 0.5 {
            answerScrollHeight.constant = clamped
        }
    }

    static func renderAnswer(_ answer: MeetingAskAnswer) -> NSAttributedString {
        let page = SummaryPage(markdown: answer.markdown)
        var blocks = page.blocks
        if let title = page.title {
            blocks.insert(.heading(title), at: 0)
        }
        let rendered = NSMutableAttributedString(attributedString: MeetingDocumentRenderer.summaryBody(blocks))
        // Trim trailing newline so compact answers do not carry an extra empty line.
        if rendered.string.hasSuffix("\n") {
            rendered.deleteCharacters(in: NSRange(location: rendered.length - 1, length: 1))
        }
        let validNumbers = Set(answer.sources.map(\.number))
        guard !validNumbers.isEmpty else { return rendered }

        for citation in MeetingAskReply.inlineCitations(in: rendered.string) {
            guard validNumbers.contains(citation.number),
                  let url = URL(string: "\(Self.sourceLinkScheme)://\(citation.number)") else { continue }
            rendered.addAttributes([
                .link: url,
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
                .foregroundColor: NSColor.linkColor,
            ], range: citation.range)
        }
        return rendered
    }
}

@MainActor
private final class MeetingAskSourcesFlowView: NSView {
    private static let horizontalSpacing: CGFloat = 6
    private static let verticalSpacing: CGFloat = 6
    private static let maxButtonWidth: CGFloat = 320

    private var buttons: [NSButton] = []
    private var cachedHeight: CGFloat = 0

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: cachedHeight)
    }

    func setButtons(_ newButtons: [NSButton]) {
        for button in buttons { button.removeFromSuperview() }
        buttons = newButtons
        for button in buttons { addSubview(button) }
        relayout(forWidth: bounds.width)
    }

    override func layout() {
        super.layout()
        relayout(forWidth: bounds.width)
    }

    private func relayout(forWidth availableWidth: CGFloat) {
        let width = availableWidth > 0 ? availableWidth : 560
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for button in buttons {
            let fitting = button.fittingSize
            let buttonWidth = min(fitting.width, min(Self.maxButtonWidth, width))
            let buttonHeight = fitting.height
            if x > 0 && x + buttonWidth > width {
                x = 0
                y += rowHeight + Self.verticalSpacing
                rowHeight = 0
            }
            button.frame = NSRect(x: x, y: y, width: buttonWidth, height: buttonHeight)
            x += buttonWidth + Self.horizontalSpacing
            rowHeight = max(rowHeight, buttonHeight)
        }

        let totalHeight = buttons.isEmpty ? 0 : y + rowHeight
        if abs(cachedHeight - totalHeight) > 0.5 {
            cachedHeight = totalHeight
            invalidateIntrinsicContentSize()
        }
    }
}
