import AppKit

/// The meeting list of the meeting viewer: a filter field and one row for each meeting folder.
/// The selection follows the meeting that the detail shows, never a row number.
@MainActor
final class MeetingViewerSidebarController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    let tableView = NSTableView()
    let filterField = NSSearchField()
    /// Every meeting of the last list, newest first.
    private(set) var rows: [MeetingLibraryRow] = []
    /// The rows that the filter leaves.
    private(set) var visibleRows: [MeetingLibraryRow] = []
    /// Fires when the user selects the row of another meeting.
    var onSelect: ((MeetingFolder) -> Void)?

    private let now: () -> Date
    private let scroll = NSScrollView()
    private let noMatches = NSTextField(labelWithString: "No Matches")
    /// The day that the date lines were made for, so "Today" changes after midnight.
    private var shownDay: Date?
    /// The meeting of the last `show(rows:selected:)` or of the user's last click, so that a filter
    /// change can select its row again.
    private var selectedMeeting: MeetingFolder?
    private var changingSelection = false

    init(now: @escaping () -> Date) {
        self.now = now
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 700))
        view = root
        filterField.placeholderString = "Filter"
        filterField.setAccessibilityLabel("Filter meetings")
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

    @objc private func filterChanged() {
        update()
    }

    private func matching(_ rows: [MeetingLibraryRow]) -> [MeetingLibraryRow] {
        MeetingLibrary.filter(rows, by: filterField.stringValue, now: now(), calendar: .current, locale: .current)
    }

    private func update() {
        let visible = matching(rows)
        let day = Calendar.current.startOfDay(for: now())
        changingSelection = true
        defer { changingSelection = false }
        if visible != visibleRows || day != shownDay {
            let origin = scroll.contentView.bounds.origin
            visibleRows = visible
            shownDay = day
            tableView.reloadData()
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        if let selectedMeeting, let row = visibleRows.firstIndex(where: { $0.meeting == selectedMeeting }) {
            if tableView.selectedRow != row {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        } else if tableView.selectedRow != -1 {
            tableView.deselectAll(nil)
        }
        noMatches.isHidden = !(visibleRows.isEmpty && !rows.isEmpty)
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { visibleRows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("meetingCell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? MeetingLibraryCell
            ?? MeetingLibraryCell(identifier: identifier)
        let shown = visibleRows[row]
        cell.show(shown, dateText: MeetingLibrary.dateText(shown.start, now: now(), calendar: .current, locale: .current))
        return cell
    }

    /// A click on empty space or a Command-click on the selected row would leave no selection
    /// while the detail still shows that meeting.
    func tableView(_ tableView: NSTableView,
                   selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
        proposed.isEmpty ? tableView.selectedRowIndexes : proposed
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !changingSelection, visibleRows.indices.contains(tableView.selectedRow) else { return }
        let meeting = visibleRows[tableView.selectedRow].meeting
        guard meeting != selectedMeeting else { return }
        selectedMeeting = meeting
        onSelect?(meeting)
    }
}

/// The title, the date line, and the state mark of one meeting.
private final class MeetingLibraryCell: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let date = NSTextField(labelWithString: "")
    private let mark = MeetingLibraryMark()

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
        textField = title
        let lines = NSStackView(views: [title, date])
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 1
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
            mark.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            mark.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { mark.isEmphasized = backgroundStyle == .emphasized }
    }

    func show(_ row: MeetingLibraryRow, dateText: String) {
        title.stringValue = row.title
        date.stringValue = dateText
        date.isHidden = dateText.isEmpty
        mark.state = row.state
        title.toolTip = row.title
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
