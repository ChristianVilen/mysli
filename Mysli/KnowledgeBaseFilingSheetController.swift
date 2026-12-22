import Cocoa

/// Native preview, edit, diff, and approval sheet for filing a finished meeting into a local knowledge base.
/// Never writes anything until the user clicks "Save to Knowledge Base".
/// Uses zero window-local key equivalents; Edit shortcuts route through `StatusMenu.applicationMenu()`.
@MainActor
final class KnowledgeBaseFilingSheetController: NSWindowController, NSTextFieldDelegate, NSTextViewDelegate {
    struct Callbacks {
        var summaryEngines: @MainActor () async -> [SummaryEngine]
        var summaryTool: () -> SummaryTool
        var knownWords: () -> KnownWordsList
        var addKnownWord: (KnownWordAddition) throws -> Void
        var makeStore: (KnowledgeBaseProfile) -> any KnowledgeBaseStore
        var checkWords: (MeetingFolder) -> Void
        var openURL: (URL) -> Void
        var showInFinder: (URL) -> Void
        var copy: (String) -> Void
        var onSaved: @MainActor (KnowledgeBaseProfile, KnowledgeBaseWriteResult) -> Void
        var onDismiss: @MainActor (NSWindow) -> Void
        var askToDiscard: DiscardChangesAlert.Ask = DiscardChangesAlert.show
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
    lazy var reloadPageButton = makeButton("Load Page Again", small: true, action: #selector(reloadPageClicked))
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
    /// The whole text of the matched page, as this sheet last read or wrote it. Nil when Mysli
    /// cannot merge into the page.
    private(set) var existingPageMarkdown: String?
    /// The last page that this sheet saved outside the matched page, so that a second save updates it.
    private var savedPage: (path: String, markdown: String)?
    private(set) var currentDraft: KnowledgeBaseFilingDraft?
    private(set) var savedResult: KnowledgeBaseWriteResult?
    private var flagsByButton: [ObjectIdentifier: KnowledgeBaseFilingFlag] = [:]
    /// The path and text that Mysli last put in the fields, or saved. Anything else is the user's.
    private var startingPath = ""
    private var startingMarkdown = ""
    private var isAskingToDiscard = false

    private(set) var preflightTask: Task<Void, Never>?
    private(set) var draftTask: Task<Void, Never>?
    private(set) var saveTask: Task<Void, Never>?
    private var reloadTask: Task<Void, Never>?

    var isGenerating: Bool { draftTask != nil }
    var isSaving: Bool { saveTask != nil }
    var isUpdateMode: Bool { existingPageMarkdown != nil && duplicateModeControl.selectedSegment == 0 }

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
        reloadTask?.cancel()
        reloadTask = nil
    }

    override func cancelOperation(_ sender: Any?) {
        cancelClicked()
    }

    /// Escape closes the sheet while the path field or Markdown editor has focus;
    /// otherwise AppKit text views consume cancelOperation: for word completion.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === relativePathField,
              commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        cancelClicked()
        return true
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard textView === markdownTextView,
              commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        cancelClicked()
        return true
    }

    // MARK: Delegate Hooks

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === relativePathField else { return }
        markEditedAfterSave()
        updateEditorModeAvailability()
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
        savedPage = nil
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
            var existingPage: Result<String, KnowledgeBaseStoreError>?
            if let top = result.duplicates.first {
                existingPage = await Self.readForMerge(top.page.id, from: store)
            }
            guard !Task.isCancelled, self.selectedProfile.id == profile.id else { return }
            self.preflightResult = result
            self.applyPreflight(result, existingPage: existingPage)
            self.preflightTask = nil
        }
        preflightTask = task
        return task
    }

    /// The whole page, or why Mysli cannot merge into it.
    private static func readForMerge(_ id: KnowledgeBasePageID,
                                     from store: any KnowledgeBaseStore) async -> Result<String, KnowledgeBaseStoreError> {
        guard LocalMarkdownKnowledgeBase.writableRelativePath(id.rawValue) != nil else {
            return .failure(.invalidPath(id.rawValue))
        }
        do {
            return .success(try await store.readWholePage(id: id, maxBytes: KnowledgeBaseFilingCollector.maximumExistingPageBytes))
        } catch {
            return .failure(error as? KnowledgeBaseStoreError ?? .pageUnreadable)
        }
    }

    private func applyPreflight(_ result: KnowledgeBaseFilingPreflight, existingPage: Result<String, KnowledgeBaseStoreError>?) {
        if result.openWordQuestionCount > 0 {
            let count = result.openWordQuestionCount
            let noun = count == 1 ? "word question" : "word questions"
            wordReviewLabel.stringValue = "This meeting has \(count) unanswered \(noun). Fixing names and terms first keeps your knowledge base cleaner."
            wordReviewBanner.isHidden = false
        } else {
            wordReviewBanner.isHidden = true
        }

        if let top = result.duplicates.first, let existingPage {
            existingPageMatch = top
            duplicateBanner.isHidden = false
            openExistingButton.isEnabled = top.page.openURL != nil
            switch existingPage {
            case .success(let markdown): allowMerge(into: top, markdown: markdown)
            case .failure(let problem): refuseMerge(into: top, because: problem)
            }
        } else {
            existingPageMatch = nil
            existingPageMarkdown = nil
            duplicateBanner.isHidden = true
        }
        updateEditorModeAvailability()
        updateControls()
    }

    private func allowMerge(into match: KnowledgeBaseDuplicateMatch, markdown: String) {
        existingPageMarkdown = markdown
        duplicateLabel.stringValue = Self.found(match) + " \(Bundle.main.appName) will not overwrite it without your approval."
        duplicateModeControl.setEnabled(true, forSegment: 0)
        duplicateModeControl.selectedSegment = 0
        if relativePathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fillPath(match.page.relativePath)
        }
    }

    private func refuseMerge(into match: KnowledgeBaseDuplicateMatch, because problem: KnowledgeBaseStoreError) {
        Log.knowledgeBase.notice("Offered no merge into an existing page: \(problem.logReason)")
        existingPageMarkdown = nil
        let reason = switch problem {
        case .pageTooLarge(let maxBytes): "it is larger than \(maxBytes / 1024) KB"
        case .pageMissing: "it is no longer there"
        case .invalidPath: "\(Bundle.main.appName) does not write to its path"
        default: "\(Bundle.main.appName) could not read it"
        }
        duplicateLabel.stringValue = Self.found(match) + " You cannot merge into this page, because \(reason)."
        duplicateModeControl.setEnabled(false, forSegment: 0)
        duplicateModeControl.selectedSegment = 1
        // The path of a page that is gone is free again.
        if problem != .pageMissing, relativePathField.stringValue == match.page.relativePath {
            fillPath("")
        }
    }

    private func fillPath(_ path: String) {
        relativePathField.stringValue = path
        startingPath = path
    }

    private func fillMarkdown(_ markdown: String) {
        markdownTextView.string = markdown
        markdownTextView.undoManager?.removeAllActions()
        startingMarkdown = markdown
    }

    private static func found(_ match: KnowledgeBaseDuplicateMatch) -> String {
        let reason = switch match.reason {
        case .exactKey: "Matches this meeting’s ID"
        case .sameDateAndTitle: "Matches date and title"
        }
        return "Existing page found: \(match.page.relativePath) (\(reason))."
    }

    /// Generates an AI draft using the selected KB's conventions/skills. Awaits any in-flight pre-flight
    /// first so duplicate detection is settled before choosing create vs update mode.
    @discardableResult
    func startDraft() -> Task<Void, Never> {
        if let draftTask { return draftTask }
        markEditedAfterSave()
        setStatus("Drafting page with \(callbacks.summaryTool().title)…", isError: false)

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
            if self.isUpdateMode, let match = self.existingPageMatch, let markdown = self.existingPageMarkdown {
                // A save from this sheet can make the page longer than the page that it read.
                let limit = KnowledgeBaseFilingCollector.maximumExistingPageBytes
                guard markdown.utf8.count <= limit else {
                    let problem = KnowledgeBaseStoreError.pageTooLarge(maxBytes: limit)
                    Log.knowledgeBase.notice("Did not draft a knowledge base page: \(problem.logReason)")
                    self.setStatus("\(problem.localizedDescription) Edit it here, or choose File as New.", isError: true)
                    return
                }
                mode = .update(existing: match.page, existingMarkdown: markdown)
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
                Log.knowledgeBase.error("Could not draft a knowledge base page: \(failures.logSummary)")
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
        fillPath(draft.relativePath)
        fillMarkdown(draft.markdown)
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
        guard draftTask == nil, saveTask == nil, reloadTask == nil else { return nil }
        guard let validatedPath = LocalMarkdownKnowledgeBase.writableRelativePath(relativePathField.stringValue) else {
            updateControls()
            refuseSave(Self.pathRule, reason: "the path is not allowed")
            return nil
        }
        let path = relativePathField.stringValue
        let body = markdownTextView.string
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            refuseSave("The Markdown body cannot be empty.", reason: "the text is empty")
            return nil
        }
        guard !body.utf8.contains(0) else {
            let problem = KnowledgeBaseStoreError.containsNUL
            refuseSave(problem.localizedDescription, reason: problem.logReason)
            return nil
        }

        let mode: KnowledgeBasePageDraft.Mode = if let replaced = replacedMarkdown(at: validatedPath) {
            .update(existingID: KnowledgeBasePageID(validatedPath), readMarkdown: replaced)
        } else {
            .create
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
                Log.knowledgeBase.notice("Saved a knowledge base page (\(mode == .create ? "new" : "update", privacy: .public), \(body.utf8.count) bytes)")
                guard !Task.isCancelled else { return }
                self.setReplacedMarkdown(body, at: validatedPath)
                self.startingPath = path
                self.startingMarkdown = body
                self.updateEditorModeAvailability()
                self.savedResult = result
                self.savedLabel.stringValue = "Saved to \(profile.displayName): \(result.id.rawValue)"
                self.openSavedButton.isEnabled = result.openURL != nil
                self.revealSavedButton.isEnabled = result.openURL != nil
                self.savedBanner.isHidden = false
                self.cancelButton.title = "Done"
                self.setStatus("", isError: false)
                self.callbacks.onSaved(profile, result)
            } catch {
                let failure = error as? KnowledgeBaseStoreError
                self.refuseSave(error.localizedDescription, reason: failure?.logReason ?? "\(ErrorTag(error))")
                self.reloadPageButton.isHidden = ![.pageChanged, .pageMissing, .pageUnreadable].contains(failure)
            }
        }
        saveTask = task
        updateControls()
        return task
    }

    private func refuseSave(_ message: String, reason: LogMessage) {
        Log.knowledgeBase.error("Did not save a knowledge base page: \(reason)")
        setStatus(message, isError: true)
    }

    /// Reads the page at the target path again, after a save found that it changed. The draft in the
    /// editor stays, and the diff shows what a save replaces now.
    @discardableResult
    func reloadPage() -> Task<Void, Never>? {
        guard draftTask == nil, saveTask == nil, reloadTask == nil,
              let path = LocalMarkdownKnowledgeBase.writableRelativePath(relativePathField.stringValue),
              replacedMarkdown(at: path) != nil else { return nil }
        let store = callbacks.makeStore(selectedProfile)
        setStatus("Loading the page…", isError: false)

        let task = Task { @MainActor [weak self] in
            let page = await Self.readForMerge(KnowledgeBasePageID(path), from: store)
            guard let self, !Task.isCancelled else { return }
            self.reloadTask = nil
            switch page {
            case .success(let markdown):
                self.setReplacedMarkdown(markdown, at: path)
                self.updateEditorModeAvailability()
                self.editorViewControl.selectedSegment = 1
                self.showEditorMode(diff: true)
                self.setStatus("The diff shows what a save replaces now."
                               + (self.isUpdateMode ? " To merge the new text, generate the draft again." : ""), isError: false)
            case .failure(let problem):
                if self.isUpdateMode, let match = self.existingPageMatch {
                    self.refuseMerge(into: match, because: problem)
                } else {
                    self.savedPage = nil
                }
                self.updateEditorModeAvailability()
                self.setStatus(problem.localizedDescription + " Save the draft as a new page.", isError: true)
            }
            self.updateControls()
        }
        reloadTask = task
        updateControls()
        return task
    }

    /// The text that a save to `path` replaces. Nil means that a save makes a new page.
    private func replacedMarkdown(at path: String) -> String? {
        if existingPageMarkdown != nil, path == existingPageMatch?.page.relativePath {
            return isUpdateMode ? existingPageMarkdown : nil
        }
        return savedPage?.path == path ? savedPage?.markdown : nil
    }

    private func setReplacedMarkdown(_ markdown: String, at path: String) {
        if existingPageMarkdown != nil, path == existingPageMatch?.page.relativePath {
            existingPageMarkdown = markdown
        } else {
            savedPage = (path, markdown)
        }
    }

    // MARK: Validation & Rendering

    private static let pathRule = "Use a path inside the knowledge base that ends in .md or .markdown. No part of it can start with a dot."

    private func resetDraftState() {
        savedResult = nil
        savedBanner.isHidden = true
        currentDraft = nil
        fillPath("")
        fillMarkdown("")
        generateButton.title = "Generate Draft"
        cancelButton.title = "Cancel"
        renderFlags([])
        renderShortSummary(nil)
        setStatus("", isError: false)
    }

    private func updateControls() {
        let busy = isGenerating || isSaving || reloadTask != nil
        knowledgeBasePopUp.isEnabled = !busy && profiles.count > 1
        generateButton.isEnabled = !busy && callbacks.summaryTool() != .appleOnDevice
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

        let rawPath = relativePathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let validPath = LocalMarkdownKnowledgeBase.writableRelativePath(rawPath) != nil
        let showPathError = !rawPath.isEmpty && !validPath
        pathValidationLabel.stringValue = showPathError ? Self.pathRule : ""
        pathValidationLabel.isHidden = !showPathError

        let nonEmptyBody = !markdownTextView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        saveButton.isEnabled = !busy && validPath && nonEmptyBody
    }

    private func updateEditorModeAvailability() {
        let canDiff = diffBase != nil
        editorViewControl.isHidden = !canDiff
        if !canDiff {
            editorViewControl.selectedSegment = 0
            showEditorMode(diff: false)
        } else if editorViewControl.selectedSegment == 1 {
            refreshDiffView()
        }
    }

    /// A merge with a changed path still compares with the matched page.
    private var diffBase: String? {
        LocalMarkdownKnowledgeBase.writableRelativePath(relativePathField.stringValue).flatMap(replacedMarkdown)
            ?? (isUpdateMode ? existingPageMarkdown : nil)
    }

    private func showEditorMode(diff: Bool) {
        markdownScrollView.isHidden = diff
        diffScrollView.isHidden = !diff
        if diff {
            refreshDiffView()
        }
    }

    private func refreshDiffView() {
        let rendered = Self.attributedDiff(old: diffBase ?? "", new: markdownTextView.string)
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

            if let addition = flag.knownWordAddition {
                let alreadyKnown = existingKnown.says(addition)
                let buttonTitle = alreadyKnown ? "In Known Words" : "Add “\(Self.text(of: addition))” to Known Words"
                let button = makeButton(buttonTitle, small: true, action: #selector(addKnownWordFlagClicked(_:)))
                button.isEnabled = !alreadyKnown
                button.toolTip = Self.ordinaryNote(for: addition) ?? buttonTitle
                // Below the priority that keeps the window size, so that long words do not widen the sheet.
                button.setContentCompressionResistancePriority(.dragThatCannotResizeWindow, for: .horizontal)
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

    private static func text(of addition: KnownWordAddition) -> String {
        switch addition.kind {
        case .replacement(let heard, let right, _): "\(heard.text) → \(right)"
        case .correctAsHeard(let word): word.text
        }
    }

    private static func ordinaryNote(for addition: KnownWordAddition) -> String? {
        guard case .replacement(let heard, _, confirmed: false) = addition.kind else { return nil }
        return WordReviewCopy.ordinaryNote(heard.text)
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
        reloadPageButton.isHidden = true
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
        closeUnlessTheUserKeepsEditing { [weak self] in
            guard let self else { return }
            callbacks.checkWords(meeting)
        }
    }

    @objc private func openExistingClicked() {
        if let url = existingPageMatch?.page.openURL { callbacks.openURL(url) }
    }

    @objc private func duplicateModeChanged() {
        if isUpdateMode, let existingPath = existingPageMatch?.page.relativePath {
            fillPath(existingPath)
        } else if !isUpdateMode, let existingPath = existingPageMatch?.page.relativePath,
                  relativePathField.stringValue == existingPath {
            fillPath("")
        }
        updateEditorModeAvailability()
        updateControls()
    }

    @objc private func editorViewChanged() {
        showEditorMode(diff: editorViewControl.selectedSegment == 1)
    }

    @objc private func addKnownWordFlagClicked(_ sender: NSButton) {
        guard let flag = flagsByButton[ObjectIdentifier(sender)],
              let addition = flag.knownWordAddition else { return }
        do {
            try callbacks.addKnownWord(addition)
            sender.title = "Added"
            sender.isEnabled = false
            setStatus(["Added “\(Self.text(of: addition))” to known-words.md.", Self.ordinaryNote(for: addition)]
                .compactMap(\.self).joined(separator: " "), isError: false)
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
        closeUnlessTheUserKeepsEditing()
    }

    private func closeUnlessTheUserKeepsEditing(then: (@MainActor () -> Void)? = nil) {
        guard let window, !isAskingToDiscard else { return }
        let close = { @MainActor [weak self] in
            guard let self else { return }
            cancelTasks()
            callbacks.onDismiss(window)
            then?()
        }
        guard relativePathField.stringValue != startingPath || markdownTextView.string != startingMarkdown else {
            close()
            return
        }
        isAskingToDiscard = true
        callbacks.askToDiscard(window, "Your changes to the page text and path are lost.") { [weak self] discard in
            self?.isAskingToDiscard = false
            if discard { close() }
        }
    }

    @objc private func saveClicked() { _ = saveDraft() }

    @objc private func reloadPageClicked() { _ = reloadPage() }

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

        let tool = callbacks.summaryTool()
        let disclosureText = tool == .appleOnDevice
            ? SummaryFailure.unsupportedOnDevice(.knowledgeBaseDraft).description
            : "Generate Draft sends this KB’s configured instructions, structure, meetings folder, and glossary excerpts, the page to merge into, and this meeting’s title, date, folder name, notes, summary, and transcript excerpt to \(tool.title). Nothing is written until you click Save to Knowledge Base."
        let disclosure = SettingsLayout.label(disclosureText, size: 11, secondary: true)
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

        let pathRow = horizontalRow([pathTitle, relativePathField])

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
        reloadPageButton.isHidden = true

        let footer = horizontalRow([statusLabel, reloadPageButton, flexSpacer(), cancelButton, saveButton])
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
