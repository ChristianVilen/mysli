import Cocoa

/// Native preview, edit, diff, and approval sheet for filing a finished meeting into a local knowledge base.
/// Never writes anything until the user clicks "Save to Knowledge Base".
/// Uses zero window-local key equivalents; Edit shortcuts route through `StatusMenu.applicationMenu()`.
@MainActor
final class KnowledgeBaseFilingSheetController: NSWindowController, NSTextFieldDelegate, NSTextViewDelegate {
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
    lazy var generateButton = makeButton("Generate Draft", action: #selector(generateClicked))
    lazy var stopGenerateButton = makeButton("Stop", small: true, action: #selector(stopGenerateClicked))
    let progressIndicator = NSProgressIndicator()

    let wordReviewBanner = NSBox()
    let wordReviewLabel = NSTextField(wrappingLabelWithString: "")
    lazy var checkWordsButton = makeButton("Check Words First", small: true, action: #selector(checkWordsClicked))

    let duplicateBanner = NSBox()
    let duplicateLabel = NSTextField(wrappingLabelWithString: "")
    lazy var openExistingButton = makeButton("Open Existing", small: true, action: #selector(openExistingClicked))
    let duplicateModeControl = NSSegmentedControl(labels: ["Draft Update / Merge", "File as New"],
                                                  trackingMode: .selectOne, target: nil, action: nil)

    let pathTitleLabel = SettingsLayout.label("Target file path:", size: 12)
    let relativePathField = NSTextField()
    let pathValidationLabel = NSTextField(wrappingLabelWithString: "")

    let editorViewControl = NSSegmentedControl(labels: ["Edit Markdown", "Diff vs Existing"],
                                               trackingMode: .selectOne, target: nil, action: nil)
    let markdownScrollView = NSTextView.scrollableTextView()
    let markdownTextView: NSTextView
    let diffScrollView = NSTextView.scrollableTextView()
    let diffTextView: NSTextView

    let flagsSection = NSBox()
    let flagsStack = SettingsLayout.stack(spacing: 6)
    private var flagsScrollHeightConstraint: NSLayoutConstraint?
    private(set) var flagAddButtons: [NSButton] = []

    let shortSummarySection = NSBox()
    let shortSummaryLabel = NSTextField(wrappingLabelWithString: "")
    lazy var copyShortSummaryButton = makeButton("Copy Short Summary", small: true, action: #selector(copyShortSummaryClicked))

    let savedBanner = NSBox()
    let savedLabel = NSTextField(wrappingLabelWithString: "")
    lazy var openSavedButton = makeButton("Open File", small: true, action: #selector(openSavedClicked))
    lazy var revealSavedButton = makeButton("Reveal in Finder", small: true, action: #selector(revealSavedClicked))

    let statusLabel = NSTextField(wrappingLabelWithString: "")
    lazy var cancelButton = makeButton("Cancel", action: #selector(cancelClicked))
    lazy var saveButton = makeButton("Save to Knowledge Base", action: #selector(saveClicked))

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
    var isUpdateMode: Bool { existingPageMatch != nil && duplicateModeControl.selectedSegment == 0 }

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
        cancelTasks()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func focusInitialResponder() {
        window?.makeFirstResponder(generateButton)
    }

    func cancelTasks() {
        preflightTask?.cancel()
        preflightTask = nil
        draftTask?.cancel()
        draftTask = nil
        saveTask?.cancel()
        saveTask = nil
    }

    override func cancelOperation(_ sender: Any?) {
        cancelClicked()
    }

    // MARK: Delegate Hooks

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === relativePathField else { return }
        markEditedAfterSave()
        updateControls()
    }

    func textDidChange(_ notification: Notification) {
        guard (notification.object as? NSTextView) === markdownTextView else { return }
        markEditedAfterSave()
        if !diffScrollView.isHidden {
            refreshDiffView()
        }
        updateControls()
    }

    private func markEditedAfterSave() {
        guard savedResult != nil else { return }
        savedResult = nil
        savedBanner.isHidden = true
        cancelButton.title = "Cancel"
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
            case .exactKey: reasonText = "Matches this meeting’s ID"
            case .sameDateAndTitle: reasonText = "Matches date and title"
            }
            duplicateLabel.stringValue = "Existing page found: \(top.page.relativePath) (\(reasonText)). Mysli will not overwrite it without your approval."
            duplicateBanner.isHidden = false
            duplicateModeControl.selectedSegment = 0
            openExistingButton.title = top.page.openURL?.isFileURL == false ? "Open in Browser" : "Open Existing"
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

    /// Generates an AI draft using the selected KB's conventions/skills. Awaits any in-flight pre-flight
    /// first so duplicate detection is settled before choosing create vs update mode.
    @discardableResult
    func startDraft() -> Task<Void, Never> {
        if let draftTask { return draftTask }
        markEditedAfterSave()
        setStatus("Drafting page with \(callbacks.summaryToolTitle())…", isError: false)

        let profile = selectedProfile
        let store = callbacks.makeStore(profile)
        let meeting = self.meeting
        let title = self.meetingTitle
        let filer = self.filer

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.draftTask = nil
                self.updateControls()
            }
            if let pendingPreflight = self.preflightTask {
                await pendingPreflight.value
                guard !Task.isCancelled, self.selectedProfile.id == profile.id else { return }
            }

            let mode: KnowledgeBaseFilingRequestMode
            if self.isUpdateMode, let match = self.existingPageMatch {
                mode = .update(existing: match.page, existingMarkdown: self.existingPageMarkdown ?? "")
            } else {
                mode = .create
            }

            let engines = await self.callbacks.summaryEngines()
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

    /// Validates the target path/title and writes the current editor text to the selected KB.
    @discardableResult
    func saveDraft() -> Task<Void, Never>? {
        guard draftTask == nil, saveTask == nil else { return nil }
        guard let validatedTarget = validatedTarget(for: relativePathField.stringValue) else {
            updateControls()
            setStatus(selectedProfile.kind.isCloud
                ? "Enter a page title before saving."
                : "Enter a valid relative path inside the knowledge base folder.", isError: true)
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

        // Only emit `.update(existingID:)` when still targeting the matched existing page.
        let mode: KnowledgeBasePageDraft.Mode
        if isUpdateMode, let existing = existingPageMatch,
           validatedTarget == existing.page.relativePath || (selectedProfile.kind.isCloud && validatedTarget == existing.page.title) {
            mode = .update(existingID: existing.page.id)
        } else {
            mode = .create
        }

        let pageDraft = KnowledgeBasePageDraft(relativePath: validatedTarget, markdown: body, mode: mode)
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
                let isFileURL = result.openURL?.isFileURL == true
                self.openSavedButton.title = isFileURL ? "Open File" : "Open in Browser"
                self.openSavedButton.isEnabled = result.openURL != nil
                self.revealSavedButton.isHidden = !isFileURL
                self.revealSavedButton.isEnabled = isFileURL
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

    private func validatedTarget(for raw: String) -> String? {
        if selectedProfile.kind.isCloud {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.utf8.contains(0) else { return nil }
            return trimmed
        }
        return KnowledgeBaseFilingReply.validatedMarkdownRelativePath(raw)
    }

    // MARK: Validation & Rendering

    private func resetDraftState() {
        savedResult = nil
        savedBanner.isHidden = true
        currentDraft = nil
        relativePathField.stringValue = ""
        markdownTextView.string = ""
        markdownTextView.undoManager?.removeAllActions()
        generateButton.title = "Generate Draft"
        cancelButton.title = "Cancel"
        renderFlags([])
        renderShortSummary(nil)
        setStatus("", isError: false)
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

        let isCloud = selectedProfile.kind.isCloud
        pathTitleLabel.stringValue = isCloud ? "Target page title:" : "Target file path:"
        relativePathField.placeholderString = isCloud ? "e.g. 2026-12-20 Weekly Sync" : "e.g. Meetings/2026-12-10-topic.md"
        relativePathField.setAccessibilityLabel(isCloud ? "Target page title" : "Target relative path")

        let rawPath = relativePathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let validPath = validatedTarget(for: rawPath) != nil
        let showPathError = !rawPath.isEmpty && !validPath
        pathValidationLabel.stringValue = showPathError
            ? (isCloud
                ? "Page title cannot be empty or contain invalid characters."
                : "Path must be relative inside the vault (no leading '/', '~', '\\', or '..').")
            : ""
        pathValidationLabel.isHidden = !showPathError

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
        let rendered = Self.attributedDiff(old: existingPageMarkdown ?? "", new: markdownTextView.string)
        diffTextView.textStorage?.setAttributedString(rendered)
    }

    private static func attributedDiff(old: String, new: String) -> NSAttributedString {
        let lines = KnowledgeBaseLineDiff.diff(old: old, new: new)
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
        return attributed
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
                let button = makeButton(buttonTitle, small: true, action: #selector(addKnownWordFlagClicked(_:)))
                button.isEnabled = !alreadyKnown
                button.setContentHuggingPriority(.required, for: .horizontal)
                flagsByButton[ObjectIdentifier(button)] = flag
                flagAddButtons.append(button)
                row.addArrangedSubview(button)
            }
            SettingsLayout.add(row, to: flagsStack)
        }
        // Bound flags list height so many flags scroll cleanly instead of crushing the Markdown editor.
        flagsScrollHeightConstraint?.constant = min(CGFloat(flags.count) * 28 + 8, 128)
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
        resetDraftState()
        runPreflight()
        updateControls()
    }

    @objc private func generateClicked() { _ = startDraft() }

    @objc private func stopGenerateClicked() {
        draftTask?.cancel()
        draftTask = nil
        setStatus("Drafting stopped.", isError: false)
        updateControls()
    }

    @objc private func checkWordsClicked() {
        cancelTasks()
        if let window { callbacks.onDismiss(window) }
        callbacks.checkWords(meeting)
    }

    @objc private func openExistingClicked() {
        if let url = existingPageMatch?.page.openURL { callbacks.openURL(url) }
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
        if let url = savedResult?.openURL { callbacks.openURL(url) }
    }

    @objc private func revealSavedClicked() {
        if let url = savedResult?.openURL { callbacks.showInFinder(url) }
    }

    @objc private func cancelClicked() {
        cancelTasks()
        if let window { callbacks.onDismiss(window) }
    }

    @objc private func saveClicked() { _ = saveDraft() }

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

        stopGenerateButton.isHidden = true
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false
        progressIndicator.isHidden = true

        let topControls = horizontalRow([kbLabel, knowledgeBasePopUp, flexSpacer(), progressIndicator, stopGenerateButton, generateButton])

        let disclosure = SettingsLayout.label(
            "Generate Draft sends this KB’s configured instructions, structure, glossary excerpts, and this meeting’s notes, summary, and transcript excerpt to \(callbacks.summaryToolTitle()). Nothing is written until you click Save to Knowledge Base.",
            size: 11, secondary: true
        )
        disclosure.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        configureBanner(wordReviewBanner, label: wordReviewLabel, controls: [checkWordsButton], stacked: false)
        wordReviewBanner.isHidden = true

        duplicateModeControl.controlSize = .small
        duplicateModeControl.selectedSegment = 0
        duplicateModeControl.target = self
        duplicateModeControl.action = #selector(duplicateModeChanged)
        duplicateModeControl.setAccessibilityLabel("Duplicate handling mode")
        configureBanner(duplicateBanner, label: duplicateLabel, controls: [duplicateModeControl, openExistingButton], stacked: true)
        duplicateBanner.isHidden = true

        pathTitleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        pathTitleLabel.setContentHuggingPriority(.required, for: .horizontal)

        relativePathField.placeholderString = "e.g. Meetings/2026-12-10-topic.md"
        relativePathField.usesSingleLineMode = true
        relativePathField.cell?.isScrollable = true
        relativePathField.lineBreakMode = .byTruncatingMiddle
        relativePathField.delegate = self
        relativePathField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        relativePathField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        relativePathField.setAccessibilityLabel("Target relative path")

        let pathRow = horizontalRow([pathTitleLabel, relativePathField])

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
        let editorHeader = horizontalRow([editorLabel, flexSpacer(), editorViewControl])

        configureEditorScroll(markdownScrollView, textView: markdownTextView, editable: true, label: "Draft Markdown")
        markdownTextView.delegate = self
        configureEditorScroll(diffScrollView, textView: diffTextView, editable: false, label: "Diff against existing page")
        diffScrollView.isHidden = true

        let editorContainer = NSView()
        editorContainer.translatesAutoresizingMaskIntoConstraints = false
        for child in [markdownScrollView, diffScrollView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            editorContainer.addSubview(child)
            pinEdges(child, to: editorContainer)
        }
        editorContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 190).isActive = true

        let flagsScroll = SettingsLayout.scroll(flagsStack)
        flagsScroll.translatesAutoresizingMaskIntoConstraints = false
        let flagsHeight = flagsScroll.heightAnchor.constraint(equalToConstant: 56)
        flagsHeight.priority = .defaultHigh
        flagsHeight.isActive = true
        flagsScrollHeightConstraint = flagsHeight
        configureSectionBox(flagsSection, title: "Review flags", body: flagsScroll)
        flagsSection.isHidden = true

        shortSummaryLabel.font = .systemFont(ofSize: 12)
        shortSummaryLabel.textColor = .labelColor
        shortSummaryLabel.isSelectable = true
        shortSummaryLabel.maximumNumberOfLines = 4
        shortSummaryLabel.lineBreakMode = .byTruncatingTail
        shortSummaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        configureSectionBox(shortSummarySection, title: "Short summary", body: horizontalRow([shortSummaryLabel, copyShortSummaryButton]))
        shortSummarySection.isHidden = true

        configureBanner(savedBanner, label: savedLabel, controls: [openSavedButton, revealSavedButton], stacked: false)
        savedBanner.isHidden = true

        let sections: [NSView] = [
            heading, meetingSubtitle, topControls, disclosure,
            wordReviewBanner, duplicateBanner,
            pathRow, pathValidationLabel,
            editorHeader, editorContainer,
            flagsSection, shortSummarySection, savedBanner,
        ]
        let mainStack = NSStackView(views: sections)
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 8
        mainStack.setCustomSpacing(2, after: heading)
        mainStack.setCustomSpacing(10, after: meetingSubtitle)
        for view in sections {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
        }
        editorContainer.setContentHuggingPriority(.defaultLow, for: .vertical)
        editorContainer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusLabel.isHidden = true

        let footer = horizontalRow([statusLabel, flexSpacer(), cancelButton, saveButton])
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

    // MARK: Small Layout Helpers

    private func makeButton(_ title: String, small: Bool = false, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        if small { button.controlSize = .small }
        button.keyEquivalent = ""
        return button
    }

    private func flexSpacer() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return view
    }

    private func horizontalRow(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.detachesHiddenViews = true
        return row
    }

    private func configureCard(_ box: NSBox) {
        box.boxType = .custom
        box.cornerRadius = 8
        box.borderWidth = 0.5
        box.borderColor = .separatorColor
        box.fillColor = .controlBackgroundColor
        box.contentViewMargins = NSSize(width: 10, height: 8)
    }

    private func pinEdges(_ child: NSView, to container: NSView) {
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: container.topAnchor),
            child.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            child.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    private func configureBanner(_ box: NSBox, label: NSTextField, controls: [NSView], stacked: Bool) {
        configureCard(box)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .labelColor
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let inner: NSStackView
        if stacked {
            let actions = horizontalRow(controls + [flexSpacer()])
            inner = NSStackView(views: [label, actions])
            inner.orientation = .vertical
            inner.alignment = .leading
            inner.spacing = 6
            label.widthAnchor.constraint(equalTo: inner.widthAnchor).isActive = true
        } else {
            inner = horizontalRow([label] + controls)
        }
        inner.translatesAutoresizingMaskIntoConstraints = false
        if let container = box.contentView {
            container.addSubview(inner)
            pinEdges(inner, to: container)
        }
    }

    private func configureSectionBox(_ box: NSBox, title: String, body: NSView) {
        configureCard(box)
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [titleLabel, body])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        body.translatesAutoresizingMaskIntoConstraints = false
        if let container = box.contentView {
            container.addSubview(stack)
            pinEdges(stack, to: container)
            body.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    private func configureEditorScroll(_ scroll: NSScrollView, textView: NSTextView, editable: Bool, label: String) {
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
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
