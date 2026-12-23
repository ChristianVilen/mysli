import AppKit
import Carbon.HIToolbox

@MainActor
final class MeetingTypedNotesView: NSView {
    let session: MeetingTypedNotesSession
    /// Set by the meeting viewer so clicking a recording timestamp jumps to that spot in the transcript.
    /// Nil in the floating panel, where timestamps stay plain labels.
    var onTimestampClick: ((TimeInterval) -> Void)? {
        didSet { render() }
    }
    /// Set by the floating panel while recording/paused to capture a screenshot directly into notes.
    var onSnapScreenshot: (() -> Void)? {
        didSet { updateActionButtons() }
    }
    /// Set by the floating panel while recording/paused to show the one-click Pin moment button.
    var showsPinButton = false {
        didSet { updateActionButtons() }
    }
    /// Off in the floating panel, where the drawer has its own background.
    var drawsBackground = true { didSet { needsDisplay = true } }
    /// Fired whenever the number of non-empty notes or screenshots changes.
    var onContentCountChanged: ((Int) -> Void)?
    /// Fires when a note row comes or goes, so `keyViews` changed.
    var onRowsChanged: (() -> Void)?
    /// The controls and the notes in reading order, for Tab.
    var keyViews: [NSView] {
        [pinButton, snapButton] + stack.arrangedSubviews.compactMap { $0 as? MeetingNoteRowView }.flatMap(\.keyViews)
            + [retry, reload, update]
    }
    private(set) var isDropTargeted = false
    var isFindBarVisible: Bool { scroll.isFindBarVisible }
    let findClient = MultiTextViewFinderClient()
    private let requestUpdate: () -> Void
    private let confirmReload: @MainActor (NSWindow) -> Bool
    private let announce: @MainActor (String, NSAccessibilityPriorityLevel) -> Void
    private let stack = NSStackView()
    private let scroll = NSScrollView()
    private let emptyHint = NSTextField.makeLabel(size: 13, color: .tertiaryLabelColor)
    private lazy var pinButton = MeetingPanelButton(target: self, action: #selector(pinMomentClicked))
    private lazy var snapButton = MeetingPanelButton(target: self, action: #selector(snapScreenshotClicked))
    private let textFinder = NSTextFinder()
    private let saveLabel = NSTextField.makeWrappingLabel(size: 11, color: .secondaryLabelColor)
    private let summaryLabel = NSTextField.makeWrappingLabel(size: 11, color: .secondaryLabelColor)
    private lazy var retry = NSButton(title: "Retry save", target: self, action: #selector(retrySave))
    private lazy var reload = NSButton(title: "Reload saved notes", target: self, action: #selector(reloadSaved))
    private lazy var saveFixes = NSStackView(views: [retry, reload])
    private lazy var update = NSButton(title: "Update summary", target: self, action: #selector(updateSummary))
    /// Keeps a row that leaves the session: text undo actions point at its editor, so undo can
    /// bring it back. Only a reload, which clears undo, removes rows.
    private var rows: [UUID: MeetingNoteRowView] = [:]
    private let thumbnails: MeetingScreenshotThumbnails
    private var focusedEntry: UUID?

    init(session: MeetingTypedNotesSession, requestUpdate: @escaping () -> Void,
         confirmReload: @escaping @MainActor (NSWindow) -> Bool = MeetingTypedNotesView.confirmReload,
         announce: @escaping @MainActor (String, NSAccessibilityPriorityLevel) -> Void = MeetingControlsPanel.postAnnouncement) {
        self.session = session
        self.requestUpdate = requestUpdate
        self.confirmReload = confirmReload
        self.announce = announce
        thumbnails = MeetingScreenshotThumbnails(store: MeetingScreenshotStore(meeting: session.meeting))
        super.init(frame: NSRect(x: 0, y: 0, width: 460, height: 330))
        registerForDraggedTypes([.png, .tiff, .fileURL])
        wantsLayer = true
        layer?.masksToBounds = true
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        let document = NotesDocumentView()
        document.onDrop = { [weak self] in self?.dropImage(from: $0) ?? false }
        document.onClick = { [weak self] in self?.focusEndOfNotes() }
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 12),
            // Not equal: in an area taller than the notes, an equal pin stretches the first row.
            stack.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor, constant: -12)
        ])
        let documentFitsNotes = document.heightAnchor.constraint(equalToConstant: 0)
        // Below the priority that lets the scroll area take the free height.
        documentFitsNotes.priority = NSLayoutConstraint.Priority(1)
        documentFitsNotes.isActive = true
        scroll.documentView = document
        scroll.frame = NSRect(x: 0, y: 0, width: 444, height: 220)
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.findBarPosition = .aboveContent
        scroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        findClient.bind(
            fallbackView: { [weak self] in self ?? NSView() },
            index: { [weak self] in self?.findIndex ?? MultiTextViewFindIndex(sections: []) },
            textView: { [weak self] in self?.editor(for: $0) },
            focused: { [weak self] in
                guard let editor = self?.focusedEditor() else { return nil }
                return (editor.entryID, editor.selectedRange())
            },
            visible: { [weak self] in self?.visibleEntryIDs() ?? [] },
            scrollToMatch: { [weak self] entryID, localRange in
                self?.scrollToMatch(entryID: entryID, localRange: localRange)
            }
        )
        textFinder.client = findClient
        textFinder.findBarContainer = scroll
        textFinder.isIncrementalSearchingEnabled = true
        let title = NSTextField.makeLabel(size: 13, weight: .semibold)
        title.stringValue = session.meeting.title
        title.toolTip = session.meeting.title
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)

        pinButton.configure(
            symbol: MeetingPanelSymbol(name: "bookmark.fill", size: 11),
            copy: MeetingPanelCopy.Button(title: "Pin", label: "Pin current moment",
                                          tooltip: "Drop a timestamped bookmark into your notes"))
        snapButton.configure(
            symbol: MeetingPanelSymbol(name: "camera.viewfinder", size: 11),
            copy: MeetingPanelCopy.Button(title: "Snap", label: "Snap screenshot to notes",
                                          tooltip: "Capture a screenshot directly into your notes"))
        let headerActions = NSStackView(views: [pinButton, snapButton])
        headerActions.orientation = .horizontal
        headerActions.spacing = 6
        headerActions.detachesHiddenViews = true
        let header = NSStackView(views: [title, headerActions])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8

        emptyHint.stringValue = "Type a note, or paste / drop a screenshot…"
        emptyHint.translatesAutoresizingMaskIntoConstraints = false
        emptyHint.setAccessibilityElement(false)
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 10
        scroll.layer?.cornerCurve = .continuous
        scroll.addSubview(emptyHint)
        NSLayoutConstraint.activate([
            emptyHint.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 16),
            emptyHint.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 34),
            emptyHint.trailingAnchor.constraint(lessThanOrEqualTo: scroll.trailingAnchor, constant: -16),
        ])

        let footer = makeFooter()
        let outer = NSStackView(views: [header, scroll, footer])
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 6
        outer.setCustomSpacing(8, after: scroll)
        outer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outer)
        NSLayoutConstraint.activate([
            outer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            outer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            outer.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            outer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            header.widthAnchor.constraint(equalTo: outer.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: outer.widthAnchor),
            footer.widthAnchor.constraint(equalTo: outer.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            document.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor)
        ])
        updateActionButtons()
        // `onChange` has one subscriber, so a second view of a session would take it from this
        // one. `MeetingNotesHosting` keeps one view per meeting and moves it.
        session.onChange = { [weak self] in self?.render() }
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func makeFooter() -> NSView {
        saveFixes.spacing = 8
        let status = NSStackView(views: [saveLabel, summaryLabel, saveFixes])
        status.orientation = .vertical
        status.alignment = .leading
        status.distribution = .fill
        status.spacing = 2
        status.setCustomSpacing(6, after: summaryLabel)
        for label in [saveLabel, summaryLabel] {
            label.maximumNumberOfLines = 3
            label.cell?.truncatesLastVisibleLine = true
            label.allowsExpansionToolTips = true
            // Below the window's own size priority, so a long message wraps instead of
            // widening the window.
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        update.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        update.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            saveLabel.widthAnchor.constraint(equalTo: status.widthAnchor),
            summaryLabel.widthAnchor.constraint(equalTo: status.widthAnchor)
        ])
        let footer = NSStackView(views: [status, update])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 12
        footer.distribution = .fill
        return footer
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let accepted = NoteRowTextView.acceptsImage(from: sender.draggingPasteboard)
        setDropTargeted(accepted)
        return accepted ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        setDropTargeted(false)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        setDropTargeted(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        setDropTargeted(false)
        return dropImage(from: sender.draggingPasteboard)
    }

    private func setDropTargeted(_ targeted: Bool) {
        guard isDropTargeted != targeted else { return }
        isDropTargeted = targeted
        if targeted {
            scroll.layer?.borderWidth = 2
            scroll.layer?.borderColor = NSColor(srgbRed: 0.22, green: 0.91, blue: 1.0, alpha: 0.78).cgColor
            scroll.layer?.backgroundColor = NSColor(srgbRed: 0.39, green: 0.56, blue: 1.0, alpha: 0.08).cgColor
        } else {
            scroll.layer?.borderWidth = 0
            scroll.layer?.borderColor = nil
            scroll.layer?.backgroundColor = nil
        }
    }

    private func updateActionButtons() {
        pinButton.isHidden = !showsPinButton
        snapButton.isHidden = onSnapScreenshot == nil
    }

    @objc private func pinMomentClicked() {
        let id = session.appendPinnedMoment()
        scrollToMatch(entryID: id, localRange: NSRange(location: 0, length: 0))
    }

    @objc private func snapScreenshotClicked() {
        onSnapScreenshot?()
    }

    @discardableResult
    func dropImage(from board: NSPasteboard) -> Bool {
        let focused = window?.firstResponder as? NoteRowTextView
        let last = session.entries.last.flatMap { rows[$0.id]?.editor }
        return (focused ?? last)?.dropImage(from: board) ?? false
    }

    override func draw(_ dirtyRect: NSRect) {
        guard drawsBackground else { return }
        MeetingControlsPanel.Colors.drawer.setFill()
        dirtyRect.fill()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let editor = window?.firstResponder as? NoteRowTextView, rows[editor.entryID]?.editor === editor {
            focusedEntry = editor.entryID
        }
        super.viewWillMove(toWindow: newWindow)
    }

    func focus() {
        let editor = focusedEntry.flatMap { rows[$0]?.editor } ?? session.entries.first.flatMap { rows[$0.id]?.editor }
        if let editor { window?.makeFirstResponder(editor) }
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

    var findIndex: MultiTextViewFindIndex<UUID> {
        MultiTextViewFindIndex(sections: session.entries.map { ($0.id, $0.text) })
    }

    func editor(for entryID: UUID) -> NoteRowTextView? {
        rows[entryID]?.editor
    }

    func focusedEditor() -> NoteRowTextView? {
        if let editor = window?.firstResponder as? NoteRowTextView, rows[editor.entryID]?.editor === editor {
            return editor
        }
        return focusedEntry.flatMap { rows[$0]?.editor }
    }

    func scrollToMatch(entryID: UUID, localRange: NSRange) {
        guard let row = rows[entryID] else { return }
        layoutSubtreeIfNeeded()
        if let document = scroll.documentView {
            let rect = row.convert(row.bounds, to: document)
            scroll.contentView.scrollToVisible(rect)
        }
        row.editor.scrollRangeToVisible(localRange)
    }

    func visibleEntryIDs() -> Set<UUID> {
        guard let document = scroll.documentView else { return [] }
        let visible = scroll.documentVisibleRect
        var ids: Set<UUID> = []
        for entry in session.entries {
            guard let row = rows[entry.id] else { continue }
            if row.convert(row.bounds, to: document).intersects(visible) {
                ids.insert(entry.id)
            }
        }
        return ids
    }

    func clearSearchHighlight() {
        for row in rows.values {
            let length = (row.editor.string as NSString).length
            guard length > 0 else { continue }
            row.editor.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
        }
    }

    @discardableResult
    func highlightFirstMatch(for term: String, locale: Locale = .current) -> NSRange? {
        clearSearchHighlight()
        for entry in session.entries {
            guard let row = rows[entry.id],
                  let range = MeetingSearch.firstMatchRange(for: term, in: row.editor.string, locale: locale) else {
                continue
            }
            row.editor.layoutManager?.addTemporaryAttribute(
                .backgroundColor,
                value: NSColor.findHighlightColor,
                forCharacterRange: range
            )
            scrollToMatch(entryID: entry.id, localRange: range)
            row.editor.showFindIndicator(for: range)
            return range
        }
        return nil
    }

    /// A click in the empty area below the rows continues the last note.
    private func focusEndOfNotes() {
        guard let editor = session.entries.last.flatMap({ rows[$0.id]?.editor }) else { return }
        window?.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
    }

    private func noteFindStringWillChange() {
        if scroll.isFindBarVisible { textFinder.noteClientStringWillChange() }
    }

    private func render() {
        let ids = Set(session.entries.map(\.id))
        var rowsChanged = false
        for view in stack.arrangedSubviews {
            guard let row = view as? MeetingNoteRowView, !ids.contains(row.editor.entryID) else { continue }
            rowsChanged = true
            stack.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        for (index, entry) in session.entries.enumerated() {
            let row: MeetingNoteRowView
            if let existing = rows[entry.id] { row = existing }
            else {
                row = MeetingNoteRowView(editor: makeEditor(entry), thumbnails: thumbnails)
                rows[entry.id] = row
            }
            row.onTimestampClick = onTimestampClick
            if index >= stack.arrangedSubviews.count || stack.arrangedSubviews[index] !== row {
                rowsChanged = true
                stack.insertArrangedSubview(row, at: index)
                row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            row.show(entry, imageProblem: session.imageProblem.flatMap { $0.entryID == entry.id ? $0.message : nil })
        }
        let count = session.contentCount
        emptyHint.isHidden = count > 0
        onContentCountChanged?(count)
        saveLabel.stringValue = session.saveError.map { "Not saved. " + $0 } ?? "Saved to notes.md"
        summaryLabel.stringValue = session.summaryMessage
        saveFixes.isHidden = session.saveError == nil
        update.isEnabled = session.canUpdateSummary
        if rowsChanged { onRowsChanged?() }
    }

    private func makeEditor(_ entry: MeetingNoteEntry) -> NoteRowTextView {
        let editor = NoteRowTextView(entryID: entry.id)
        editor.editingUndo = session.undoManager
        editor.string = entry.text
        editor.onEdit = { [weak self, weak editor] in
            guard let self, let editor else { return }
            self.noteFindStringWillChange()
            editor.invalidateIntrinsicContentSize()
            self.session.updateEntry(id: editor.entryID, text: editor.string)
        }
        editor.font = .systemFont(ofSize: 15)
        editor.isRichText = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.isVerticallyResizable = true
        editor.textContainer?.widthTracksTextView = true
        editor.onNewRow = { [weak self, weak editor] in
            guard let self, let editor else { return }
            self.noteFindStringWillChange()
            editor.breakUndoCoalescing()
            guard let next = self.session.splitEntry(id: entry.id, selection: editor.selectedRange()) else { return }
            self.window?.makeFirstResponder(self.rows[next]?.editor)
        }
        editor.onImage = { [weak self] data in
            guard let self else { return }
            try self.session.addScreenshot(data, to: entry.id)
        }
        editor.onImageFailure = { [weak self] error in
            guard let self else { return }
            NSSound.beep()
            self.announce(self.session.showImageProblem(error, on: entry.id), .high)
        }
        return editor
    }

    @objc private func retrySave() { session.save() }
    @objc private func reloadSaved() {
        guard let window, confirmReload(window) else { return }
        noteFindStringWillChange()
        session.reloadSavedNotes()
        if session.saveError == nil {
            let ids = Set(session.entries.map(\.id))
            rows = rows.filter { ids.contains($0.key) }
        }
    }
    private static func confirmReload(_ window: NSWindow) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Replace your draft with the saved notes?"
        alert.informativeText = "Copy any text you want to keep first."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Reload saved notes")
        return alert.runModal() == .alertSecondButtonReturn
    }
    @objc private func updateSummary() { if session.canUpdateSummary { requestUpdate() } }
}

private final class MeetingNoteRowView: NSStackView {
    let editor: NoteRowTextView
    var onTimestampClick: ((TimeInterval) -> Void)?
    var keyViews: [NSView] { [timeButton, editor] }
    private let timeLabel = NSTextField.makeLabel(size: 11, color: .secondaryLabelColor)
    private lazy var timeButton: NSButton = {
        let button = NSButton(title: "", target: self, action: #selector(timestampClicked))
        button.isBordered = false
        button.setButtonType(.momentaryChange)
        button.toolTip = "Jump to transcript"
        return button
    }()
    private var recordingTime: TimeInterval?
    private let images = NSStackView()
    private let imageProblem = NSTextField.makeWrappingLabel(size: 11, color: .systemRed)
    private let thumbnails: MeetingScreenshotThumbnails
    private var attachmentNames: [String] = []

    init(editor: NoteRowTextView, thumbnails: MeetingScreenshotThumbnails) {
        self.editor = editor
        self.thumbnails = thumbnails
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        timeButton.isHidden = true
        images.orientation = .vertical
        images.alignment = .leading
        images.spacing = 6
        images.isHidden = true
        imageProblem.isHidden = true
        for view in [timeLabel, timeButton, editor, images, imageProblem] as [NSView] { addArrangedSubview(view) }
        NSLayoutConstraint.activate([
            editor.widthAnchor.constraint(equalTo: widthAnchor),
            editor.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
            images.widthAnchor.constraint(equalTo: widthAnchor),
            imageProblem.widthAnchor.constraint(equalTo: widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ entry: MeetingNoteEntry, imageProblem problem: String?) {
        if case .recording(let position) = entry.time, onTimestampClick != nil {
            if recordingTime != position || timeButton.isHidden {
                recordingTime = position
                timeLabel.isHidden = true
                timeButton.isHidden = false
                let label = entry.time.label
                timeButton.attributedTitle = NSAttributedString(
                    string: label,
                    attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                        .foregroundColor: NSColor.linkColor,
                    ]
                )
                timeButton.setAccessibilityLabel("Jump to \(label) in transcript")
            }
        } else {
            recordingTime = nil
            timeLabel.stringValue = entry.time.label
            timeLabel.isHidden = false
            timeButton.isHidden = true
        }
        imageProblem.show(problem)
        if editor.string != entry.text { editor.replaceFromSession(entry.text) }
        guard attachmentNames != entry.attachments else { return }
        attachmentNames = entry.attachments
        for image in images.arrangedSubviews { images.removeArrangedSubview(image); image.removeFromSuperview() }
        for name in attachmentNames {
            guard let thumbnail = thumbnails.thumbnail(named: name) else { continue }
            let image = NSImageView(image: thumbnail)
            image.imageScaling = .scaleProportionallyDown
            image.setAccessibilityLabel("Screenshot")
            images.addArrangedSubview(image)
            image.widthAnchor.constraint(lessThanOrEqualTo: images.widthAnchor).isActive = true
            image.heightAnchor.constraint(equalToConstant: 140).isActive = true
        }
        images.isHidden = images.arrangedSubviews.isEmpty
    }

    @objc private func timestampClicked() {
        if let recordingTime { onTimestampClick?(recordingTime) }
    }
}

private final class NotesDocumentView: NSView {
    override var isFlipped: Bool { true }
    var onDrop: ((NSPasteboard) -> Bool)?
    var onClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) { onClick?() }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.png, .tiff, .fileURL])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        NoteRowTextView.acceptsImage(from: sender.draggingPasteboard) ? .copy : []
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDrop?(sender.draggingPasteboard) ?? false
    }
}

final class NoteRowTextView: NSTextView, NSTextStorageDelegate {
    let entryID: UUID
    var onNewRow: (() -> Void)?
    var onImage: ((MeetingScreenshot) throws -> Void)?
    var onImageFailure: ((Error) -> Void)?
    var onEdit: (() -> Void)?
    private var isReplacing = false
    private let pasteboard: () -> NSPasteboard
    var editingUndo: UndoManager?
    override var undoManager: UndoManager? { editingUndo }

    init(entryID: UUID, pasteboard: @escaping () -> NSPasteboard = { .general }) {
        self.entryID = entryID
        self.pasteboard = pasteboard
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(containerSize: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        textStorage?.delegate = self
        registerForDraggedTypes([.png, .tiff, .fileURL])
        setAccessibilityLabel("Meeting note")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        if !isReplacing && editedMask.contains(.editedCharacters) { onEdit?() }
    }

    func replaceFromSession(_ text: String) {
        isReplacing = true
        string = text
        isReplacing = false
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: NSSize {
        guard let layoutManager, let textContainer else { return NSSize(width: NSView.noIntrinsicMetric, height: 24) }
        layoutManager.ensureLayout(for: textContainer)
        return NSSize(width: NSView.noIntrinsicMetric, height: max(24, ceil(layoutManager.usedRect(for: textContainer).height + textContainerInset.height * 2)))
    }

    override func keyDown(with event: NSEvent) {
        if Int(event.keyCode) == kVK_Return && !event.modifierFlags.contains(.shift) { onNewRow?(); return }
        super.keyDown(with: event)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        // AppKit disables Paste for image-only clipboards in a plain-text view.
        if item.action == #selector(paste(_:)), isEditable,
           pasteboard().availableType(from: [.png, .tiff]) != nil {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    override func paste(_ sender: Any?) {
        if pasteImage(from: pasteboard()) { return }
        super.paste(sender)
    }
    @discardableResult
    func pasteImage(from pasteboard: NSPasteboard) -> Bool {
        guard let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) else { return false }
        _ = addImage { try MeetingScreenshot.decode(data) }
        return true
    }
    private func addImage(_ screenshot: () throws -> MeetingScreenshot) -> Bool {
        do {
            try onImage?(screenshot())
            return true
        } catch {
            onImageFailure?(error)
            return false
        }
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        Self.acceptsImage(from: sender.draggingPasteboard) ? .copy : []
    }
    static func acceptsImage(from board: NSPasteboard) -> Bool {
        let types = board.types ?? []
        return types.contains(.png) || types.contains(.tiff) || types.contains(.fileURL)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropImage(from: sender.draggingPasteboard)
    }
    @discardableResult
    func dropImage(from board: NSPasteboard) -> Bool {
        if pasteImage(from: board) { return true }
        guard let url = NSURL(from: board) as URL?, url.isFileURL else { return false }
        return addImage { try MeetingScreenshot.read(from: url) }
    }
}

#if DEBUG
extension MeetingTypedNotesView {
    func showSampleNotesOnly() {
        unregisterDraggedTypes()
        scroll.documentView?.unregisterDraggedTypes()
        for row in rows.values {
            row.editor.isEditable = false
            row.editor.unregisterDraggedTypes()
            row.editor.onImage = nil
            row.editor.onNewRow = nil
        }
    }
}
#endif
