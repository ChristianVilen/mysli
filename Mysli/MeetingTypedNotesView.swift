import AppKit
import Carbon.HIToolbox

@MainActor
final class MeetingTypedNotesView: NSView {
    let session: MeetingTypedNotesSession
    /// Set by the meeting viewer so clicking a recording timestamp jumps to that spot in the transcript.
    /// Nil in the floating panel, where timestamps stay plain labels.
    var onTimestampClick: ((TimeInterval) -> Void)? {
        didSet { updateTimestampActions() }
    }
    var isFindBarVisible: Bool { scroll.isFindBarVisible }
    private let requestUpdate: () -> Void
    private let confirmReload: @MainActor (NSWindow) -> Bool
    private let announce: @MainActor (String, NSAccessibilityPriorityLevel) -> Void
    private let stack = NSStackView()
    private let scroll = NSScrollView()
    private let textFinder = NSTextFinder()
    private let findClient = NotesTextFinderClient()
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
        findClient.owner = self
        textFinder.client = findClient
        textFinder.findBarContainer = scroll
        textFinder.isIncrementalSearchingEnabled = true
        let title = NSTextField.makeLabel(size: 13, weight: .semibold)
        title.stringValue = session.meeting.title
        title.toolTip = session.meeting.title
        let footer = makeFooter()
        let outer = NSStackView(views: [title, scroll, footer])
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
            title.widthAnchor.constraint(lessThanOrEqualTo: outer.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: outer.widthAnchor),
            footer.widthAnchor.constraint(equalTo: outer.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            document.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor)
        ])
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
        NoteRowTextView.acceptsImage(from: sender.draggingPasteboard) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropImage(from: sender.draggingPasteboard)
    }

    @discardableResult
    func dropImage(from board: NSPasteboard) -> Bool {
        let focused = window?.firstResponder as? NoteRowTextView
        let last = session.entries.last.flatMap { rows[$0.id]?.editor }
        return (focused ?? last)?.dropImage(from: board) ?? false
    }

    override func draw(_ dirtyRect: NSRect) {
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
        textFinder.performAction(.showFindInterface)
    }

    func hideFindBar() {
        guard scroll.isFindBarVisible else { return }
        textFinder.performAction(.hideFindInterface)
        scroll.isFindBarVisible = false
    }

    fileprivate var findIndex: MeetingNotesFindIndex {
        MeetingNotesFindIndex(entries: session.entries)
    }

    fileprivate func editor(for entryID: UUID) -> NoteRowTextView? {
        rows[entryID]?.editor
    }

    fileprivate func focusedEditor() -> NoteRowTextView? {
        if let editor = window?.firstResponder as? NoteRowTextView, rows[editor.entryID]?.editor === editor {
            return editor
        }
        return focusedEntry.flatMap { rows[$0]?.editor }
    }

    fileprivate func scrollToMatch(entryID: UUID, localRange: NSRange) {
        guard let row = rows[entryID] else { return }
        layoutSubtreeIfNeeded()
        if let document = scroll.documentView {
            let rect = row.convert(row.bounds, to: document)
            scroll.contentView.scrollToVisible(rect)
        }
        row.editor.scrollRangeToVisible(localRange)
    }

    fileprivate func visibleEntryIDs() -> Set<UUID> {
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
            layoutSubtreeIfNeeded()
            row.editor.layoutManager?.addTemporaryAttribute(
                .backgroundColor,
                value: NSColor.findHighlightColor,
                forCharacterRange: range
            )
            if let document = scroll.documentView {
                let rect = row.convert(row.bounds, to: document)
                scroll.contentView.scrollToVisible(rect)
            }
            row.editor.scrollRangeToVisible(range)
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

    private func updateTimestampActions() {
        let handler = onTimestampClick
        for entry in session.entries {
            guard let row = rows[entry.id] else { continue }
            row.onTimestampClick = handler
            row.show(entry, imageProblem: session.imageProblem.flatMap { $0.entryID == entry.id ? $0.message : nil })
        }
    }

    private func render() {
        if scroll.isFindBarVisible { textFinder.noteClientStringWillChange() }
        let ids = Set(session.entries.map(\.id))
        for view in stack.arrangedSubviews {
            guard let row = view as? MeetingNoteRowView, !ids.contains(row.editor.entryID) else { continue }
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
                stack.insertArrangedSubview(row, at: index)
                row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            row.show(entry, imageProblem: session.imageProblem.flatMap { $0.entryID == entry.id ? $0.message : nil })
        }
        saveLabel.stringValue = session.saveError.map { "Not saved. " + $0 } ?? "Saved to notes.md"
        summaryLabel.stringValue = session.summaryMessage
        saveFixes.isHidden = session.saveError == nil
        update.isEnabled = session.canUpdateSummary
    }

    private func makeEditor(_ entry: MeetingNoteEntry) -> NoteRowTextView {
        let editor = NoteRowTextView(entryID: entry.id)
        editor.editingUndo = session.undoManager
        editor.string = entry.text
        editor.onEdit = { [weak self, weak editor] in
            guard let self, let editor else { return }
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
            recordingTime = position
            timeLabel.isHidden = true
            timeButton.isHidden = false
            timeButton.attributedTitle = NSAttributedString(
                string: entry.time.label,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                    .foregroundColor: NSColor.linkColor,
                ]
            )
            timeButton.setAccessibilityLabel("Jump to \(entry.time.label) in transcript")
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

/// Maps the separate note-row editors into one contiguous character space for `NSTextFinder`.
struct MeetingNotesFindIndex: Equatable {
    struct Segment: Equatable {
        let entryID: UUID
        let range: NSRange
        let text: String
    }

    let segments: [Segment]
    let totalLength: Int

    init(entries: [MeetingNoteEntry]) {
        var segments: [Segment] = []
        var offset = 0
        for entry in entries {
            let length = (entry.text as NSString).length
            guard length > 0 else { continue }
            segments.append(Segment(entryID: entry.id, range: NSRange(location: offset, length: length), text: entry.text))
            offset += length
        }
        self.segments = segments
        self.totalLength = offset
    }

    func segment(at characterIndex: Int) -> Segment? {
        segments.first { NSLocationInRange(characterIndex, $0.range) }
    }

    func localRange(for range: NSRange) -> (entryID: UUID, range: NSRange)? {
        guard let segment = segment(at: range.location) else { return nil }
        let localLocation = range.location - segment.range.location
        let maxLength = segment.range.length - localLocation
        let localLength = min(range.length, max(0, maxLength))
        return (segment.entryID, NSRange(location: localLocation, length: localLength))
    }

    func globalRange(for entryID: UUID, localRange: NSRange) -> NSRange? {
        guard let segment = segments.first(where: { $0.entryID == entryID }) else { return nil }
        let clampedLocation = min(max(0, localRange.location), segment.range.length)
        let clampedLength = min(max(0, localRange.length), segment.range.length - clampedLocation)
        return NSRange(location: segment.range.location + clampedLocation, length: clampedLength)
    }
}

@MainActor
private final class NotesTextFinderClient: NSObject, NSTextFinderClient {
    weak var owner: MeetingTypedNotesView?

    var isSelectable: Bool { true }
    var isEditable: Bool { false }
    var allowsMultipleSelection: Bool { false }

    func stringLength() -> Int {
        owner?.findIndex.totalLength ?? 0
    }

    func string(at characterIndex: Int, effectiveRange outRange: NSRangePointer,
                endsWithSearchBoundary outFlag: UnsafeMutablePointer<ObjCBool>) -> String {
        outFlag.pointee = true
        guard let segment = owner?.findIndex.segment(at: characterIndex) else {
            outRange.pointee = NSRange(location: characterIndex, length: 0)
            return ""
        }
        outRange.pointee = segment.range
        return segment.text
    }

    var firstSelectedRange: NSRange {
        guard let owner, let editor = owner.focusedEditor() else { return NSRange(location: 0, length: 0) }
        return owner.findIndex.globalRange(for: editor.entryID, localRange: editor.selectedRange())
            ?? NSRange(location: 0, length: 0)
    }

    var selectedRanges: [NSValue] {
        get { [NSValue(range: firstSelectedRange)] }
        set {
            guard let owner, let range = newValue.first?.rangeValue,
                  let local = owner.findIndex.localRange(for: range),
                  let editor = owner.editor(for: local.entryID) else { return }
            editor.setSelectedRange(local.range)
        }
    }

    func scrollRangeToVisible(_ range: NSRange) {
        guard let owner, let local = owner.findIndex.localRange(for: range) else { return }
        owner.scrollToMatch(entryID: local.entryID, localRange: local.range)
    }

    var visibleCharacterRanges: [NSValue] {
        guard let owner else { return [] }
        let visibleIDs = owner.visibleEntryIDs()
        return owner.findIndex.segments
            .filter { visibleIDs.contains($0.entryID) }
            .map { NSValue(range: $0.range) }
    }

    func contentView(at index: Int, effectiveCharacterRange outRange: NSRangePointer) -> NSView {
        guard let owner, let segment = owner.findIndex.segment(at: index),
              let editor = owner.editor(for: segment.entryID) else {
            outRange.pointee = NSRange(location: index, length: 0)
            return owner ?? NSView()
        }
        outRange.pointee = segment.range
        return editor
    }

    func rects(forCharacterRange range: NSRange) -> [NSValue]? {
        guard let owner, let local = owner.findIndex.localRange(for: range),
              let editor = owner.editor(for: local.entryID),
              let layoutManager = editor.layoutManager, let textContainer = editor.textContainer else { return nil }
        layoutManager.ensureLayout(for: textContainer)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: local.range, actualCharacterRange: nil)
        var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        rect.origin.x += editor.textContainerOrigin.x
        rect.origin.y += editor.textContainerOrigin.y
        return [NSValue(rect: rect)]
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
