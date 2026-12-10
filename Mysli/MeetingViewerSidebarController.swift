import AppKit

/// The meeting list of the meeting viewer: a filter field and one row for each meeting folder.
/// The selection follows the meeting that the detail shows, never a row number.
@MainActor
final class MeetingViewerSidebarController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    let tableView = NSTableView()
    let filterField = NSSearchField()
    /// Every meeting of the last list, newest first.
    private(set) var rows: [MeetingLibraryRow] = []
    /// The search results that the filter leaves, title/date matches before body matches.
    private(set) var visibleResults: [MeetingLibraryResult] = []
    /// The rows that the filter leaves.
    var visibleRows: [MeetingLibraryRow] { visibleResults.map(\.row) }
    /// Fires when the user selects the row of another meeting, or clicks a body-matched row.
    var onSelect: ((MeetingLibraryResult) -> Void)?

    private let now: () -> Date
    private let scroll = NSScrollView()
    private let noMatches = NSTextField(labelWithString: "No Matches")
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

    init(now: @escaping () -> Date) {
        self.now = now
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 700))
        view = root
        filterField.placeholderString = "Search"
        filterField.setAccessibilityLabel("Search meetings")
        filterField.sendsSearchStringImmediately = true
        filterField.sendsWholeSearchString = false
        filterField.maximumRecents = 0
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
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        noMatches.textColor = .secondaryLabelColor
        noMatches.alignment = .center
        noMatches.isHidden = true

        for child in [filterField, scroll, noMatches] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        NSLayoutConstraint.activate([
            filterField.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 8),
            filterField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            filterField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: filterField.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            noMatches.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 24),
            noMatches.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            noMatches.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
        ])
    }

    /// The title of `meeting` in the last list.
    func title(of meeting: MeetingFolder) -> String? {
        rows.first { $0.meeting == meeting }?.title
    }

    /// Puts `rows` in the table and selects the row of `selected`, the meeting that the detail shows.
    /// Nil selects no row. The scroll position stays.
    func show(rows: [MeetingLibraryRow], selected: MeetingFolder?) {
        loadViewIfNeeded()
        self.rows = rows
        selectedMeeting = selected
        update()
    }

    func filter(by text: String) {
        loadViewIfNeeded()
        filterField.stringValue = text
        update()
    }

    /// Installs or clears the in-memory body-search cache and refreshes visible search results.
    func updateSearchCache(_ cache: MeetingSearchCache?) {
        guard searchCache != cache else { return }
        searchCache = cache
        if isViewLoaded {
            update()
        }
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

    private func matching(_ rows: [MeetingLibraryRow]) -> [MeetingLibraryResult] {
        MeetingSearch.search(rows, by: filterField.stringValue, cache: searchCache,
                             now: now(), calendar: .current, locale: .current)
    }

    private func update() {
        let visible = matching(rows)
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
        if let selectedMeeting, let row = visibleResults.firstIndex(where: { $0.row.meeting == selectedMeeting }) {
            if tableView.selectedRow != row {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        } else if tableView.selectedRow != -1 {
            tableView.deselectAll(nil)
        }
        noMatches.isHidden = !(visibleResults.isEmpty && !rows.isEmpty)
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

    var state: MeetingLibraryRow.State = .done {
        didSet {
            needsDisplay = true
            toolTip = words?.toolTip
            setAccessibilityElement(words != nil)
            setAccessibilityLabel(words?.label)
        }
    }
    /// The row is selected in a focused list, so the selection colour is behind the mark.
    var isEmphasized = false { didSet { needsDisplay = true } }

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
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize { NSSize(width: Self.side, height: Self.side) }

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
