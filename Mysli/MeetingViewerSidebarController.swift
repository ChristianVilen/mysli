import AppKit

/// The meeting list of the meeting viewer: a filter field and one row for each meeting folder.
/// The selection follows the meeting that the detail shows, never a row number.
@MainActor
final class MeetingViewerSidebarController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    enum Mode: Equatable {
        case meetings
        case actionItems
    }

    enum ActionDisplayRow: Equatable {
        case header(MeetingActionItemGroup)
        case item(MeetingActionItem)
    }

    let tableView = NSTableView()
    let actionItemsTableView = NSTableView()
    let modeControl = NSSegmentedControl(labels: ["Meetings", "Action Items"], trackingMode: .selectOne,
                                         target: nil, action: nil)
    let filterField = NSSearchField()
    let ownerPopUp = NSPopUpButton()
    let timeframePopUp = NSPopUpButton()
    let statusPopUp = NSPopUpButton()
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
    /// All parsed action item groups, newest meeting first.
    private(set) var actionItemGroups: [MeetingActionItemGroup] = []
    /// Action item groups remaining after applying `actionItemFilter`.
    private(set) var visibleActionItemGroups: [MeetingActionItemGroup] = []
    /// Flattened rows shown in `actionItemsTableView` (meeting headers and items).
    private(set) var actionDisplayRows: [ActionDisplayRow] = []
    private(set) var actionItemFilter = MeetingActionItemFilter()
    /// Fires when the user selects the row of another meeting, or clicks a body-matched row.
    var onSelect: ((MeetingLibraryResult) -> Void)?
    /// Fires when the user clicks an action item to jump to its source meeting.
    var onSelectActionItem: ((MeetingActionItem) -> Void)?
    /// Fires when the user clicks a meeting header in Action Items to jump to that meeting.
    var onSelectActionItemMeeting: ((MeetingFolder) -> Void)?
    /// Fires when the user ticks or unticks an action item's checkbox.
    var onToggleActionItem: ((MeetingActionItem, Bool) -> Void)?

    private let now: () -> Date
    private let scroll = NSScrollView()
    private let actionItemsScroll = NSScrollView()
    private let actionFiltersBar = NSStackView()
    private lazy var actionItemsAdapter = ActionItemsTableAdapter(
        rows: { [weak self] in self?.actionDisplayRows ?? [] },
        dateText: { [weak self] start in
            MeetingLibrary.dateText(start, now: self?.now() ?? Date(), calendar: .current, locale: .current)
        },
        onSelectItem: { [weak self] in self?.onSelectActionItem?($0) },
        onSelectMeeting: { [weak self] in self?.onSelectActionItemMeeting?($0) },
        onToggle: { [weak self] item, done in self?.onToggleActionItem?(item, done) }
    )
    private let noMatches = NSTextField(labelWithString: "No Matches")
    private let noActionItems = NSTextField(wrappingLabelWithString: "")
    private var filterTopToSafeArea: NSLayoutConstraint?
    private var filterTopToModeControl: NSLayoutConstraint?
    private var meetingsFilterText = ""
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

        modeControl.selectedSegment = 0
        modeControl.segmentDistribution = .fillEqually
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.setAccessibilityLabel("Sidebar view")
        modeControl.isHidden = !actionItemsEnabled

        filterField.placeholderString = "Search"
        filterField.setAccessibilityLabel("Search meetings")
        filterField.sendsSearchStringImmediately = true
        filterField.sendsWholeSearchString = false
        filterField.maximumRecents = 0
        filterField.target = self
        filterField.action = #selector(filterChanged)

        for popUp in [ownerPopUp, timeframePopUp, statusPopUp] {
            popUp.controlSize = .small
            popUp.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            popUp.target = self
            popUp.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        ownerPopUp.action = #selector(ownerFilterChanged)
        ownerPopUp.setAccessibilityLabel("Filter by owner")
        timeframePopUp.action = #selector(timeframeFilterChanged)
        timeframePopUp.setAccessibilityLabel("Filter by timeframe")
        for timeframe in MeetingActionItemTimeframe.allCases {
            timeframePopUp.addItem(withTitle: timeframe.title)
            timeframePopUp.lastItem?.representedObject = timeframe
        }
        statusPopUp.action = #selector(statusFilterChanged)
        statusPopUp.setAccessibilityLabel("Filter by status")
        for status in MeetingActionItemStatusFilter.allCases {
            statusPopUp.addItem(withTitle: status.title)
            statusPopUp.lastItem?.representedObject = status
        }
        rebuildOwnerMenu()
        syncFilterPopUps()

        let secondaryFilters = NSStackView(views: [timeframePopUp, statusPopUp])
        secondaryFilters.orientation = .horizontal
        secondaryFilters.distribution = .fillEqually
        secondaryFilters.spacing = 6

        actionFiltersBar.orientation = .vertical
        actionFiltersBar.alignment = .leading
        actionFiltersBar.spacing = 4
        actionFiltersBar.addArrangedSubview(ownerPopUp)
        actionFiltersBar.addArrangedSubview(secondaryFilters)
        actionFiltersBar.isHidden = true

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

        actionItemsTableView.style = .sourceList
        actionItemsTableView.usesAutomaticRowHeights = true
        actionItemsTableView.headerView = nil
        actionItemsTableView.backgroundColor = .clear
        actionItemsTableView.allowsMultipleSelection = false
        actionItemsTableView.allowsEmptySelection = true
        actionItemsTableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        actionItemsTableView.setAccessibilityLabel("Action items")
        actionItemsTableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("actionItem")))
        actionItemsTableView.dataSource = actionItemsAdapter
        actionItemsTableView.delegate = actionItemsAdapter
        actionItemsTableView.target = actionItemsAdapter
        actionItemsTableView.action = #selector(ActionItemsTableAdapter.rowClicked(_:))
        actionItemsScroll.documentView = actionItemsTableView
        actionItemsScroll.hasVerticalScroller = true
        actionItemsScroll.autohidesScrollers = true
        actionItemsScroll.drawsBackground = false
        actionItemsScroll.isHidden = true

        noMatches.textColor = .secondaryLabelColor
        noMatches.alignment = .center
        noMatches.isHidden = true

        noActionItems.textColor = .secondaryLabelColor
        noActionItems.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        noActionItems.alignment = .center
        noActionItems.isHidden = true

        for child in [modeControl, filterField, actionFiltersBar, scroll, actionItemsScroll, noMatches, noActionItems] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        let topSafe = filterField.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 8)
        let topMode = filterField.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 8)
        filterTopToSafeArea = topSafe
        filterTopToModeControl = topMode
        NSLayoutConstraint.activate([
            modeControl.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 8),
            modeControl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            modeControl.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            actionItemsEnabled ? topMode : topSafe,
            filterField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            filterField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            actionFiltersBar.topAnchor.constraint(equalTo: filterField.bottomAnchor, constant: 6),
            actionFiltersBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            actionFiltersBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            ownerPopUp.widthAnchor.constraint(equalTo: actionFiltersBar.widthAnchor),
            secondaryFilters.widthAnchor.constraint(equalTo: actionFiltersBar.widthAnchor),
            scroll.topAnchor.constraint(equalTo: filterField.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            actionItemsScroll.topAnchor.constraint(equalTo: actionFiltersBar.bottomAnchor, constant: 6),
            actionItemsScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            actionItemsScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            actionItemsScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            noMatches.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 24),
            noMatches.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            noMatches.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            noActionItems.topAnchor.constraint(equalTo: actionItemsScroll.topAnchor, constant: 24),
            noActionItems.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            noActionItems.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
        ])
        updateModeVisibility()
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
        meetingsFilterText = text
        if mode == .meetings {
            filterField.stringValue = text
        }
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
        filterTopToSafeArea?.isActive = !enabled
        filterTopToModeControl?.isActive = enabled
    }

    func selectMode(_ newMode: Mode) {
        let target: Mode = (newMode == .actionItems && actionItemsEnabled) ? .actionItems : .meetings
        guard mode != target else {
            if isViewLoaded { modeControl.selectedSegment = target == .actionItems ? 1 : 0 }
            return
        }
        if isViewLoaded {
            if mode == .meetings {
                meetingsFilterText = filterField.stringValue
            } else {
                actionItemFilter.query = filterField.stringValue
            }
        }
        mode = target
        guard isViewLoaded else { return }
        modeControl.selectedSegment = target == .actionItems ? 1 : 0
        filterField.stringValue = target == .meetings ? meetingsFilterText : actionItemFilter.query
        filterField.placeholderString = target == .meetings ? "Search" : "Filter action items"
        filterField.setAccessibilityLabel(target == .meetings ? "Search meetings" : "Filter action items")
        updateModeVisibility()
        if target == .actionItems {
            updateActionItemsTable()
        } else {
            update()
        }
    }

    func updateActionItems(_ groups: [MeetingActionItemGroup]) {
        actionItemGroups = groups
        if isViewLoaded {
            rebuildOwnerMenu()
            updateActionItemsTable()
        } else {
            recomputeActionItems()
        }
    }

    func setActionItemFilter(_ filter: MeetingActionItemFilter) {
        loadViewIfNeeded()
        actionItemFilter = filter
        if mode == .actionItems {
            filterField.stringValue = filter.query
        }
        syncFilterPopUps()
        updateActionItemsTable()
    }

    func applyActionItemToggle(meeting: MeetingFolder, key: String, isDone: Bool) {
        var changed = false
        for groupIndex in actionItemGroups.indices where actionItemGroups[groupIndex].meeting == meeting {
            for itemIndex in actionItemGroups[groupIndex].items.indices where actionItemGroups[groupIndex].items[itemIndex].key == key {
                actionItemGroups[groupIndex].items[itemIndex].isDone = isDone
                changed = true
            }
        }
        guard changed else { return }
        if isViewLoaded {
            updateActionItemsTable()
        } else {
            recomputeActionItems()
        }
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
        if mode == .meetings {
            meetingsFilterText = filterField.stringValue
            update()
        } else {
            actionItemFilter.query = filterField.stringValue
            updateActionItemsTable()
        }
    }

    @objc private func ownerFilterChanged() {
        if let selected = ownerPopUp.selectedItem?.representedObject as? MeetingActionItemOwnerFilter {
            actionItemFilter.owner = selected
        } else {
            actionItemFilter.owner = .all
        }
        updateActionItemsTable()
    }

    @objc private func timeframeFilterChanged() {
        if let selected = timeframePopUp.selectedItem?.representedObject as? MeetingActionItemTimeframe {
            actionItemFilter.timeframe = selected
            updateActionItemsTable()
        }
    }

    @objc private func statusFilterChanged() {
        if let selected = statusPopUp.selectedItem?.representedObject as? MeetingActionItemStatusFilter {
            actionItemFilter.status = selected
            updateActionItemsTable()
        }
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
        MeetingSearch.search(rows, by: meetingsFilterText, cache: searchCache,
                             now: now(), calendar: .current, locale: .current)
    }

    private func updateModeVisibility() {
        let isActionItems = mode == .actionItems
        scroll.isHidden = isActionItems
        actionFiltersBar.isHidden = !isActionItems
        actionItemsScroll.isHidden = !isActionItems
        if isActionItems {
            noMatches.isHidden = true
            updateEmptyActionItemsLabel()
        } else {
            noActionItems.isHidden = true
            noMatches.isHidden = !(visibleResults.isEmpty && !rows.isEmpty)
        }
    }

    private func rebuildOwnerMenu() {
        let owners = MeetingActionItems.owners(in: actionItemGroups)
        ownerPopUp.removeAllItems()
        ownerPopUp.addItem(withTitle: "All owners")
        ownerPopUp.lastItem?.representedObject = MeetingActionItemOwnerFilter.all
        for owner in owners.named {
            ownerPopUp.addItem(withTitle: owner)
            ownerPopUp.lastItem?.representedObject = MeetingActionItemOwnerFilter.owner(owner)
        }
        if owners.hasUnassigned {
            ownerPopUp.addItem(withTitle: "Unassigned")
            ownerPopUp.lastItem?.representedObject = MeetingActionItemOwnerFilter.unassigned
        }
        if !selectPopUp(ownerPopUp, matching: actionItemFilter.owner) {
            actionItemFilter.owner = .all
            ownerPopUp.selectItem(at: 0)
        }
    }

    private func syncFilterPopUps() {
        _ = selectPopUp(ownerPopUp, matching: actionItemFilter.owner)
        _ = selectPopUp(timeframePopUp, matching: actionItemFilter.timeframe)
        _ = selectPopUp(statusPopUp, matching: actionItemFilter.status)
    }

    @discardableResult
    private func selectPopUp<Value: Equatable>(_ popUp: NSPopUpButton, matching value: Value) -> Bool {
        guard let item = popUp.itemArray.first(where: { $0.representedObject as? Value == value }) else {
            return false
        }
        popUp.select(item)
        return true
    }

    private func recomputeActionItems() {
        visibleActionItemGroups = MeetingActionItems.filter(actionItemGroups, by: actionItemFilter,
                                                            now: now(), calendar: .current)
        var flattened: [ActionDisplayRow] = []
        for group in visibleActionItemGroups {
            flattened.append(.header(group))
            for item in group.items {
                flattened.append(.item(item))
            }
        }
        actionDisplayRows = flattened
    }

    private func updateActionItemsTable() {
        let origin = actionItemsScroll.contentView.bounds.origin
        recomputeActionItems()
        actionItemsTableView.reloadData()
        actionItemsScroll.contentView.scroll(to: origin)
        actionItemsScroll.reflectScrolledClipView(actionItemsScroll.contentView)
        updateEmptyActionItemsLabel()
    }

    private func updateEmptyActionItemsLabel() {
        guard mode == .actionItems else {
            noActionItems.isHidden = true
            return
        }
        if actionDisplayRows.isEmpty {
            noActionItems.stringValue = actionItemGroups.isEmpty
                ? "No action items found in recent summaries."
                : "No Matching Action Items"
            noActionItems.isHidden = false
        } else {
            noActionItems.isHidden = true
        }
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
        noMatches.isHidden = mode != .meetings || !(visibleResults.isEmpty && !rows.isEmpty)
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

/// Data source and delegate for `actionItemsTableView`, kept separate so `usesAutomaticRowHeights`
/// works without colliding with `tableView(_:heightOfRow:)` on the meetings list.
@MainActor
private final class ActionItemsTableAdapter: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private let rows: () -> [MeetingViewerSidebarController.ActionDisplayRow]
    private let dateText: (Date?) -> String
    private let onSelectItem: (MeetingActionItem) -> Void
    private let onSelectMeeting: (MeetingFolder) -> Void
    private let onToggle: (MeetingActionItem, Bool) -> Void
    private var clickedAlreadySelected = false

    init(rows: @escaping () -> [MeetingViewerSidebarController.ActionDisplayRow],
         dateText: @escaping (Date?) -> String,
         onSelectItem: @escaping (MeetingActionItem) -> Void,
         onSelectMeeting: @escaping (MeetingFolder) -> Void,
         onToggle: @escaping (MeetingActionItem, Bool) -> Void) {
        self.rows = rows
        self.dateText = dateText
        self.onSelectItem = onSelectItem
        self.onSelectMeeting = onSelectMeeting
        self.onToggle = onToggle
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows().count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows()[row] {
        case .header(let group):
            let id = NSUserInterfaceItemIdentifier("actionHeaderCell")
            let cell = tableView.makeView(withIdentifier: id, owner: self) as? ActionItemHeaderCell
                ?? ActionItemHeaderCell(identifier: id)
            cell.show(title: group.title, dateText: dateText(group.start))
            return cell
        case .item(let item):
            let id = NSUserInterfaceItemIdentifier("actionItemCell")
            let cell = tableView.makeView(withIdentifier: id, owner: self) as? ActionItemRowCell
                ?? ActionItemRowCell(identifier: id)
            cell.show(item) { [weak self] done in
                self?.onToggle(item, done)
            }
            return cell
        }
    }

    func tableView(_ tableView: NSTableView,
                   selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
        clickedAlreadySelected = !proposed.isEmpty && proposed == tableView.selectedRowIndexes
        return proposed
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let tableView = notification.object as? NSTableView else { return }
        activate(row: tableView.selectedRow)
    }

    @objc func rowClicked(_ sender: NSTableView) {
        guard clickedAlreadySelected else { return }
        clickedAlreadySelected = false
        activate(row: sender.clickedRow)
    }

    private func activate(row: Int) {
        let current = rows()
        guard current.indices.contains(row) else { return }
        switch current[row] {
        case .item(let item):
            onSelectItem(item)
        case .header(let group):
            onSelectMeeting(group.meeting)
        }
    }
}

/// Meeting title and date header above a group of action items in the sidebar.
private final class ActionItemHeaderCell: NSTableCellView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let dateLabel = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        titleLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        dateLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize - 1)
        dateLabel.textColor = .secondaryLabelColor
        dateLabel.lineBreakMode = .byTruncatingTail
        dateLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = titleLabel

        let stack = NSStackView(views: [titleLabel, dateLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor),
            dateLabel.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(title: String, dateText: String) {
        titleLabel.stringValue = title
        titleLabel.toolTip = title
        dateLabel.stringValue = dateText
        dateLabel.isHidden = dateText.isEmpty
    }
}

/// One action item row with a native checkbox, optional owner prefix, and wrapping task text.
private final class ActionItemRowCell: NSTableCellView {
    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let label = NSTextField(wrappingLabelWithString: "")
    private var currentItem: MeetingActionItem?
    private var onToggle: ((Bool) -> Void)?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        checkbox.controlSize = .small
        checkbox.target = self
        checkbox.action = #selector(checkboxClicked)
        checkbox.setContentHuggingPriority(.required, for: .horizontal)
        checkbox.setContentCompressionResistancePriority(.required, for: .horizontal)

        label.maximumNumberOfLines = 3
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = label

        for child in [checkbox, label] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            checkbox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            checkbox.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            label.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { renderLabel() }
    }

    func show(_ item: MeetingActionItem, onToggle: @escaping (Bool) -> Void) {
        currentItem = item
        self.onToggle = onToggle
        checkbox.state = item.isDone ? .on : .off
        checkbox.setAccessibilityLabel(item.owner.map { "\($0): \(item.task)" } ?? item.task)
        label.toolTip = item.owner.map { "\($0): \(item.task)" } ?? item.task
        renderLabel()
    }

    private func renderLabel() {
        guard let item = currentItem else {
            label.stringValue = ""
            return
        }
        let isEmphasized = backgroundStyle == .emphasized
        let size = NSFont.smallSystemFontSize
        let baseColor: NSColor
        if isEmphasized {
            baseColor = .alternateSelectedControlTextColor
        } else {
            baseColor = item.isDone ? .secondaryLabelColor : .labelColor
        }
        var baseAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size),
            .foregroundColor: baseColor,
        ]
        if item.isDone {
            baseAttrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        let text = NSMutableAttributedString()
        if let owner = item.owner {
            var ownerAttrs = baseAttrs
            ownerAttrs[.font] = NSFont.systemFont(ofSize: size, weight: .semibold)
            text.append(NSAttributedString(string: owner + ": ", attributes: ownerAttrs))
        }
        text.append(NSAttributedString(string: item.task, attributes: baseAttrs))
        label.attributedStringValue = text
    }

    @objc private func checkboxClicked() {
        onToggle?(checkbox.state == .on)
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
