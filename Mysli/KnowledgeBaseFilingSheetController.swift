import Cocoa

/// Native preview, edit, diff, and approval sheet for filing a finished meeting into a local knowledge base.
/// Never writes anything until the user clicks "Save to Knowledge Base".
/// Uses zero window-local key equivalents; Edit shortcuts route through `StatusMenu.applicationMenu()`.
@MainActor
final class KnowledgeBaseFilingSheetController: NSWindowController, NSTextFieldDelegate, NSTextViewDelegate {
    /// Non-blocking actions exposed by the sheet to its parent controller.
    struct Callbacks {
        var summaryEngines: @MainActor () async -> [SummaryEngine]
        var summaryToolTitle: () -> String
        var knownWords: () -> KnownWordsList
        var addKnownWord: (KnownWordAddition) throws -> Void
        var makeStore: (KnowledgeBaseProfile) -> any KnowledgeBaseStore
        var checkWords: (MeetingFolder) -> Void
        var openURL: (URL) -> Void
        var showInFinder: (URL) -> Void
        var copy: (String) -> Void
        var onSaved: @MainActor (KnowledgeBaseProfile, KnowledgeBaseWriteResult) -> Void
        var onDismiss: @MainActor (NSWindow) -> Void
    }

    // MARK: Visible Controls (internal for tests)

    let knowledgeBasePopUp = NSPopUpButton()
    let generateButton = NSButton(title: "Generate Draft", target: nil, action: nil)
    let stopGenerateButton = NSButton(title: "Stop", target: nil, action: nil)
    let progressIndicator = NSProgressIndicator()

    let wordReviewBanner = NSBox()
    let wordReviewLabel = NSTextField(wrappingLabelWithString: "")
    let checkWordsButton = NSButton(title: "Check Words First", target: nil, action: nil)

    let duplicateBanner = NSBox()
    let duplicateLabel = NSTextField(wrappingLabelWithString: "")
    let openExistingButton = NSButton(title: "Open Existing", target: nil, action: nil)
    let duplicateModeControl = NSSegmentedControl(labels: ["Draft Update / Merge", "File as New"],
                                                  trackingMode: .selectOne,
                                                  target: nil,
                                                  action: nil)

    let relativePathField = NSTextField()
    let pathValidationLabel = NSTextField(wrappingLabelWithString: "")

    let editorViewControl = NSSegmentedControl(labels: ["Edit Markdown", "Diff vs Existing"],
                                               trackingMode: .selectOne,
                                               target: nil,
                                               action: nil)
    let markdownScrollView = NSTextView.scrollableTextView()
    let markdownTextView: NSTextView
    let diffScrollView = NSTextView.scrollableTextView()
    let diffTextView: NSTextView

    let flagsSection = NSBox()
    let flagsStack = SettingsLayout.stack(spacing: 6)
    private(set) var flagAddButtons: [NSButton] = []

    let shortSummarySection = NSBox()
    let shortSummaryLabel = NSTextField(wrappingLabelWithString: "")
    let copyShortSummaryButton = NSButton(title: "Copy Short Summary", target: nil, action: nil)

    let savedBanner = NSBox()
    let savedLabel = NSTextField(wrappingLabelWithString: "")
    let openSavedButton = NSButton(title: "Open File", target: nil, action: nil)
    let revealSavedButton = NSButton(title: "Reveal in Finder", target: nil, action: nil)

    let statusLabel = NSTextField(wrappingLabelWithString: "")
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let saveButton = NSButton(title: "Save to Knowledge Base", target: nil, action: nil)

    // MARK: State

    let meeting: MeetingFolder
    let meetingTitle: String
    let profiles: [KnowledgeBaseProfile]
    private let filer: any KnowledgeBaseFiling
    private let callbacks: Callbacks

    private(set) var selectedProfile: KnowledgeBaseProfile
    private(set) var preflightResult: KnowledgeBaseFilingPreflight?
    private(set) var existingPageMatch: KnowledgeBaseDuplicateMatch?
    private(set) var existingPageMarkdown: String?
    private(set) var currentDraft: KnowledgeBaseFilingDraft?
    private(set) var savedResult: KnowledgeBaseWriteResult?
    private var flagsByButton: [ObjectIdentifier: KnowledgeBaseFilingFlag] = [:]

    private(set) var preflightTask: Task<Void, Never>?
    private(set) var draftTask: Task<Void, Never>?
    private(set) var saveTask: Task<Void, Never>?

    var isGenerating: Bool { draftTask != nil }
    var isSaving: Bool { saveTask != nil }
    var isUpdateMode: Bool {
        existingPageMatch != nil && duplicateModeControl.selectedSegment == 0
    }

    init(meeting: MeetingFolder,
         meetingTitle: String,
         profiles: [KnowledgeBaseProfile],
         defaultProfile: KnowledgeBaseProfile?,
         filer: any KnowledgeBaseFiling,
         callbacks: Callbacks) {
        precondition(!profiles.isEmpty, "KnowledgeBaseFilingSheetController requires at least one enabled profile")
        self.meeting = meeting
        self.meetingTitle = meetingTitle
        self.profiles = profiles
        self.selectedProfile = defaultProfile.flatMap { chosen in profiles.first(where: { $0.id == chosen.id }) } ?? profiles[0]
        self.filer = filer
        self.callbacks = callbacks
        self.markdownTextView = markdownScrollView.documentView as! NSTextView
        self.diffTextView = diffScrollView.documentView as! NSTextView

        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 680),
                             styleMask: [.titled, .resizable],
                             backing: .buffered,
                             defer: true)
        sheet.isReleasedWhenClosed = false
        sheet.minSize = NSSize(width: 620, height: 540)
        super.init(window: sheet)
        sheet.title = "Send to Knowledge Base"

        buildUI()
        populateProfilePopUp()
        updateControls()
        runPreflight()
    }

    isolated deinit {
        preflightTask?.cancel()
        draftTask?.cancel()
        saveTask?.cancel()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func focusInitialResponder() {
        window?.makeFirstResponder(generateButton)
    }

    override func cancelOperation(_ sender: Any?) {
        cancelClicked()
    }

    // MARK: Delegate Hooks

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === relativePathField else { return }
        updateControls()
    }

    func textDidChange(_ notification: Notification) {
        guard (notification.object as? NSTextView) === markdownTextView else { return }
        if !diffScrollView.isHidden {
            refreshDiffView()
        }
        updateControls()
    }

    // MARK: Actions & Async Operations

    @discardableResult
    func runPreflight() -> Task<Void, Never> {
        preflightTask?.cancel()
        existingPageMatch = nil
        existingPageMarkdown = nil
        preflightResult = nil
        duplicateBanner.isHidden = true
        wordReviewBanner.isHidden = true
        editorViewControl.isHidden = true
        editorViewControl.selectedSegment = 0
        showEditorMode(diff: false)

        let profile = selectedProfile
        let store = callbacks.makeStore(profile)
        let knownWords = callbacks.knownWords()
        let meeting = self.meeting
        let title = self.meetingTitle
        let filer = self.filer

        let task = Task { @MainActor [weak self] in
            let result = await filer.preflight(meeting: meeting, title: title, knownWords: knownWords, store: store)
            guard let self, !Task.isCancelled, self.selectedProfile.id == profile.id else { return }
            let existingText: String?
            if let top = result.duplicates.first {
                existingText = try? await store.readPage(
                    id: top.page.id,
                    maxBytes: KnowledgeBaseFilingCollector.maximumExistingPageBytes
                )
            } else {
                existingText = nil
            }
            guard !Task.isCancelled, self.selectedProfile.id == profile.id else { return }
            self.preflightResult = result
            self.existingPageMarkdown = existingText
            self.applyPreflight(result)
            self.preflightTask = nil
        }
        preflightTask = task
        return task
    }

    private func applyPreflight(_ result: KnowledgeBaseFilingPreflight) {
        if result.openWordQuestionCount > 0 {
            let count = result.openWordQuestionCount
            let noun = count == 1 ? "word question" : "word questions"
            wordReviewLabel.stringValue = "This meeting has \(count) unanswered \(noun). Fixing names and terms first keeps your knowledge base cleaner."
            wordReviewBanner.isHidden = false
        } else {
            wordReviewBanner.isHidden = true
        }

        if let top = result.duplicates.first {
            existingPageMatch = top
            let reasonText: String
            switch top.reason {
            case .exactKey:
                reasonText = "Matches this meeting’s ID"
            case .sameDateAndTitle:
                reasonText = "Matches date and title"
            }
            duplicateLabel.stringValue = "Existing page found: \(top.page.relativePath) (\(reasonText)). Mysli will not overwrite it without your approval."
            duplicateBanner.isHidden = false
            duplicateModeControl.selectedSegment = 0
            openExistingButton.isEnabled = top.page.openURL != nil
            if relativePathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                relativePathField.stringValue = top.page.relativePath
            }
        } else {
            existingPageMatch = nil
            existingPageMarkdown = nil
            duplicateBanner.isHidden = true
        }
        updateEditorModeAvailability()
        updateControls()
    }

    /// Generates an AI draft using the selected KB's conventions/skills. Returns the Task so tests can await it.
    @discardableResult
    func startDraft() -> Task<Void, Never> {
        if let draftTask { return draftTask }
        savedResult = nil
        savedBanner.isHidden = true
        cancelButton.title = "Cancel"
        setStatus("Drafting page with \(callbacks.summaryToolTitle())…", isError: false)

        let profile = selectedProfile
        let store = callbacks.makeStore(profile)
        let meeting = self.meeting
        let title = self.meetingTitle
        let filer = self.filer
        let updateMatch = isUpdateMode ? existingPageMatch : nil
        let cachedExisting = existingPageMarkdown

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.draftTask = nil
                self.updateControls()
            }
            let engines = await self.callbacks.summaryEngines()
            guard !Task.isCancelled else { return }

            let mode: KnowledgeBaseFilingRequestMode
            if let updateMatch {
                let existingBody: String
                if let cachedExisting {
                    existingBody = cachedExisting
                } else {
                    let loaded = (try? await store.readPage(
                        id: updateMatch.page.id,
                        maxBytes: KnowledgeBaseFilingCollector.maximumExistingPageBytes
                    )) ?? ""
                    self.existingPageMarkdown = loaded
                    existingBody = loaded
                }
                mode = .update(existing: updateMatch.page, existingMarkdown: existingBody)
            } else {
                mode = .create
            }
            guard !Task.isCancelled else { return }

            let outcome = await filer.draft(
                meeting: meeting,
                title: title,
                mode: mode,
                store: store,
                engines: engines
            )
            guard !Task.isCancelled else { return }

            switch outcome {
            case .drafted(let draft):
                self.applyDraft(draft)
                self.setStatus("Draft ready. Review the path, Markdown, and flags before saving.", isError: false)
            case .failed(let failures):
                let text = failures.isEmpty
                    ? "Could not generate a knowledge base draft."
                    : failures.map(\.description).joined(separator: "\n")
                self.setStatus(text, isError: true)
            case .cancelled:
                self.setStatus("", isError: false)
            }
        }
        draftTask = task
        updateControls()
        return task
    }

    func applyDraft(_ draft: KnowledgeBaseFilingDraft) {
        currentDraft = draft
        relativePathField.stringValue = draft.relativePath
        markdownTextView.string = draft.markdown
        markdownTextView.undoManager?.removeAllActions()
        generateButton.title = "Regenerate Draft"
        renderFlags(draft.flags)
        renderShortSummary(draft.shortSummary)
        updateEditorModeAvailability()
        if !diffScrollView.isHidden {
            refreshDiffView()
        }
        updateControls()
    }

    /// Validates the path and writes the current editor text atomically to the selected KB.
    @discardableResult
    func saveDraft() -> Task<Void, Never>? {
        guard draftTask == nil, saveTask == nil else { return nil }
        let rawPath = relativePathField.stringValue
        guard let validatedPath = KnowledgeBaseFilingReply.validatedMarkdownRelativePath(rawPath) else {
            updateControls()
            setStatus("Enter a valid relative path inside the knowledge base folder.", isError: true)
            return nil
        }
        let body = markdownTextView.string
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            setStatus("The Markdown body cannot be empty.", isError: true)
            return nil
        }
        guard !body.utf8.contains(0) else {
            setStatus(KnowledgeBaseStoreError.containsNUL.localizedDescription, isError: true)
            return nil
        }

        let mode: KnowledgeBasePageDraft.Mode
        if isUpdateMode, let existing = existingPageMatch {
            mode = .update(existingID: existing.page.id)
        } else {
            mode = .create
        }

        let pageDraft = KnowledgeBasePageDraft(relativePath: validatedPath, markdown: body, mode: mode)
        let profile = selectedProfile
        let store = callbacks.makeStore(profile)
        setStatus("Saving to \(profile.displayName)…", isError: false)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.saveTask = nil
                self.updateControls()
            }
            do {
                let result = try await store.writePage(pageDraft)
                guard !Task.isCancelled else { return }
                self.savedResult = result
                self.savedLabel.stringValue = "Saved to \(profile.displayName): \(result.id.rawValue)"
                self.openSavedButton.isEnabled = result.openURL != nil
                self.revealSavedButton.isEnabled = result.openURL != nil
                self.savedBanner.isHidden = false
                self.cancelButton.title = "Done"
                self.setStatus("", isError: false)
                self.callbacks.onSaved(profile, result)
            } catch {
                guard !Task.isCancelled else { return }
                self.setStatus(error.localizedDescription, isError: true)
            }
        }
        saveTask = task
        updateControls()
        return task
    }

    // MARK: Validation & Rendering

    private func validatePathField() -> String? {
        let raw = relativePathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        guard KnowledgeBaseFilingReply.validatedMarkdownRelativePath(raw) != nil else {
            return "Path must be relative inside the vault (no leading '/', '~', '\\', or '..')."
        }
        return nil
    }

    private func updateControls() {
        let busy = isGenerating || isSaving
        knowledgeBasePopUp.isEnabled = !busy && profiles.count > 1
        generateButton.isEnabled = !busy
        stopGenerateButton.isHidden = !isGenerating
        duplicateModeControl.isEnabled = !busy
        relativePathField.isEnabled = !busy
        markdownTextView.isEditable = !busy

        if busy && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            progressIndicator.isHidden = false
            progressIndicator.startAnimation(nil)
        } else {
            progressIndicator.stopAnimation(nil)
            progressIndicator.isHidden = true
        }

        let pathError = validatePathField()
        pathValidationLabel.stringValue = pathError ?? ""
        pathValidationLabel.isHidden = pathError == nil

        let validPath = KnowledgeBaseFilingReply.validatedMarkdownRelativePath(relativePathField.stringValue) != nil
        let nonEmptyBody = !markdownTextView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        saveButton.isEnabled = !busy && validPath && nonEmptyBody
    }

    private func updateEditorModeAvailability() {
        let canDiff = isUpdateMode && existingPageMarkdown != nil
        editorViewControl.isHidden = !canDiff
        if !canDiff {
            editorViewControl.selectedSegment = 0
            showEditorMode(diff: false)
        } else if editorViewControl.selectedSegment == 1 {
            refreshDiffView()
        }
    }

    private func showEditorMode(diff: Bool) {
        markdownScrollView.isHidden = diff
        diffScrollView.isHidden = !diff
        if diff {
            refreshDiffView()
        }
    }

    private func refreshDiffView() {
        let existing = existingPageMarkdown ?? ""
        let lines = KnowledgeBaseLineDiff.diff(old: existing, new: markdownTextView.string)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let attributed = NSMutableAttributedString()
        let addedBg = NSColor.systemGreen.withAlphaComponent(0.14)
        let removedBg = NSColor.systemRed.withAlphaComponent(0.14)

        for (index, line) in lines.enumerated() {
            let suffix = index + 1 < lines.count ? "\n" : ""
            let prefix: String
            var attrs: [NSAttributedString.Key: Any] = [.font: font]
            switch line.kind {
            case .context:
                prefix = "  "
                attrs[.foregroundColor] = NSColor.secondaryLabelColor
            case .removed:
                prefix = "- "
                attrs[.foregroundColor] = NSColor.systemRed
                attrs[.backgroundColor] = removedBg
            case .added:
                prefix = "+ "
                attrs[.foregroundColor] = NSColor.systemGreen
                attrs[.backgroundColor] = addedBg
            }
            attributed.append(NSAttributedString(string: prefix + line.text + suffix, attributes: attrs))
        }
        diffTextView.textStorage?.setAttributedString(attributed)
    }

    private func renderFlags(_ flags: [KnowledgeBaseFilingFlag]) {
        for view in flagsStack.arrangedSubviews {
            flagsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        flagAddButtons = []
        flagsByButton = [:]

        guard !flags.isEmpty else {
            flagsSection.isHidden = true
            return
        }
        flagsSection.isHidden = false
        let existingKnown = callbacks.knownWords()

        for flag in flags {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .firstBaseline
            row.spacing = 8

            let badge = NSTextField(labelWithString: "[\(flag.kind.label)]")
            badge.font = .systemFont(ofSize: 11, weight: .semibold)
            badge.textColor = flag.kind == .contradiction || flag.kind == .disagreement ? .systemOrange : .secondaryLabelColor
            badge.setContentHuggingPriority(.required, for: .horizontal)

            let message = NSTextField(wrappingLabelWithString: flag.message)
            message.font = .systemFont(ofSize: 12)
            message.textColor = .labelColor
            message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            message.setContentHuggingPriority(.defaultLow, for: .horizontal)

            row.addArrangedSubview(badge)
            row.addArrangedSubview(message)

            if let addition = flag.knownWordAddition(), let canonical = flag.suggestedKnownWord {
                let alreadyKnown = existingKnown.says(addition)
                let buttonTitle = alreadyKnown ? "In Known Words" : "Add “\(canonical)” to Known Words"
                let button = NSButton(title: buttonTitle, target: self, action: #selector(addKnownWordFlagClicked(_:)))
                button.bezelStyle = .rounded
                button.controlSize = .small
                button.keyEquivalent = ""
                button.isEnabled = !alreadyKnown
                button.setContentHuggingPriority(.required, for: .horizontal)
                flagsByButton[ObjectIdentifier(button)] = flag
                flagAddButtons.append(button)
                row.addArrangedSubview(button)
            }
            SettingsLayout.add(row, to: flagsStack)
        }
    }

    private func renderShortSummary(_ text: String?) {
        guard let text, !text.isEmpty else {
            shortSummaryLabel.stringValue = ""
            shortSummarySection.isHidden = true
            return
        }
        shortSummaryLabel.stringValue = text
        copyShortSummaryButton.title = "Copy Short Summary"
        shortSummarySection.isHidden = false
    }

    private func setStatus(_ message: String, isError: Bool) {
        statusLabel.textColor = isError ? .systemRed : .secondaryLabelColor
        statusLabel.stringValue = message
        statusLabel.isHidden = message.isEmpty
    }

    private func populateProfilePopUp() {
        knowledgeBasePopUp.removeAllItems()
        for profile in profiles {
            knowledgeBasePopUp.addItem(withTitle: profile.displayName)
        }
        if let index = profiles.firstIndex(where: { $0.id == selectedProfile.id }) {
            knowledgeBasePopUp.selectItem(at: index)
        }
    }

    // MARK: Selectors

    @objc private func knowledgeBaseChanged() {
        let index = knowledgeBasePopUp.indexOfSelectedItem
        guard profiles.indices.contains(index) else { return }
        let next = profiles[index]
        guard next.id != selectedProfile.id else { return }
        selectedProfile = next
        savedResult = nil
        savedBanner.isHidden = true
        currentDraft = nil
        relativePathField.stringValue = ""
        renderFlags([])
        renderShortSummary(nil)
        setStatus("", isError: false)
        runPreflight()
        updateControls()
    }

    @objc private func generateClicked() {
        _ = startDraft()
    }

    @objc private func stopGenerateClicked() {
        draftTask?.cancel()
        draftTask = nil
        setStatus("Drafting stopped.", isError: false)
        updateControls()
    }

    @objc private func checkWordsClicked() {
        preflightTask?.cancel()
        draftTask?.cancel()
        if let window { callbacks.onDismiss(window) }
        callbacks.checkWords(meeting)
    }

    @objc private func openExistingClicked() {
        if let url = existingPageMatch?.page.openURL {
            callbacks.openURL(url)
        }
    }

    @objc private func duplicateModeChanged() {
        if isUpdateMode, let existingPath = existingPageMatch?.page.relativePath {
            relativePathField.stringValue = existingPath
        } else if !isUpdateMode, let existingPath = existingPageMatch?.page.relativePath,
                  relativePathField.stringValue == existingPath {
            relativePathField.stringValue = ""
        }
        updateEditorModeAvailability()
        updateControls()
    }

    @objc private func editorViewChanged() {
        showEditorMode(diff: editorViewControl.selectedSegment == 1)
    }

    @objc private func addKnownWordFlagClicked(_ sender: NSButton) {
        guard let flag = flagsByButton[ObjectIdentifier(sender)],
              let addition = flag.knownWordAddition() else { return }
        do {
            try callbacks.addKnownWord(addition)
            sender.title = "Added ✓"
            sender.isEnabled = false
            setStatus("Added “\(flag.suggestedKnownWord ?? "")” to known-words.md.", isError: false)
        } catch {
            setStatus(error.localizedDescription, isError: true)
        }
    }

    @objc private func copyShortSummaryClicked() {
        let text = shortSummaryLabel.stringValue
        guard !text.isEmpty else { return }
        callbacks.copy(text)
        copyShortSummaryButton.title = "Copied"
    }

    @objc private func openSavedClicked() {
        if let url = savedResult?.openURL {
            callbacks.openURL(url)
        }
    }

    @objc private func revealSavedClicked() {
        if let url = savedResult?.openURL {
            callbacks.showInFinder(url)
        }
    }

    @objc private func cancelClicked() {
        preflightTask?.cancel()
        draftTask?.cancel()
        saveTask?.cancel()
        if let window { callbacks.onDismiss(window) }
    }

    @objc private func saveClicked() {
        _ = saveDraft()
    }

    // MARK: UI Construction

    private func buildUI() {
        guard let contentView = window?.contentView else { return }

        let heading = SettingsLayout.label("Send to Knowledge Base", size: 17)
        heading.font = .systemFont(ofSize: 17, weight: .semibold)
        let meetingSubtitle = SettingsLayout.label(meetingTitle, size: 12, secondary: true)
        for label in [heading, meetingSubtitle] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        let kbLabel = SettingsLayout.label("Destination:", size: 12)
        kbLabel.font = .systemFont(ofSize: 12, weight: .medium)
        kbLabel.setContentHuggingPriority(.required, for: .horizontal)

        knowledgeBasePopUp.target = self
        knowledgeBasePopUp.action = #selector(knowledgeBaseChanged)
        knowledgeBasePopUp.setAccessibilityLabel("Target knowledge base")

        generateButton.bezelStyle = .rounded
        generateButton.keyEquivalent = ""
        generateButton.target = self
        generateButton.action = #selector(generateClicked)

        stopGenerateButton.bezelStyle = .rounded
        stopGenerateButton.controlSize = .small
        stopGenerateButton.keyEquivalent = ""
        stopGenerateButton.isHidden = true
        stopGenerateButton.target = self
        stopGenerateButton.action = #selector(stopGenerateClicked)

        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false
        progressIndicator.isHidden = true

        let controlsSpacer = NSView()
        controlsSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let topControls = NSStackView(views: [kbLabel, knowledgeBasePopUp, controlsSpacer, progressIndicator, stopGenerateButton, generateButton])
        topControls.orientation = .horizontal
        topControls.alignment = .centerY
        topControls.spacing = 8

        let disclosure = SettingsLayout.label(
            "Generate Draft sends this KB’s configured instructions, structure, glossary excerpts, and this meeting’s notes, summary, and transcript excerpt to \(callbacks.summaryToolTitle()). Nothing is written until you click Save to Knowledge Base.",
            size: 11, secondary: true
        )
        disclosure.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        configureBanner(wordReviewBanner, label: wordReviewLabel, controls: [checkWordsButton])
        checkWordsButton.bezelStyle = .rounded
        checkWordsButton.controlSize = .small
        checkWordsButton.keyEquivalent = ""
        checkWordsButton.target = self
        checkWordsButton.action = #selector(checkWordsClicked)
        wordReviewBanner.isHidden = true

        openExistingButton.bezelStyle = .rounded
        openExistingButton.controlSize = .small
        openExistingButton.keyEquivalent = ""
        openExistingButton.target = self
        openExistingButton.action = #selector(openExistingClicked)

        duplicateModeControl.controlSize = .small
        duplicateModeControl.selectedSegment = 0
        duplicateModeControl.target = self
        duplicateModeControl.action = #selector(duplicateModeChanged)
        duplicateModeControl.setAccessibilityLabel("Duplicate handling mode")

        configureBanner(duplicateBanner, label: duplicateLabel, controls: [duplicateModeControl, openExistingButton])
        duplicateBanner.isHidden = true

        let pathTitle = SettingsLayout.label("Target file path:", size: 12)
        pathTitle.font = .systemFont(ofSize: 12, weight: .medium)
        pathTitle.setContentHuggingPriority(.required, for: .horizontal)

        relativePathField.placeholderString = "e.g. Meetings/2026-12-10-topic.md"
        relativePathField.usesSingleLineMode = true
        relativePathField.cell?.isScrollable = true
        relativePathField.lineBreakMode = .byTruncatingMiddle
        relativePathField.delegate = self
        relativePathField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        relativePathField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        relativePathField.setAccessibilityLabel("Target relative path")

        let pathRow = NSStackView(views: [pathTitle, relativePathField])
        pathRow.orientation = .horizontal
        pathRow.alignment = .centerY
        pathRow.spacing = 8

        pathValidationLabel.font = .systemFont(ofSize: 11)
        pathValidationLabel.textColor = .systemRed
        pathValidationLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathValidationLabel.isHidden = true

        let editorLabel = SettingsLayout.label("Markdown preview & editor", size: 12)
        editorLabel.font = .systemFont(ofSize: 12, weight: .medium)
        editorViewControl.controlSize = .small
        editorViewControl.selectedSegment = 0
        editorViewControl.target = self
        editorViewControl.action = #selector(editorViewChanged)
        editorViewControl.isHidden = true
        editorViewControl.setAccessibilityLabel("Editor or diff view")

        let editorHeaderSpacer = NSView()
        editorHeaderSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let editorHeader = NSStackView(views: [editorLabel, editorHeaderSpacer, editorViewControl])
        editorHeader.orientation = .horizontal
        editorHeader.alignment = .centerY
        editorHeader.spacing = 8

        configureTextView(markdownTextView, editable: true, label: "Draft Markdown")
        markdownTextView.delegate = self
        markdownScrollView.borderType = .bezelBorder
        markdownScrollView.hasVerticalScroller = true
        markdownScrollView.autohidesScrollers = true

        configureTextView(diffTextView, editable: false, label: "Diff against existing page")
        diffScrollView.borderType = .bezelBorder
        diffScrollView.hasVerticalScroller = true
        diffScrollView.autohidesScrollers = true
        diffScrollView.isHidden = true

        let editorContainer = NSView()
        editorContainer.translatesAutoresizingMaskIntoConstraints = false
        for child in [markdownScrollView, diffScrollView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            editorContainer.addSubview(child)
            NSLayoutConstraint.activate([
                child.topAnchor.constraint(equalTo: editorContainer.topAnchor),
                child.leadingAnchor.constraint(equalTo: editorContainer.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: editorContainer.trailingAnchor),
                child.bottomAnchor.constraint(equalTo: editorContainer.bottomAnchor),
            ])
        }
        editorContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 190).isActive = true

        configureSectionBox(flagsSection, title: "Review flags", body: flagsStack)
        flagsSection.isHidden = true

        shortSummaryLabel.font = .systemFont(ofSize: 12)
        shortSummaryLabel.textColor = .labelColor
        shortSummaryLabel.isSelectable = true
        shortSummaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        copyShortSummaryButton.bezelStyle = .rounded
        copyShortSummaryButton.controlSize = .small
        copyShortSummaryButton.keyEquivalent = ""
        copyShortSummaryButton.target = self
        copyShortSummaryButton.action = #selector(copyShortSummaryClicked)

        let shortRow = NSStackView(views: [shortSummaryLabel, copyShortSummaryButton])
        shortRow.orientation = .horizontal
        shortRow.alignment = .centerY
        shortRow.spacing = 8
        configureSectionBox(shortSummarySection, title: "Short summary", body: shortRow)
        shortSummarySection.isHidden = true

        openSavedButton.bezelStyle = .rounded
        openSavedButton.controlSize = .small
        openSavedButton.keyEquivalent = ""
        openSavedButton.target = self
        openSavedButton.action = #selector(openSavedClicked)

        revealSavedButton.bezelStyle = .rounded
        revealSavedButton.controlSize = .small
        revealSavedButton.keyEquivalent = ""
        revealSavedButton.target = self
        revealSavedButton.action = #selector(revealSavedClicked)

        configureBanner(savedBanner, label: savedLabel, controls: [openSavedButton, revealSavedButton])
        savedBanner.isHidden = true

        let mainStack = NSStackView(views: [
            heading,
            meetingSubtitle,
            topControls,
            disclosure,
            wordReviewBanner,
            duplicateBanner,
            pathRow,
            pathValidationLabel,
            editorHeader,
            editorContainer,
            flagsSection,
            shortSummarySection,
            savedBanner,
        ])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 8
        mainStack.setCustomSpacing(2, after: heading)
        mainStack.setCustomSpacing(10, after: meetingSubtitle)

        for fullWidth in [heading, meetingSubtitle, topControls, disclosure, wordReviewBanner, duplicateBanner,
                          pathRow, pathValidationLabel, editorHeader, editorContainer,
                          flagsSection, shortSummarySection, savedBanner] {
            fullWidth.translatesAutoresizingMaskIntoConstraints = false
            fullWidth.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
        }
        editorContainer.setContentHuggingPriority(.defaultLow, for: .vertical)
        editorContainer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusLabel.isHidden = true

        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = ""
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)

        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = ""
        saveButton.target = self
        saveButton.action = #selector(saveClicked)

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [statusLabel, footerSpacer, cancelButton, saveButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footer.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 14, right: 20)

        let divider = NSBox()
        divider.boxType = .separator

        for child in [mainStack, divider, footer] {
            child.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(child)
        }
        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 16),
            mainStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            mainStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            mainStack.bottomAnchor.constraint(equalTo: divider.topAnchor, constant: -12),
            divider.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
    }

    private func configureBanner(_ box: NSBox, label: NSTextField, controls: [NSView]) {
        box.boxType = .custom
        box.cornerRadius = 8
        box.borderWidth = 0.5
        box.borderColor = .separatorColor
        box.fillColor = .controlBackgroundColor
        box.contentViewMargins = NSSize(width: 10, height: 8)

        label.font = .systemFont(ofSize: 12)
        label.textColor = .labelColor
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [label] + controls)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        box.contentView?.addSubview(row)
        if let container = box.contentView {
            NSLayoutConstraint.activate([
                row.topAnchor.constraint(equalTo: container.topAnchor),
                row.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                row.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                row.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }
    }

    private func configureSectionBox(_ box: NSBox, title: String, body: NSView) {
        box.boxType = .custom
        box.cornerRadius = 8
        box.borderWidth = 0.5
        box.borderColor = .separatorColor
        box.fillColor = .controlBackgroundColor
        box.contentViewMargins = NSSize(width: 10, height: 8)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [titleLabel, body])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        body.translatesAutoresizingMaskIntoConstraints = false
        box.contentView?.addSubview(stack)
        if let container = box.contentView {
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: container.topAnchor),
                stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                body.widthAnchor.constraint(equalTo: stack.widthAnchor),
            ])
        }
    }

    private func configureTextView(_ textView: NSTextView, editable: Bool, label: String) {
        textView.isEditable = editable
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = editable
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel(label)
    }
}
