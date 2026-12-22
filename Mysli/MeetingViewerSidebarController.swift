import AppKit

/// The sidebar of the meeting viewer: the meetings list, and (when enabled) a switcher to
/// `MeetingActionItemsSidebarView`. Selection follows the meeting shown in the detail pane.
@MainActor
final class MeetingViewerSidebarController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    enum Mode: Equatable {
        case meetings
        case actionItems
    }

    let tableView = NSTableView()
    let filterField = NSSearchField()
    let modeControl = NSSegmentedControl(labels: ["Meetings", "Action Items"], trackingMode: .selectOne,
                                         target: nil, action: nil)
    let actionItemsView: MeetingActionItemsSidebarView
    /// Whether the experimental Action Items toggle is enabled.
    private(set) var actionItemsEnabled = false
    /// Current sidebar mode. Always `.meetings` when `actionItemsEnabled` is false.
    private(set) var mode: Mode = .meetings
    /// Every meeting of the last list, newest first.
    private(set) var rows: [MeetingLibraryRow] = []
    /// The search results that the filter leaves, title/date matches before body matches.
    private(set) var visibleResults: [MeetingLibraryResult] = []
    /// The rows that the filter leaves.
    var visibleRows: [MeetingLibraryRow] { visibleResults.map(\.row) }
    /// Fires when the user selects the row of another meeting, or clicks a body-matched row.
    var onSelect: ((MeetingLibraryResult) -> Void)?
    var canMoveToTrash: (MeetingFolder) -> Bool = { _ in false }
    var onMoveToTrash: ((MeetingFolder) -> Void)?

    private let now: () -> Date
    private let meetingsContainer = NSView()
    private let scroll = NSScrollView()
    private let noteLabel = NSTextField.makeWrappingLabel(size: NSFont.systemFontSize, color: .secondaryLabelColor)
    private var contentTopToSafeArea: [NSLayoutConstraint] = []
    private var contentTopToModeControl: [NSLayoutConstraint] = []
    /// In-memory body text cache for the current meetings folder.
    private var searchCache: MeetingSearchCache?
    /// The day that the date lines were made for, so "Today" changes after midnight.
    private var shownDay: Date?
    /// The meeting of the last `show(rows:selected:)` or of the user's last click, so that a filter
    /// change can select its row again.
    private var selectedMeeting: MeetingFolder?
    private var changingSelection = false
    /// True when the current click targeted the row that was already selected, so `rowClicked`
    /// only re-opens a body match and never duplicates `tableViewSelectionDidChange`.
    private var clickedAlreadySelected = false

    /// What shows in place of the rows.
    enum Note: Equatable {
        case none
        case noMatches
        /// Nothing matches yet, and the text of the meetings is still being read.
        case readingText
        case unreadableFolder
    }

    private(set) var note: Note = .none
    /// The search that runs now. Nil while the list already shows the result of the last filter text.
    private(set) var searchTask: Task<Void, Never>?
    private let search: Search
    private var isReadingText = false
    private var isFolderUnreadable = false
    /// The controls in reading order, for Tab. AppKit steps over the hidden ones.
    var keyViews: [NSView] {
        [modeControl, filterField, tableView, actionItemsView.filterField, actionItemsView.ownerPopUp,
         actionItemsView.timeframePopUp, actionItemsView.statusPopUp, actionItemsView.tableView]
    }
    typealias Search = @Sendable (MeetingSearch.Query) async -> [MeetingLibraryResult]

    init(now: @escaping () -> Date, search: @escaping Search = MeetingSearch.run) {
        self.search = search
        self.now = now
        actionItemsView = MeetingActionItemsSidebarView(now: now)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let root = NSView(frame: .zero)
        view = root

        modeControl.selectedSegment = 0
        modeControl.segmentDistribution = .fillEqually
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.setAccessibilityLabel("Sidebar view")
        modeControl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        modeControl.isHidden = !actionItemsEnabled

        filterField.placeholderString = "Search"
        filterField.setAccessibilityLabel("Search meetings")
        filterField.sendsSearchStringImmediately = true
        filterField.sendsWholeSearchString = false
        filterField.maximumRecents = 0
        filterField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        filterField.target = self
        filterField.action = #selector(filterChanged)

        tableView.style = .sourceList
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = 40
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.setAccessibilityLabel("Meetings")
        tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("meeting")))
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)
        let rowMenu = NSMenu()
        rowMenu.autoenablesItems = false
        rowMenu.delegate = self
        tableView.menu = rowMenu
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        noteLabel.alignment = .center
        noteLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        noteLabel.isHidden = true

        for child in [filterField, scroll, noteLabel] {
            child.translatesAutoresizingMaskIntoConstraints = false
            meetingsContainer.addSubview(child)
        }
        for child in [modeControl, meetingsContainer, actionItemsView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }

        contentTopToSafeArea = [
            meetingsContainer.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            actionItemsView.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
        ]
        contentTopToModeControl = [
            meetingsContainer.topAnchor.constraint(equalTo: modeControl.bottomAnchor),
            actionItemsView.topAnchor.constraint(equalTo: modeControl.bottomAnchor),
        ]

        NSLayoutConstraint.activate([
            modeControl.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 10),
            modeControl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            modeControl.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            meetingsContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            meetingsContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            meetingsContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            actionItemsView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            actionItemsView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            actionItemsView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            filterField.topAnchor.constraint(equalTo: meetingsContainer.topAnchor, constant: 10),
            filterField.leadingAnchor.constraint(equalTo: meetingsContainer.leadingAnchor, constant: 12),
            filterField.trailingAnchor.constraint(equalTo: meetingsContainer.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: filterField.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: meetingsContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: meetingsContainer.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: meetingsContainer.bottomAnchor),
            noteLabel.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 24),
            noteLabel.leadingAnchor.constraint(equalTo: meetingsContainer.leadingAnchor, constant: 12),
            noteLabel.trailingAnchor.constraint(equalTo: meetingsContainer.trailingAnchor, constant: -12),
        ])
        NSLayoutConstraint.activate(actionItemsEnabled ? contentTopToModeControl : contentTopToSafeArea)
        applyModeVisibility()
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        guard isViewLoaded else { return }
        tableView.enumerateAvailableRowViews { rowView, _ in
            for column in 0..<rowView.numberOfColumns {
                (rowView.view(atColumn: column) as? MeetingLibraryCell)?.applyDisplayOptions(options)
            }
        }
    }

    /// The title of `meeting` in the last list.
    func title(of meeting: MeetingFolder) -> String? {
        rows.first { $0.meeting == meeting }?.title
    }

    /// The meeting below `meeting` in the list, else the one above it. When the filter leaves no other
    /// meeting, or hides `meeting`, the whole list counts.
    func neighbor(of meeting: MeetingFolder) -> MeetingFolder? {
        for list in [visibleRows, rows] {
            guard let index = list.firstIndex(where: { $0.meeting == meeting }), list.count > 1 else { continue }
            return list[index + 1 < list.count ? index + 1 : index - 1].meeting
        }
        return nil
    }

    /// Puts `rows` in the table and selects the row of `selected`, the meeting that the detail shows.
    /// Nil selects no row. The scroll position stays.
    func show(rows: [MeetingLibraryRow], selected: MeetingFolder?, isFolderUnreadable: Bool = false) {
        loadViewIfNeeded()
        self.rows = rows
        self.isFolderUnreadable = isFolderUnreadable
        selectedMeeting = selected
        update()
    }

    /// Updates which meeting is selected in the meetings list without re-running search or reloading.
    func selectMeeting(_ meeting: MeetingFolder?) {
        selectedMeeting = meeting
        guard isViewLoaded else { return }
        changingSelection = true
        defer { changingSelection = false }
        syncMeetingSelection()
    }

    func filter(by text: String) {
        loadViewIfNeeded()
        filterField.stringValue = text
        update()
    }

    func setActionItemsEnabled(_ enabled: Bool) {
        guard actionItemsEnabled != enabled else { return }
        actionItemsEnabled = enabled
        if !enabled, mode == .actionItems {
            selectMode(.meetings)
        }
        guard isViewLoaded else { return }
        modeControl.isHidden = !enabled
        NSLayoutConstraint.deactivate(enabled ? contentTopToSafeArea : contentTopToModeControl)
        NSLayoutConstraint.activate(enabled ? contentTopToModeControl : contentTopToSafeArea)
    }

    func selectMode(_ newMode: Mode) {
        let target: Mode = (newMode == .actionItems && actionItemsEnabled) ? .actionItems : .meetings
        mode = target
        guard isViewLoaded else { return }
        modeControl.selectedSegment = target == .actionItems ? 1 : 0
        applyModeVisibility()
    }

    /// While the text of the meetings is still being read, a search without a hit proves nothing.
    func setReadingText(_ reading: Bool) {
        isReadingText = reading
        if isViewLoaded { updateNote() }
    }

    /// Installs or clears the in-memory body-search cache and refreshes visible search results.
    func updateSearchCache(_ cache: MeetingSearchCache?) {
        guard searchCache != cache else { return }
        searchCache = cache
        if isViewLoaded {
            update()
        }
    }

    @objc private func modeChanged() {
        selectMode(modeControl.selectedSegment == 1 ? .actionItems : .meetings)
    }

    @objc private func filterChanged() {
        update()
    }

    @objc private func rowClicked() {
        guard clickedAlreadySelected else { return }
        clickedAlreadySelected = false
        let row = tableView.clickedRow
        guard visibleResults.indices.contains(row) else { return }
        let result = visibleResults[row]
        guard result.bodyMatch != nil, result.row.meeting == selectedMeeting else { return }
        onSelect?(result)
    }

    private func applyModeVisibility() {
        let showingActionItems = mode == .actionItems
        meetingsContainer.isHidden = showingActionItems
        actionItemsView.isHidden = !showingActionItems
    }

    /// Starts a new search, and drops the one before it. The rows of the last search stay until the
    /// new result comes, but without filter text every row shows at once.
    private func update() {
        searchTask?.cancel()
        searchTask = nil
        let text = filterField.stringValue
        guard !text.allSatisfy(\.isWhitespace) else {
            present(rows.map { MeetingLibraryResult(row: $0, bodyMatch: nil) })
            return
        }
        let query = MeetingSearch.Query(rows: rows, text: text, cache: searchCache, now: now())
        searchTask = Task { [weak self, search] in
            let results = await search(query)
            // The cancel and this check both run on the main actor, so only the latest search gets here.
            guard let self, !Task.isCancelled else { return }
            searchTask = nil
            present(results)
        }
        selectMeeting(selectedMeeting)
    }

    private func present(_ visible: [MeetingLibraryResult]) {
        let day = Calendar.current.startOfDay(for: now())
        changingSelection = true
        defer { changingSelection = false }
        if visible != visibleResults || day != shownDay {
            let origin = scroll.contentView.bounds.origin
            visibleResults = visible
            shownDay = day
            tableView.reloadData()
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        syncMeetingSelection()
        updateNote()
    }

    private func updateNote() {
        if isFolderUnreadable {
            note = .unreadableFolder
        } else if visibleResults.isEmpty, !rows.isEmpty, searchTask == nil {
            note = isReadingText ? .readingText : .noMatches
        } else {
            note = .none
        }
        switch note {
        case .none: noteLabel.stringValue = ""
        case .noMatches: noteLabel.stringValue = "No Matches"
        case .readingText: noteLabel.stringValue = "Reading the text of your meetings…"
        case .unreadableFolder: noteLabel.stringValue = "The meetings folder cannot be read."
        }
        noteLabel.isHidden = note == .none
    }

    private func syncMeetingSelection() {
        if let selectedMeeting, let row = visibleResults.firstIndex(where: { $0.row.meeting == selectedMeeting }) {
            if tableView.selectedRow != row {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        } else if tableView.selectedRow != -1 {
            tableView.deselectAll(nil)
        }
    }

    // MARK: Row menu

    /// Empty space has no menu. The item holds its meeting, because a new list can move the rows while
    /// the menu is open.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard visibleResults.indices.contains(tableView.clickedRow) else { return }
        let meeting = visibleResults[tableView.clickedRow].row.meeting
        let item = NSMenuItem(title: MeetingTrashAlert.menuItemTitle, action: #selector(moveToTrashClicked(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = meeting
        item.isEnabled = canMoveToTrash(meeting)
        menu.addItem(item)
    }

    @objc private func moveToTrashClicked(_ sender: NSMenuItem) {
        if let meeting = sender.representedObject as? MeetingFolder { onMoveToTrash?(meeting) }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { visibleResults.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard visibleResults.indices.contains(row), visibleResults[row].bodyMatch != nil else { return 40 }
        return 72
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("meetingCell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? MeetingLibraryCell
            ?? MeetingLibraryCell(identifier: identifier)
        let shown = visibleResults[row]
        cell.show(shown, dateText: MeetingLibrary.dateText(shown.row.start, now: now(), calendar: .current, locale: .current))
        return cell
    }

    /// A click on empty space or a Command-click on the selected row would leave no selection
    /// while the detail still shows that meeting.
    func tableView(_ tableView: NSTableView,
                   selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
        let selection = proposed.isEmpty ? tableView.selectedRowIndexes : proposed
        clickedAlreadySelected = !selection.isEmpty && selection == tableView.selectedRowIndexes
        return selection
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !changingSelection, visibleResults.indices.contains(tableView.selectedRow) else { return }
        let result = visibleResults[tableView.selectedRow]
        guard result.row.meeting != selectedMeeting else { return }
        selectedMeeting = result.row.meeting
        onSelect?(result)
    }
}

/// The title, the date line, an optional body-match snippet, and the state mark of one meeting.
private final class MeetingLibraryCell: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let date = NSTextField(labelWithString: "")
    private let snippet = NSTextField(wrappingLabelWithString: "")
    private let mark = MeetingLibraryMark()
    private var currentMatch: MeetingSearchSnippet?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        title.font = .systemFont(ofSize: NSFont.systemFontSize)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        date.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        date.textColor = .secondaryLabelColor
        date.lineBreakMode = .byTruncatingTail
        date.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        snippet.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        snippet.textColor = .secondaryLabelColor
        snippet.maximumNumberOfLines = 2
        snippet.lineBreakMode = .byTruncatingTail
        snippet.cell?.truncatesLastVisibleLine = true
        snippet.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        snippet.isHidden = true
        textField = title
        let lines = NSStackView(views: [title, date, snippet])
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 1
        lines.setCustomSpacing(2, after: date)
        lines.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        lines.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        mark.setContentHuggingPriority(.required, for: .horizontal)
        mark.setContentCompressionResistancePriority(.required, for: .horizontal)
        for child in [lines, mark] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            lines.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            lines.trailingAnchor.constraint(equalTo: mark.leadingAnchor, constant: -6),
            lines.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: lines.trailingAnchor),
            date.trailingAnchor.constraint(lessThanOrEqualTo: lines.trailingAnchor),
            snippet.trailingAnchor.constraint(equalTo: lines.trailingAnchor),
            mark.widthAnchor.constraint(equalToConstant: 14),
            mark.heightAnchor.constraint(equalToConstant: 14),
            mark.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            mark.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            mark.isEmphasized = backgroundStyle == .emphasized
            renderSnippet()
        }
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        mark.applyDisplayOptions(options)
    }

    func show(_ result: MeetingLibraryResult, dateText: String) {
        title.stringValue = result.row.title
        date.stringValue = dateText
        date.isHidden = dateText.isEmpty
        mark.state = result.row.state
        title.toolTip = result.row.title
        currentMatch = result.bodyMatch
        renderSnippet()
    }

    private func renderSnippet() {
        guard let match = currentMatch else {
            snippet.stringValue = ""
            snippet.isHidden = true
            return
        }
        let isEmphasized = backgroundStyle == .emphasized
        let size = NSFont.smallSystemFontSize
        let baseColor: NSColor = isEmphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
        let emphasisColor: NSColor = isEmphasized ? .alternateSelectedControlTextColor : .labelColor
        let attributed = NSMutableAttributedString(
            string: match.source.label + " · ",
            attributes: [.font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: emphasisColor]
        )
        let body = NSMutableAttributedString(
            string: match.text,
            attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: baseColor]
        )
        if let range = MeetingSearch.firstMatchRange(for: match.matchTerm, in: match.text) {
            body.addAttributes([
                .font: NSFont.systemFont(ofSize: size, weight: .semibold),
                .foregroundColor: emphasisColor,
            ], range: range)
        }
        attributed.append(body)
        snippet.attributedStringValue = attributed
        snippet.isHidden = false
    }
}

/// The state of a meeting as a shape, so that it does not rely on colour alone: a ring for
/// recording, an hourglass for in progress, a triangle for failed, and nothing for done.
private final class MeetingLibraryMark: NSView {
    private static let side: CGFloat = 14
    private static let pulseKey = "meeting.library.pulse"

    var state: MeetingLibraryRow.State = .done {
        didSet {
            needsDisplay = true
            toolTip = words?.toolTip
            setAccessibilityElement(words != nil)
            setAccessibilityLabel(words?.label)
            updatePulse()
        }
    }
    /// The row is selected in a focused list, so the selection colour is behind the mark.
    var isEmphasized = false { didSet { needsDisplay = true } }

    private let pulseLayer = CALayer()

    private var words: (label: String, toolTip: String)? {
        switch state {
        case .done: return nil
        case .recording: return ("Recording", "Recording now")
        case .inProgress: return ("In progress", "In progress. The transcript or the summary is not ready yet.")
        case .failed: return ("Failed", "Failed. Select the meeting to see the reason.")
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityRole(.image)
        setAccessibilityElement(false)
        wantsLayer = true
        layer?.masksToBounds = false
        pulseLayer.backgroundColor = NSColor.systemRed.withAlphaComponent(0.55).cgColor
        pulseLayer.opacity = 0
        layer?.addSublayer(pulseLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize { NSSize(width: Self.side, height: Self.side) }

    override func layout() {
        super.layout()
        let ringSide: CGFloat = 10
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pulseLayer.frame = CGRect(x: (bounds.width - ringSide) / 2, y: (bounds.height - ringSide) / 2,
                                  width: ringSide, height: ringSide)
        pulseLayer.cornerRadius = ringSide / 2
        CATransaction.commit()
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        updatePulse()
    }

    private func updatePulse() {
        let shouldPulse = state == .recording && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldPulse {
            if pulseLayer.animation(forKey: Self.pulseKey) == nil {
                let scale = CABasicAnimation(keyPath: "transform.scale")
                scale.fromValue = 1.0
                scale.toValue = 1.9
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0.6
                fade.toValue = 0.0
                let group = CAAnimationGroup()
                group.animations = [scale, fade]
                group.duration = 1.8
                group.repeatCount = .infinity
                group.timingFunction = CAMediaTimingFunction(name: .easeOut)
                group.isRemovedOnCompletion = false
                pulseLayer.add(group, forKey: Self.pulseKey)
            }
        } else {
            pulseLayer.removeAnimation(forKey: Self.pulseKey)
            pulseLayer.opacity = 0
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let box = NSRect(x: (bounds.width - Self.side) / 2, y: (bounds.height - Self.side) / 2,
                         width: Self.side, height: Self.side)
        switch state {
        case .done:
            break
        case .recording:
            // The mark of the menu bar icon and the meeting panel: a red ring with a white centre.
            let ring = NSBezierPath(ovalIn: box.insetBy(dx: 2, dy: 2))
            NSColor.white.setFill()
            ring.fill()
            NSColor.systemRed.setStroke()
            ring.lineWidth = 3.5
            ring.stroke()
        case .inProgress:
            let color: NSColor = isEmphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
            drawSymbol("hourglass", color: color, in: box)
        case .failed:
            drawSymbol("exclamationmark.triangle.fill", color: .systemOrange, in: box)
        }
    }

    /// At the symbol's own size, so that the box does not stretch it.
    private func drawSymbol(_ name: String, color: NSColor, in box: NSRect) {
        guard let image = MeetingControlsPanel.symbol(name, size: 11, color: color) else { return }
        let size = image.size
        image.draw(in: NSRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2,
                              width: size.width, height: size.height))
    }
}
