import AppKit

/// Owns the in-memory cross-meeting Ask session: view state, in-flight task cancellation, and folder changes.
@MainActor
final class MeetingAskController {
    let view: MeetingAskView
    private(set) var task: Task<Void, Never>?

    private let services: MeetingViewerServices
    private var root: URL?

    private let announce: @MainActor (String) -> Void
    var onOpenAISettings: (() -> Void)?

    init(services: MeetingViewerServices,
         now: @escaping () -> Date = Date.init,
         announce: @escaping @MainActor (String) -> Void = { MeetingControlsPanel.postAnnouncement($0, priority: .high) },
         onOpenMeeting: @escaping (MeetingFolder) -> Void) {
        self.services = services
        self.announce = announce
        view = MeetingAskView(now: now)
        view.onSubmit = { [weak self] question in self?.submit(question) }
        view.onCancel = { [weak self] in self?.cancel() }
        view.onClearSession = { [weak self] in self?.reset() }
        view.onCopyAnswer = { [services] text in services.copy(text) }
        view.onOpenMeeting = onOpenMeeting
        view.onOpenExternalURL = { [services] url in services.openURL(url) }
        view.onOpenAISettings = { [weak self] in self?.onOpenAISettings?() }
        refreshKnowledgeBases()
    }

    func refreshKnowledgeBases() {
        let names = services.askKnowledgeBases().map(\.displayName)
        view.setKnowledgeBasesAvailable(!names.isEmpty, names: names)
        refreshAvailability()
    }

    func refreshAvailability() {
        view.setUnavailable(services.summaryTool() == .appleOnDevice
            ? "Ask does not work with Apple on-device, because that model cannot read many summaries at once. "
                + "To use Ask, choose another summary tool in the AI settings."
            : nil)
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
        view.clearSessionPreservingQuestion()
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
        refreshAvailability()
        guard view.unavailableReason == nil else { return nil }
        task?.cancel()
        let folder = services.meetingsFolder()
        let knowledgeBases = services.askKnowledgeBases()
        let scope: MeetingAskScope = knowledgeBases.isEmpty ? .meetings : view.selectedScope
        root = folder
        view.showLoading(for: question)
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
            self.apply(outcome, question: question)
        }
        task = running
        return running
    }

    private func apply(_ outcome: MeetingAskOutcome, question: String) {
        switch outcome {
        case .answered(let answer):
            view.setQuestion("")
            view.showAnswer(answer, for: question)
            announce("The answer is ready.")
        case .noSummaries:
            view.showState(.noSummaries)
            announce("There is nothing to search yet.")
        case .failed(let failures):
            let message = failures.isEmpty
                ? "Could not answer the question."
                : failures.map(\.description).joined(separator: "\n")
            view.showState(.failed(message))
            announce("The question could not be answered.")
        case .cancelled:
            if view.isAsking {
                view.showState(.idle)
            }
        }
    }
}

/// Full-page Ask view with a scrollable multi-turn thread and side-by-side Sources Inspector.
/// Sends nothing while typing; requests start only on Return or Ask.
@MainActor
final class MeetingAskView: NSView, NSTextFieldDelegate, NSTextViewDelegate {
    enum State: Equatable {
        case idle
        case loading
        case answered(MeetingAskAnswer)
        case noSummaries
        case failed(String)
    }

    private static let sourceLinkScheme = "mysli-ask-source"
    private static let compactBreakpoint: CGFloat = 760

    let questionField = NSTextField()
    let scopeControl = NSSegmentedControl(labels: MeetingAskScope.allCases.map(\.title),
                                          trackingMode: .selectOne, target: nil, action: nil)
    let askButton = NSButton(title: "Ask", target: nil, action: nil)
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let clearSessionButton = NSButton(title: "Clear", target: nil, action: nil)
    let sourceInspector: AskSourceInspectorView
    let openAISettingsButton = NSButton(title: "Open AI Settings", target: nil, action: nil)
    /// Why Ask cannot answer now, or nil.
    private(set) var unavailableReason: String?
    private(set) var starterButtons: [AskStarterCardButton] = []
    private(set) var turns: [MeetingAskTurn] = []
    private(set) var sourceButtons: [NSButton] = []
    private(set) var turnCompactSourceButtons: [[NSButton]] = []
    private(set) var turnAnswerTextViews: [NSTextView] = []
    private(set) var turnCopyButtons: [NSButton] = []
    private(set) var state: State = .idle
    private(set) var hasKnowledgeBases = false
    private(set) var knowledgeBaseNames: [String] = []
    private(set) var isCompactFullPage = false

    var selectedScope: MeetingAskScope {
        let index = scopeControl.selectedSegment
        guard hasKnowledgeBases, MeetingAskScope.allCases.indices.contains(index) else { return .meetings }
        return MeetingAskScope.allCases[index]
    }

    var isAsking: Bool { state == .loading }
    var questionText: String { questionField.stringValue }

    var onSubmit: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var onClearSession: (() -> Void)?
    var onCopyAnswer: ((String) -> Void)?
    var onOpenMeeting: ((MeetingFolder) -> Void)?
    var onOpenExternalURL: ((URL) -> Void)?
    var onOpenAISettings: (() -> Void)?
    /// Fires when `keyViews` can be different.
    var onKeyViewsChanged: (() -> Void)?

    /// The controls and the answers in reading order, for Tab. AppKit steps over the hidden ones.
    var keyViews: [NSView] {
        let settings: [NSView] = unavailableReason == nil ? [] : [openAISettingsButton]
        var thread: [NSView] = turns.isEmpty ? settings : []
        if turns.isEmpty, !isAsking { thread += starterButtons }
        for index in turns.indices {
            thread += [turnCopyButtons[index], turnAnswerTextViews[index]]
            thread += turnCompactSourceButtons[index]
        }
        if !turns.isEmpty { thread += settings }
        return [clearSessionButton] + thread + [questionField, scopeControl, cancelButton, askButton] + sourceInspector.keyViews
    }

    private var currentAnswer: MeetingAskAnswer? {
        if case .answered(let answer) = state { return answer }
        return turns.last?.answer
    }

    private let composerGlass = SettingsGlass(radius: 14)
    private let iconView = NSImageView()
    private let progressIndicator = NSProgressIndicator()
    private let loadingLabel = NSTextField(labelWithString: "Searching summaries and asking…")
    private let threadScroll = NSScrollView()
    private let threadStack = SettingsLayout.stack(spacing: 14)
    private let idleContainer = SettingsLayout.stack(spacing: 10)
    private let startersGrid = NSStackView()
    private let scopeHintLabel = NSTextField(labelWithString: "")
    private static let inspectorWidth: CGFloat = 340
    private var splitGapConstraint: NSLayoutConstraint?
    private var loadingQuestion: String?
    private var copyHandlers: [ObjectIdentifier: String] = [:]
    private var compactSourceHandlers: [ObjectIdentifier: MeetingAskSource] = [:]
    private var turnAnswerLookup: [ObjectIdentifier: MeetingAskAnswer] = [:]
    private var cardGlasses: [SettingsGlass] = []
    private var userSelectedScope = false
    private var pendingScrollToLatest = false

    private var displayOptionsObserver: NSObjectProtocol?
    private var displayOptions = SettingsDisplayOptions.current
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
        self.sourceInspector = AskSourceInspectorView(now: now)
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

    func showLoading(for question: String) {
        loadingQuestion = question
        showState(.loading)
    }

    func showAnswer(_ answer: MeetingAskAnswer, for question: String) {
        loadingQuestion = nil
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        turns.append(MeetingAskTurn(question: trimmed.isEmpty ? "Question" : trimmed, answer: answer))
        state = .answered(answer)
        applyState()
    }

    func showState(_ newState: State) {
        if case .answered(let answer) = newState {
            let fallbackQuestion = loadingQuestion ?? questionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            loadingQuestion = nil
            turns.append(MeetingAskTurn(question: fallbackQuestion.isEmpty ? "Question" : fallbackQuestion, answer: answer))
        } else if newState != .loading {
            loadingQuestion = nil
        }
        state = newState
        applyState()
    }

    func clearSessionPreservingQuestion() {
        loadingQuestion = nil
        turns = []
        state = .idle
        applyState()
    }

    /// The answers stay, without a source that opens `meeting`.
    func removeSources(of meeting: MeetingFolder) {
        guard turns.contains(where: { $0.answer.sources.contains { $0.meeting == meeting } }) else { return }
        turns = turns.map { MeetingAskTurn(question: $0.question, answer: $0.answer.withoutSources(of: meeting)) }
        if case .answered = state, let latest = turns.last { state = .answered(latest.answer) }
        sourceInspector.showSources(turns.last?.answer.sources ?? [], knowledgeBaseNames: knowledgeBaseNames)
        rebuildThread()
    }

    func reset() {
        questionField.stringValue = ""
        userSelectedScope = false
        clearSessionPreservingQuestion()
    }

    func setKnowledgeBasesAvailable(_ available: Bool, names: [String] = []) {
        let hadKnowledgeBases = hasKnowledgeBases
        hasKnowledgeBases = available
        knowledgeBaseNames = available ? names : []
        scopeControl.isHidden = !available
        if !available {
            scopeControl.selectedSegment = 0
            userSelectedScope = false
        } else if !hadKnowledgeBases, !userSelectedScope, turns.isEmpty, state == .idle, scopeControl.selectedSegment == 0 {
            scopeControl.selectedSegment = MeetingAskScope.allCases.firstIndex(of: .both) ?? 0
        }
        updateScopeCopy()
        rebuildStarterCards()
        if turns.isEmpty {
            sourceInspector.showIdle(knowledgeBaseNames: knowledgeBaseNames)
        }
    }

    /// Shows `reason` with a way to the AI settings, and takes no question. The answers so far stay.
    func setUnavailable(_ reason: String?) {
        guard reason != unavailableReason else { return }
        unavailableReason = reason
        questionField.isEnabled = reason == nil
        scopeControl.isEnabled = reason == nil
        updateAskButtonState()
        rebuildStarterCards()
        rebuildThread()
    }

    func selectScope(_ scope: MeetingAskScope) {
        guard let index = MeetingAskScope.allCases.firstIndex(of: scope) else { return }
        userSelectedScope = true
        scopeControl.selectedSegment = index
        updateScopeCopy()
        rebuildStarterCards()
    }

    override func layout() {
        super.layout()
        let layoutChanged = updateResponsiveLayout()
        if layoutChanged {
            super.layout()
        }
        if pendingScrollToLatest {
            pendingScrollToLatest = false
            scrollThreadToLatest()
        }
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
        if commandSelector == #selector(NSResponder.cancelOperation(_:)), isAsking {
            onCancel?()
            return true
        }
        return false
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL else { return true }
        if url.scheme == Self.sourceLinkScheme,
           let host = url.host,
           let number = Int(host) {
            let answer = turnAnswerLookup[ObjectIdentifier(textView)] ?? currentAnswer
            if let source = answer?.sources.first(where: { $0.number == number }) {
                if !isCompactFullPage {
                    if let answer {
                        sourceInspector.showSources(answer.sources, knowledgeBaseNames: knowledgeBaseNames)
                        sourceButtons = sourceInspector.sourceCards
                        onKeyViewsChanged?()
                    }
                    _ = sourceInspector.openReader(for: source)
                } else {
                    openSource(source)
                }
                return true
            }
        }
        if ["http", "https", "mailto"].contains(url.scheme?.lowercased()) {
            onOpenExternalURL?(url)
        }
        return true
    }

    @objc private func askClicked() { submitIfPossible() }
    @objc private func cancelClicked() { onCancel?() }
    @objc private func clearSessionClicked() { onClearSession?() }
    @objc private func openAISettingsClicked() { onOpenAISettings?() }
    @objc private func scopeChanged() {
        userSelectedScope = true
        updateScopeCopy()
        rebuildStarterCards()
    }

    @objc private func starterClicked(_ sender: AskStarterCardButton) {
        guard !isAsking else { return }
        onSubmit?(sender.starter.prompt)
    }

    @objc private func copyTurnAnswerClicked(_ sender: NSButton) {
        guard let text = copyHandlers[ObjectIdentifier(sender)] else { return }
        onCopyAnswer?(text)
    }

    @objc private func sourceButtonClicked(_ sender: NSButton) {
        guard let source = compactSourceHandlers[ObjectIdentifier(sender)] else { return }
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
        let kbSummary = knowledgeBaseNames.isEmpty ? "Knowledge bases" : knowledgeBaseNames.joined(separator: ", ")
        switch selectedScope {
        case .meetings:
            questionField.placeholderString = "Ask a question across past meeting summaries…"
            loadingLabel.stringValue = "Searching summaries and asking…"
            scopeHintLabel.stringValue = "Up to 30 finished summaries"
        case .knowledgeBase:
            questionField.placeholderString = "Ask a question across your knowledge bases…"
            loadingLabel.stringValue = "Searching knowledge bases and asking…"
            scopeHintLabel.stringValue = kbSummary
        case .both:
            questionField.placeholderString = "Ask across meeting summaries and knowledge bases…"
            loadingLabel.stringValue = "Searching meetings and knowledge bases…"
            scopeHintLabel.stringValue = "Up to 30 summaries · \(kbSummary)"
        }
    }

    private func submitIfPossible() {
        let trimmed = questionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAsking, unavailableReason == nil else { return }
        onSubmit?(trimmed)
    }

    private func updateAskButtonState() {
        let hasText = !questionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        askButton.isEnabled = hasText && !isAsking && unavailableReason == nil
    }

    private func observeDisplayOptions() {
        displayOptionsObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyDisplayOptions(.current)
            }
        }
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        composerGlass.apply(options)
        sourceInspector.applyDisplayOptions(options)
        for card in cardGlasses {
            card.apply(options)
        }
        if isAsking {
            syncProgressIndicator()
        }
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
        let titleLabel = SettingsLayout.label("Ask", size: 22)
        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        let subtitleLabel = SettingsLayout.label(
            "Ask about your meeting summaries and knowledge bases. Each question is answered on its own.",
            size: 12.5,
            secondary: true
        )
        let headerCopy = SettingsLayout.column([titleLabel, subtitleLabel], spacing: 4)
        headerCopy.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        headerCopy.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        clearSessionButton.bezelStyle = .rounded
        clearSessionButton.controlSize = .small
        clearSessionButton.keyEquivalent = ""
        clearSessionButton.target = self
        clearSessionButton.action = #selector(clearSessionClicked)
        clearSessionButton.setAccessibilityLabel("Clear Ask session")
        clearSessionButton.isHidden = true
        clearSessionButton.setContentHuggingPriority(.required, for: .horizontal)
        clearSessionButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        openAISettingsButton.bezelStyle = .rounded
        openAISettingsButton.keyEquivalent = ""
        openAISettingsButton.target = self
        openAISettingsButton.action = #selector(openAISettingsClicked)

        let headerRow = NSStackView(views: [headerCopy, clearSessionButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .top
        headerRow.distribution = .fill
        headerRow.spacing = 12

        let startersHeading = NSTextField(labelWithString: "SUGGESTED QUESTIONS")
        startersHeading.font = .systemFont(ofSize: 10.5, weight: .semibold)
        startersHeading.textColor = ReadableColor.quiet
        startersGrid.orientation = .vertical
        startersGrid.alignment = .leading
        startersGrid.spacing = 10
        SettingsLayout.add(startersHeading, to: idleContainer)
        SettingsLayout.add(startersGrid, to: idleContainer)
        rebuildStarterCards()

        threadScroll.hasVerticalScroller = true
        threadScroll.autohidesScrollers = true
        threadScroll.drawsBackground = false
        threadScroll.borderType = .noBorder
        let threadDoc = FlippedView()
        threadDoc.translatesAutoresizingMaskIntoConstraints = false
        threadScroll.documentView = threadDoc
        threadStack.translatesAutoresizingMaskIntoConstraints = false
        threadDoc.addSubview(threadStack)
        NSLayoutConstraint.activate([
            threadStack.topAnchor.constraint(equalTo: threadDoc.topAnchor, constant: 4),
            threadStack.bottomAnchor.constraint(equalTo: threadDoc.bottomAnchor, constant: -10),
            threadStack.leadingAnchor.constraint(equalTo: threadDoc.leadingAnchor),
            threadStack.trailingAnchor.constraint(equalTo: threadDoc.trailingAnchor),
            threadDoc.widthAnchor.constraint(equalTo: threadScroll.contentView.widthAnchor)
        ])

        let sparkleConfig = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.controlAccentColor]))
        iconView.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)?
            .withSymbolConfiguration(sparkleConfig)
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        iconView.setAccessibilityElement(false)

        questionField.placeholderString = "Ask a question across past meeting summaries…"
        questionField.isBordered = false
        questionField.drawsBackground = false
        questionField.focusRingType = .none
        questionField.usesSingleLineMode = true
        questionField.lineBreakMode = .byTruncatingTail
        questionField.font = .systemFont(ofSize: 14)
        questionField.textColor = .labelColor
        questionField.delegate = self
        questionField.setAccessibilityLabel("Ask across meetings")
        questionField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        questionField.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let promptRow = NSStackView(views: [iconView, questionField])
        promptRow.orientation = .horizontal
        promptRow.alignment = .centerY
        promptRow.distribution = .fill
        promptRow.spacing = 8

        let composerSep = MeetingPanelFill(color: .separatorColor, rounded: .none)
        composerSep.heightAnchor.constraint(equalToConstant: 1).isActive = true

        scopeControl.segmentStyle = .automatic
        scopeControl.controlSize = .small
        scopeControl.selectedSegment = 0
        scopeControl.isHidden = true
        scopeControl.target = self
        scopeControl.action = #selector(scopeChanged)
        scopeControl.setAccessibilityLabel("Ask scope")
        scopeControl.setContentHuggingPriority(.required, for: .horizontal)
        scopeControl.setContentCompressionResistancePriority(.required, for: .horizontal)

        scopeHintLabel.font = .systemFont(ofSize: 11.5)
        scopeHintLabel.textColor = .secondaryLabelColor
        scopeHintLabel.lineBreakMode = .byTruncatingTail
        scopeHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scopeHintLabel.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        askButton.bezelStyle = .rounded
        askButton.bezelColor = .controlAccentColor
        askButton.tintProminence = .primary
        askButton.keyEquivalent = ""
        askButton.target = self
        askButton.action = #selector(askClicked)
        askButton.setContentHuggingPriority(.required, for: .horizontal)
        askButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .small
        cancelButton.keyEquivalent = ""
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.isHidden = true
        cancelButton.setContentHuggingPriority(.required, for: .horizontal)
        cancelButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let footerLeft = NSStackView(views: [scopeControl, scopeHintLabel])
        footerLeft.orientation = .horizontal
        footerLeft.alignment = .centerY
        footerLeft.spacing = 10
        footerLeft.detachesHiddenViews = true
        footerLeft.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        footerLeft.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let footerRow = NSStackView(views: [footerLeft, cancelButton, askButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.distribution = .fill
        footerRow.spacing = 8
        footerRow.detachesHiddenViews = true

        let composerStack = SettingsLayout.stack(spacing: 10)
        SettingsLayout.add(promptRow, to: composerStack)
        SettingsLayout.add(composerSep, to: composerStack)
        SettingsLayout.add(footerRow, to: composerStack)
        SettingsLayout.fill(composerStack, in: composerGlass.content, insets: NSEdgeInsets(top: 14, left: 16, bottom: 12, right: 14))

        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false
        loadingLabel.font = .systemFont(ofSize: 13)
        loadingLabel.textColor = .secondaryLabelColor

        let leftColumn = NSView()
        for child in [headerRow, threadScroll, composerGlass] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            leftColumn.addSubview(child)
        }
        NSLayoutConstraint.activate([
            headerRow.topAnchor.constraint(equalTo: leftColumn.topAnchor),
            headerRow.leadingAnchor.constraint(equalTo: leftColumn.leadingAnchor),
            headerRow.trailingAnchor.constraint(equalTo: leftColumn.trailingAnchor),

            threadScroll.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 20),
            threadScroll.leadingAnchor.constraint(equalTo: leftColumn.leadingAnchor),
            threadScroll.trailingAnchor.constraint(equalTo: leftColumn.trailingAnchor),
            threadScroll.bottomAnchor.constraint(equalTo: composerGlass.topAnchor, constant: -16),

            composerGlass.leadingAnchor.constraint(equalTo: leftColumn.leadingAnchor),
            composerGlass.trailingAnchor.constraint(equalTo: leftColumn.trailingAnchor),
            composerGlass.bottomAnchor.constraint(equalTo: leftColumn.bottomAnchor),
            promptRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 28)
        ])

        sourceInspector.onOpenFullSource = { [weak self] source in
            self?.openSource(source)
        }

        leftColumn.translatesAutoresizingMaskIntoConstraints = false
        sourceInspector.translatesAutoresizingMaskIntoConstraints = false
        addSubview(leftColumn)
        addSubview(sourceInspector)

        let gapConstraint = sourceInspector.leadingAnchor.constraint(equalTo: leftColumn.trailingAnchor, constant: 20)
        splitGapConstraint = gapConstraint

        let safe = safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            leftColumn.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            leftColumn.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 28),
            leftColumn.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -20),

            sourceInspector.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            gapConstraint,
            sourceInspector.widthAnchor.constraint(equalToConstant: Self.inspectorWidth),
            sourceInspector.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
            sourceInspector.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -20)
        ])

        updateScopeCopy()
    }

    private func updateResponsiveLayout() -> Bool {
        guard bounds.width > 1 else { return false }
        let compact = bounds.width < Self.compactBreakpoint
        guard compact != isCompactFullPage else { return false }
        isCompactFullPage = compact
        sourceInspector.isHidden = compact
        // The hidden list keeps its width under the left column, because its content cannot fit in 0.
        splitGapConstraint?.constant = compact ? -Self.inspectorWidth : 20
        rebuildThread()
        return true
    }

    private func rebuildStarterCards() {
        for view in startersGrid.arrangedSubviews {
            startersGrid.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let starters = MeetingAskStarter.defaults(for: selectedScope, knowledgeBaseNames: knowledgeBaseNames)
        var buttons: [AskStarterCardButton] = []
        for rowStart in stride(from: 0, to: starters.count, by: 2) {
            let pair = starters[rowStart..<min(rowStart + 2, starters.count)]
            let rowButtons = pair.map { starter -> AskStarterCardButton in
                let button = AskStarterCardButton(starter: starter)
                button.target = self
                button.action = #selector(starterClicked(_:))
                button.isEnabled = unavailableReason == nil
                button.alphaValue = button.isEnabled ? 1 : 0.5
                return button
            }
            buttons.append(contentsOf: rowButtons)
            let row = NSStackView(views: rowButtons)
            row.orientation = .horizontal
            row.alignment = .top
            row.distribution = .fillEqually
            row.spacing = 10
            if rowButtons.count == 2 {
                rowButtons[0].heightAnchor.constraint(equalTo: rowButtons[1].heightAnchor).isActive = true
            }
            SettingsLayout.add(row, to: startersGrid)
        }
        starterButtons = buttons
        onKeyViewsChanged?()
    }

    private func applyState() {
        updateAskButtonState()
        syncProgressIndicator()
        cancelButton.isHidden = !isAsking
        clearSessionButton.isHidden = turns.isEmpty || isAsking

        if let latest = turns.last {
            if case .answered = state {
                sourceInspector.showSources(latest.answer.sources, knowledgeBaseNames: knowledgeBaseNames)
            }
        } else {
            sourceInspector.showIdle(knowledgeBaseNames: knowledgeBaseNames)
        }

        rebuildThread()
        pendingScrollToLatest = !turns.isEmpty || isAsking
        needsLayout = true
    }

    private func rebuildThread() {
        copyHandlers.removeAll()
        compactSourceHandlers.removeAll()
        turnAnswerLookup.removeAll()
        cardGlasses.removeAll()
        turnCompactSourceButtons.removeAll()
        turnAnswerTextViews.removeAll()
        turnCopyButtons.removeAll()

        for view in threadStack.arrangedSubviews {
            threadStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        if turns.isEmpty && !isAsking {
            addUnavailableNotice()
            SettingsLayout.add(idleContainer, to: threadStack)
        }

        var latestCompactButtons: [NSButton] = []
        for (index, turn) in turns.enumerated() {
            let isLatest = (index == turns.count - 1)
            let (turnView, inlineButtons) = buildTurnView(turn)
            SettingsLayout.add(turnView, to: threadStack)
            turnCompactSourceButtons.append(inlineButtons)
            if isLatest {
                latestCompactButtons = inlineButtons
            }
        }

        if isAsking {
            if let pending = loadingQuestion, !pending.isEmpty {
                SettingsLayout.add(makeQuestionBubble(pending), to: threadStack)
            }
            let loadingGlass = SettingsGlass(radius: 14)
            loadingGlass.apply(displayOptions)
            cardGlasses.append(loadingGlass)
            let row = NSStackView(views: [progressIndicator, loadingLabel])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            SettingsLayout.fill(row, in: loadingGlass.content, inset: 14)
            SettingsLayout.add(loadingGlass, to: threadStack)
        } else if unavailableReason != nil {
            if !turns.isEmpty { addUnavailableNotice() }
        } else if case .noSummaries = state {
            let emptyText: String = switch selectedScope {
            case .meetings:
                "There are no finished meeting summaries to search in this folder yet."
            case .knowledgeBase:
                "No readable Markdown pages were found in your enabled knowledge bases."
            case .both:
                "No finished meeting summaries or readable knowledge base pages were found."
            }
            SettingsLayout.add(makeNoticeCard(symbol: "doc.text.magnifyingglass", color: .secondaryLabelColor, text: emptyText),
                               to: threadStack)
        } else if case .failed(let message) = state {
            SettingsLayout.add(makeNoticeCard(symbol: "exclamationmark.triangle", color: .systemOrange, text: message),
                               to: threadStack)
        }

        sourceButtons = isCompactFullPage ? latestCompactButtons : sourceInspector.sourceCards
        onKeyViewsChanged?()
    }

    private func addUnavailableNotice() {
        guard let unavailableReason else { return }
        SettingsLayout.add(makeNoticeCard(symbol: "info.circle", color: .controlAccentColor, text: unavailableReason,
                                          button: openAISettingsButton), to: threadStack)
    }

    private func scrollThreadToLatest() {
        guard let doc = threadScroll.documentView else { return }
        let maxY = max(0, doc.bounds.height - threadScroll.contentView.bounds.height)
        threadScroll.contentView.scroll(to: NSPoint(x: 0, y: maxY))
        threadScroll.reflectScrolledClipView(threadScroll.contentView)
    }

    private func buildTurnView(_ turn: MeetingAskTurn) -> (NSView, [NSButton]) {
        let stack = SettingsLayout.stack(spacing: 8)
        SettingsLayout.add(makeQuestionBubble(turn.question), to: stack)

        let card = SettingsGlass(radius: 14)
        card.apply(displayOptions)
        cardGlasses.append(card)

        let n = turn.answer.checkedSummaryCount
        let scopeNoun: String = switch turn.answer.scope {
        case .meetings: n == 1 ? "summary" : "summaries"
        case .knowledgeBase: n == 1 ? "knowledge base page" : "knowledge base pages"
        case .both: n == 1 ? "source" : "sources"
        }
        let metaText = turn.answer.usedFallback
            ? "✦ Answered from \(n) most recent \(scopeNoun)"
            : "✦ Checked \(n) \(scopeNoun)"
        let metaLabel = NSTextField(labelWithString: metaText)
        metaLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        metaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let copyButton = NSButton(title: "Copy", target: self, action: #selector(copyTurnAnswerClicked(_:)))
        copyButton.bezelStyle = .accessoryBarAction
        copyButton.controlSize = .small
        copyButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        copyButton.keyEquivalent = ""
        copyButton.setAccessibilityLabel("Copy answer")
        copyHandlers[ObjectIdentifier(copyButton)] = turn.answer.markdown
        turnCopyButtons.append(copyButton)

        let metaRow = NSStackView(views: [metaLabel, copyButton])
        metaRow.orientation = .horizontal
        metaRow.alignment = .centerY
        metaRow.spacing = 8

        let bodyView = AskAutoSizingTextView()
        bodyView.isEditable = false
        bodyView.isSelectable = true
        bodyView.isRichText = true
        bodyView.drawsBackground = false
        bodyView.isAutomaticLinkDetectionEnabled = false
        bodyView.textContainerInset = NSSize(width: 0, height: 2)
        bodyView.textContainer?.lineFragmentPadding = 0
        bodyView.isVerticallyResizable = true
        bodyView.isHorizontallyResizable = false
        bodyView.textContainer?.widthTracksTextView = true
        bodyView.delegate = self
        bodyView.setAccessibilityLabel("Answer")
        bodyView.linkTextAttributes = [
            .foregroundColor: NSColor.linkColor,
            .cursor: NSCursor.pointingHand,
        ]
        bodyView.textStorage?.setAttributedString(Self.renderAnswer(turn.answer))
        turnAnswerLookup[ObjectIdentifier(bodyView)] = turn.answer
        turnAnswerTextViews.append(bodyView)

        let cardBody = SettingsLayout.stack(spacing: 10)
        SettingsLayout.add(metaRow, to: cardBody)
        SettingsLayout.add(bodyView, to: cardBody)

        var inlineButtons: [NSButton] = []
        if isCompactFullPage && !turn.answer.sources.isEmpty {
            let flow = MeetingAskSourcesFlowView()
            let buttons = makeCompactSourceButtons(for: turn.answer.sources)
            flow.setButtons(buttons)
            SettingsLayout.add(flow, to: cardBody)
            inlineButtons = buttons
        }

        SettingsLayout.fill(cardBody, in: card.content, insets: NSEdgeInsets(top: 14, left: 16, bottom: 16, right: 16))
        SettingsLayout.add(card, to: stack)
        return (stack, inlineButtons)
    }

    private func makeQuestionBubble(_ question: String) -> NSView {
        let bubble = TintedCardView(
            cornerRadius: 12,
            fillColor: .controlAccentColor,
            fillAlpha: 0.15,
            borderColor: .controlAccentColor,
            borderAlpha: 0.32
        )

        let label = NSTextField(wrappingLabelWithString: question)
        label.font = .systemFont(ofSize: 13.5, weight: .medium)
        label.textColor = .labelColor
        label.isSelectable = true
        label.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 9),
            label.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -9),
            label.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 13),
            label.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -13)
        ])

        let wrapper = NSView()
        bubble.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(bubble)
        NSLayoutConstraint.activate([
            bubble.topAnchor.constraint(equalTo: wrapper.topAnchor),
            bubble.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            bubble.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            bubble.leadingAnchor.constraint(greaterThanOrEqualTo: wrapper.leadingAnchor, constant: 48)
        ])
        return wrapper
    }

    private func makeNoticeCard(symbol: String, color: NSColor, text: String, button: NSButton? = nil) -> NSView {
        let card = SettingsGlass(radius: 14)
        card.apply(displayOptions)
        cardGlasses.append(card)
        let icon = NSImageView()
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setAccessibilityElement(false)

        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 13)
        label.textColor = .labelColor
        label.isSelectable = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let copy = SettingsLayout.stack(spacing: 10)
        copy.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        SettingsLayout.add(label, to: copy)
        if let button { copy.addArrangedSubview(button) }

        let row = NSStackView(views: [icon, copy])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 8
        SettingsLayout.fill(row, in: card.content, inset: 14)
        return card
    }

    private func makeCompactSourceButtons(for sources: [MeetingAskSource]) -> [NSButton] {
        sources.map { source in
            let label: String
            switch source.target {
            case .meeting:
                let dateText = MeetingLibrary.dateText(source.start, now: now(), calendar: .current, locale: .current)
                label = dateText.isEmpty ? "[\(source.number)] \(source.title)" : "[\(source.number)] \(source.title) · \(dateText)"
            case .knowledgeBasePage(let kbName, _, _):
                label = "[\(source.number)] \(source.title) · \(kbName)"
            }
            let button = NSButton(title: label, target: self, action: #selector(sourceButtonClicked(_:)))
            button.tag = source.number
            button.bezelStyle = .accessoryBarAction
            button.controlSize = .small
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            button.lineBreakMode = .byTruncatingTail
            button.keyEquivalent = ""
            button.toolTip = "Open \(source.title)"
            button.setAccessibilityLabel("Open \(source.title)")
            compactSourceHandlers[ObjectIdentifier(button)] = source
            return button
        }
    }

    static func renderAnswer(_ answer: MeetingAskAnswer) -> NSAttributedString {
        let page = SummaryPage(markdown: answer.markdown)
        var blocks = page.blocks
        if let title = page.title {
            blocks.insert(.heading(title), at: 0)
        }
        let rendered = NSMutableAttributedString(attributedString: MeetingDocumentRenderer.summaryBody(blocks))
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

private final class AskAutoSizingTextView: NSTextView {
    override var intrinsicContentSize: NSSize {
        guard let container = textContainer, let manager = layoutManager else {
            return super.intrinsicContentSize
        }
        let width = bounds.width > 1 ? bounds.width : 480
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        return NSSize(width: NSView.noIntrinsicMetric, height: max(20, ceil(used.height) + 4))
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - bounds.width) > 0.5
        super.setFrameSize(newSize)
        if widthChanged {
            invalidateIntrinsicContentSize()
        }
    }
}
