import Cocoa

/// Sheet on the Settings window for generating and editing the meeting background Markdown file.
/// Uses zero window-local key equivalents; Edit shortcuts route through `StatusMenu.applicationMenu()`.
@MainActor
final class MeetingBackgroundSheetController: NSWindowController, NSTextViewDelegate {
    enum InitialFocus: Equatable {
        case instructions
        case editor
    }

    typealias SavePicker = @MainActor (NSWindow, _ directory: URL, _ defaultName: String, @escaping (URL?) -> Void) -> Void

    private static let byteFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter
    }()

    let target: URL?
    let initialFocus: InitialFocus
    let headingLabel = NSTextField(labelWithString: "")
    let summaryCountLabel = NSTextField(wrappingLabelWithString: "")
    let toolLabel = NSTextField(wrappingLabelWithString: "")
    let modelPopUp = NSPopUpButton()
    let promptTextView = NSTextView()
    let generateButton = NSButton(title: "Generate", target: nil, action: nil)
    let progressIndicator = NSProgressIndicator()
    let errorLabel = NSTextField(wrappingLabelWithString: "")
    let markdownTextView = NSTextView()
    let byteCountLabel = NSTextField(labelWithString: "")
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let saveButton = NSButton(title: "Save & Use", target: nil, action: nil)

    private let settings: Settings
    private let apiKeys: APIKeys
    private let generator: any MeetingBackgroundGenerating
    private let savePicker: SavePicker
    private let onSaved: @MainActor () -> Void
    private let onDismiss: @MainActor (NSWindow) -> Void
    private let askToDiscard: DiscardChangesAlert.Ask

    private var selectedAPIModel: LLMModel?
    private var countTask: Task<Void, Never>?
    private var generationTask: Task<Void, Never>?
    /// The text that Mysli last put in the editor. The instructions start empty and Mysli never fills them.
    private var startingMarkdown = ""
    private var isAskingToDiscard = false
    private let modelRow = NSStackView()

    var isGenerating: Bool { generationTask != nil }

    private var heading: String {
        guard target != nil else { return "Create Background File" }
        return initialFocus == .editor ? "Edit Background File" : "Update Background File"
    }

    init(target: URL?,
         focus: InitialFocus,
         settings: Settings,
         apiKeys: APIKeys,
         generator: any MeetingBackgroundGenerating,
         savePicker: @escaping SavePicker,
         onSaved: @escaping @MainActor () -> Void,
         onDismiss: @escaping @MainActor (NSWindow) -> Void,
         askToDiscard: @escaping DiscardChangesAlert.Ask = DiscardChangesAlert.show) {
        self.target = target
        self.initialFocus = focus
        self.settings = settings
        self.apiKeys = apiKeys
        self.generator = generator
        self.savePicker = savePicker
        self.onSaved = onSaved
        self.onDismiss = onDismiss
        self.askToDiscard = askToDiscard

        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
                             styleMask: [.titled, .resizable],
                             backing: .buffered,
                             defer: true)
        sheet.isReleasedWhenClosed = false
        sheet.minSize = NSSize(width: 520, height: 460)
        super.init(window: sheet)
        sheet.title = heading

        buildUI()
        configureToolHeader()
        preloadExistingFileIfNeeded()
        updateEditorValidation()
        refreshSummaryCount()
    }

    isolated deinit {
        countTask?.cancel()
        generationTask?.cancel()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func focusInitialResponder() {
        guard let window else { return }
        switch initialFocus {
        case .instructions:
            window.makeFirstResponder(promptTextView)
        case .editor:
            window.makeFirstResponder(markdownTextView)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        cancelClicked()
    }

    /// Escape closes the sheet while an editor has focus; otherwise NSTextView
    /// consumes cancelOperation: for word completion.
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard (textView === promptTextView || textView === markdownTextView),
              commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        cancelClicked()
        return true
    }

    func textDidChange(_ notification: Notification) {
        guard (notification.object as? NSTextView) === markdownTextView else { return }
        updateEditorValidation()
    }

    func setMarkdownText(_ text: String, undoable: Bool = false) {
        if undoable {
            let fullRange = NSRange(location: 0, length: (markdownTextView.string as NSString).length)
            if markdownTextView.shouldChangeText(in: fullRange, replacementString: text) {
                markdownTextView.replaceCharacters(in: fullRange, with: text)
                markdownTextView.didChangeText()
            }
        } else {
            markdownTextView.string = text
            markdownTextView.undoManager?.removeAllActions()
        }
        startingMarkdown = markdownTextView.string
        updateEditorValidation()
    }

    /// Starts generation and returns the running task so tests can await it directly.
    @discardableResult
    func startGeneration() -> Task<Void, Never> {
        if let generationTask { return generationTask }
        showError(nil)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performGeneration()
        }
        generationTask = task
        updateBusyState()
        return task
    }

    @objc private func generateClicked() {
        startGeneration()
    }

    private func performGeneration() async {
        defer {
            generationTask = nil
            updateBusyState()
        }

        let tool = settings.summaryTool
        if tool.provider != nil {
            await apiKeys.retryUnreadable()
            if Task.isCancelled { return }
        }
        let chosenModel = selectedAPIModel
        let engines = tool.backgroundEngines(model: { provider in
            if provider == .compatible { return settings.summaryModel(for: provider) }
            if let chosenModel, chosenModel.provider == provider {
                return chosenModel
            }
            return LLMModel.backgroundDefault(for: provider)
        }, ollama: settings.ollamaChoice)

        let currentDraft = markdownTextView.string
        let outcome = await generator.generate(
            meetingsFolder: settings.meetingsFolder,
            knownWordsURL: settings.knownWordsFile,
            existingDraft: currentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : currentDraft,
            userInstructions: promptTextView.string,
            engines: engines
        )
        guard !Task.isCancelled else { return }

        switch outcome {
        case .generated(let markdown):
            generateButton.title = "Regenerate"
            setMarkdownText(markdown, undoable: true)
            window?.makeFirstResponder(markdownTextView)
        case .noSourceMaterial:
            showError("No finished meeting summaries were found in \(settings.meetingsFolder.path). Record and summarize a meeting first, or enter instructions above.")
        case .failed(let failures):
            if !failures.isEmpty {
                showError(failures.map(\.description).joined(separator: "\n"))
            }
        }
    }

    @objc private func modelPopUpChanged() {
        guard let provider = settings.summaryTool.provider else { return }
        let choices = LLMModel.backgroundChoices(for: provider)
        let index = modelPopUp.indexOfSelectedItem
        guard choices.indices.contains(index) else { return }
        selectedAPIModel = choices[index]
    }

    /// Closes without a question, for when the window or tab under the sheet goes away.
    func dismiss() {
        countTask?.cancel()
        countTask = nil
        generationTask?.cancel()
        generationTask = nil
        guard let window else { return }
        if let question = window.attachedSheet { window.endSheet(question) }
        onDismiss(window)
    }

    @objc private func cancelClicked() {
        guard let window, !isAskingToDiscard else { return }
        guard markdownTextView.string != startingMarkdown || !promptTextView.string.isEmpty else {
            dismiss()
            return
        }
        isAskingToDiscard = true
        askToDiscard(window, "Your changes to the background text and instructions are lost.") { [weak self] discard in
            self?.isAskingToDiscard = false
            if discard { self?.dismiss() }
        }
    }

    @objc private func saveClicked() {
        guard generationTask == nil else { return }
        let text = markdownTextView.string
        let validation = MeetingBackgroundDocument.validate(text)
        guard validation == .valid else {
            showError(MeetingBackgroundDocument.SaveError.invalid(validation).errorDescription)
            updateEditorValidation()
            return
        }

        if let target {
            writeAndFinish(text, to: target)
            return
        }

        guard let window else { return }
        savePicker(window, settings.meetingsFolder, "background.md") { [weak self] chosenURL in
            guard let self, let chosenURL else { return }
            self.writeAndFinish(text, to: chosenURL)
        }
    }

    private func writeAndFinish(_ text: String, to destination: URL) {
        do {
            try MeetingBackgroundDocument.save(text, to: destination)
            settings.meetingContextFile = destination
            onSaved()
            if let window { onDismiss(window) }
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func refreshSummaryCount() {
        let folder = settings.meetingsFolder
        summaryCountLabel.stringValue = "Scanning finished meeting summaries in \(folder.path)…"
        countTask?.cancel()
        countTask = Task { @MainActor [weak self, generator] in
            let count = await generator.summaryCount(in: folder)
            guard !Task.isCancelled, let self else { return }
            let maxKiB = MeetingBackgroundCollector.maximumSummaryBytes / 1024
            if count == 0 {
                self.summaryCountLabel.stringValue = "No finished meeting summaries found in \(folder.path)."
            } else if count == 1 {
                self.summaryCountLabel.stringValue = "Found 1 finished meeting summary in \(folder.path)."
            } else if count > MeetingBackgroundCollector.maximumMeetings {
                self.summaryCountLabel.stringValue = "Found \(count) finished meeting summaries in \(folder.path) (using up to the \(MeetingBackgroundCollector.maximumMeetings) most recent, \(maxKiB) KiB max)."
            } else {
                self.summaryCountLabel.stringValue = "Found \(count) finished meeting summaries in \(folder.path) (up to \(maxKiB) KiB total)."
            }
        }
    }

    private func configureToolHeader() {
        let tool = settings.summaryTool
        toolLabel.stringValue = "Tool: \(tool.backgroundToolSummary(ollama: settings.ollamaChoice))"
        modelPopUp.removeAllItems()
        if let provider = tool.provider, provider != .compatible {
            let choices = LLMModel.backgroundChoices(for: provider)
            let defaultModel = LLMModel.backgroundDefault(for: provider)
            selectedAPIModel = defaultModel
            modelPopUp.addItems(withTitles: choices.map(\.title))
            if let index = choices.firstIndex(of: defaultModel) {
                modelPopUp.selectItem(at: index)
            }
            modelRow.isHidden = false
        } else {
            selectedAPIModel = nil
            modelRow.isHidden = true
        }
        generateButton.isEnabled = tool != .appleOnDevice
        if tool == .appleOnDevice {
            showError(SummaryFailure.unsupportedOnDevice(.backgroundGeneration).description)
        }
    }

    private func preloadExistingFileIfNeeded() {
        guard let url = target else { return }
        switch MeetingBackgroundDocument.loadForEditing(from: url) {
        case .loaded(let text):
            setMarkdownText(text, undoable: false)
        case .missing:
            showError("The configured background file was not found at \(url.path). Generating or typing below will save to that path.")
        case .unreadable(let reason):
            showError("Could not read \(url.path): \(reason)")
        }
    }

    private func updateBusyState() {
        let busy = generationTask != nil
        generateButton.isEnabled = !busy && settings.summaryTool != .appleOnDevice
        modelPopUp.isEnabled = !busy
        if busy {
            progressIndicator.isHidden = false
            progressIndicator.startAnimation(nil)
        } else {
            progressIndicator.stopAnimation(nil)
            progressIndicator.isHidden = true
        }
        updateEditorValidation()
    }

    private func updateEditorValidation() {
        let text = markdownTextView.string
        let bytes = text.utf8.count
        let limit = MeetingBackgroundDocument.maximumBytes
        let validation = MeetingBackgroundDocument.validate(text)

        let formatter = Self.byteFormatter
        let formattedBytes = formatter.string(from: NSNumber(value: bytes)) ?? "\(bytes)"
        let formattedLimit = formatter.string(from: NSNumber(value: limit)) ?? "\(limit)"
        let limitKiB = limit / 1024

        switch validation {
        case .valid, .empty:
            byteCountLabel.stringValue = "\(formattedBytes) / \(formattedLimit) UTF-8 bytes"
            byteCountLabel.textColor = .secondaryLabelColor
        case .containsNUL:
            byteCountLabel.stringValue = "\(formattedBytes) / \(formattedLimit) UTF-8 bytes · contains an invalid NUL byte"
            byteCountLabel.textColor = .systemRed
        case .tooLarge:
            let over = bytes - limit
            let formattedOver = formatter.string(from: NSNumber(value: over)) ?? "\(over)"
            byteCountLabel.stringValue = "\(formattedBytes) / \(formattedLimit) UTF-8 bytes · \(formattedOver) bytes over \(limitKiB) KiB limit"
            byteCountLabel.textColor = .systemRed
        }
        saveButton.isEnabled = (validation == .valid) && (generationTask == nil)
    }

    private func showError(_ message: String?) {
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasMessage = (trimmed?.isEmpty == false)
        errorLabel.stringValue = trimmed ?? ""
        errorLabel.isHidden = !hasMessage
    }

    private func buildUI() {
        guard let contentView = window?.contentView else { return }

        headingLabel.stringValue = heading
        headingLabel.font = .systemFont(ofSize: 16, weight: .semibold)

        summaryCountLabel.font = .systemFont(ofSize: 12)
        summaryCountLabel.textColor = .secondaryLabelColor

        toolLabel.font = .systemFont(ofSize: 12)
        toolLabel.textColor = .secondaryLabelColor

        let modelTitle = NSTextField(labelWithString: "Model for this run:")
        modelTitle.font = .systemFont(ofSize: 12)
        modelTitle.textColor = .secondaryLabelColor
        modelPopUp.controlSize = .small
        modelPopUp.target = self
        modelPopUp.action = #selector(modelPopUpChanged)
        modelPopUp.setAccessibilityLabel("Background generation model")
        modelRow.orientation = .horizontal
        modelRow.alignment = .centerY
        modelRow.spacing = 8
        modelRow.setViews([modelTitle, modelPopUp], in: .leading)

        let promptTitle = NSTextField(labelWithString: "Optional instructions before generating")
        promptTitle.font = .systemFont(ofSize: 12, weight: .medium)
        let promptHint = NSTextField(wrappingLabelWithString: "For example: group projects by customer, highlight acronyms, or omit legacy systems.")
        promptHint.font = .systemFont(ofSize: 11)
        promptHint.textColor = .secondaryLabelColor

        let promptScroll = Self.makeEditorScrollView(textView: promptTextView,
                                                     font: .systemFont(ofSize: 12.5),
                                                     accessibilityLabel: "Background generation instructions")
        promptTextView.delegate = self
        promptScroll.heightAnchor.constraint(equalToConstant: 66).isActive = true

        generateButton.bezelStyle = .rounded
        generateButton.target = self
        generateButton.action = #selector(generateClicked)
        generateButton.keyEquivalent = ""
        generateButton.setAccessibilityLabel("Generate background draft")

        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false
        progressIndicator.isHidden = true
        progressIndicator.setAccessibilityLabel("Generating the background draft")

        let promptActions = NSStackView(views: [generateButton, progressIndicator])
        promptActions.orientation = .horizontal
        promptActions.alignment = .centerY
        promptActions.spacing = 8

        errorLabel.font = .systemFont(ofSize: 12)
        errorLabel.textColor = .systemRed
        errorLabel.isHidden = true

        let editorTitle = NSTextField(labelWithString: "Background Markdown (sent with future transcripts)")
        editorTitle.font = .systemFont(ofSize: 12, weight: .medium)

        let editorScroll = Self.makeEditorScrollView(textView: markdownTextView,
                                                     font: .monospacedSystemFont(ofSize: 12.5, weight: .regular),
                                                     accessibilityLabel: "Background Markdown")
        markdownTextView.delegate = self

        byteCountLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        byteCountLabel.textColor = .secondaryLabelColor
        byteCountLabel.setAccessibilityLabel("Background UTF-8 byte count")

        cancelButton.bezelStyle = .rounded
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.keyEquivalent = ""

        saveButton.bezelStyle = .rounded
        saveButton.target = self
        saveButton.action = #selector(saveClicked)
        saveButton.keyEquivalent = ""
        saveButton.isEnabled = false

        let footerButtons = NSStackView(views: [cancelButton, saveButton])
        footerButtons.orientation = .horizontal
        footerButtons.spacing = 8

        let footer = NSView()
        byteCountLabel.translatesAutoresizingMaskIntoConstraints = false
        footerButtons.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(byteCountLabel)
        footer.addSubview(footerButtons)
        NSLayoutConstraint.activate([
            byteCountLabel.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            byteCountLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            byteCountLabel.trailingAnchor.constraint(lessThanOrEqualTo: footerButtons.leadingAnchor, constant: -12),
            footerButtons.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            footerButtons.topAnchor.constraint(equalTo: footer.topAnchor),
            footerButtons.bottomAnchor.constraint(equalTo: footer.bottomAnchor),
        ])

        let stack = NSStackView(views: [
            headingLabel,
            summaryCountLabel,
            toolLabel,
            modelRow,
            promptTitle,
            promptHint,
            promptScroll,
            promptActions,
            errorLabel,
            editorTitle,
            editorScroll,
            footer,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.detachesHiddenViews = true
        stack.setCustomSpacing(4, after: headingLabel)
        stack.setCustomSpacing(2, after: summaryCountLabel)
        stack.setCustomSpacing(10, after: toolLabel)
        stack.setCustomSpacing(10, after: modelRow)
        stack.setCustomSpacing(2, after: promptTitle)
        stack.setCustomSpacing(10, after: promptActions)
        stack.setCustomSpacing(10, after: errorLabel)

        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)

        for fullWidth in [summaryCountLabel, toolLabel, promptHint, promptScroll, errorLabel, editorScroll, footer] as [NSView] {
            fullWidth.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        editorScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        editorScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -18),
        ])
    }

    private static func makeEditorScrollView(textView: NSTextView,
                                             font: NSFont,
                                             accessibilityLabel: String) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true

        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.importsGraphics = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = font
        textView.textColor = .labelColor
        textView.backgroundColor = .textBackgroundColor
        textView.drawsBackground = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel(accessibilityLabel)

        scroll.documentView = textView
        return scroll
    }
}
