import AppKit

/// Self-contained Action Items sidebar view: search field, owner/timeframe/status filters,
/// and a grouped list of checkable action items across recent meeting summaries.
@MainActor
final class MeetingActionItemsSidebarView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    enum DisplayRow: Equatable {
        case header(MeetingActionItemGroup)
        case item(MeetingActionItem)
    }

    let filterField = NSSearchField()
    let ownerPopUp = NSPopUpButton()
    let timeframePopUp = NSPopUpButton()
    let statusPopUp = NSPopUpButton()
    let tableView = NSTableView()

    /// All parsed action item groups, newest meeting first.
    private(set) var groups: [MeetingActionItemGroup] = []
    /// Groups remaining after applying `filter`.
    private(set) var visibleGroups: [MeetingActionItemGroup] = []
    /// Flattened headers and items rendered by `tableView`.
    private(set) var displayRows: [DisplayRow] = []
    private(set) var filter = MeetingActionItemFilter()

    /// Fires when the user clicks or selects an action item to jump to its source meeting.
    var onSelectItem: ((MeetingActionItem) -> Void)?
    /// Fires when the user clicks or selects a meeting header to jump to that meeting.
    var onSelectMeeting: ((MeetingFolder) -> Void)?
    /// Fires when the user ticks or unticks an action item's checkbox.
    var onToggleItem: ((MeetingActionItem, Bool) -> Void)?

    private let now: () -> Date
    private let scroll = NSScrollView()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private var reloading = false
    private var clickedAlreadySelected = false

    init(now: @escaping () -> Date) {
        self.now = now
        super.init(frame: .zero)
        buildView()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func buildView() {
        filterField.placeholderString = "Filter action items"
        filterField.setAccessibilityLabel("Filter action items")
        filterField.sendsSearchStringImmediately = true
        filterField.sendsWholeSearchString = false
        filterField.maximumRecents = 0
        filterField.target = self
        filterField.action = #selector(queryChanged)

        for popUp in [ownerPopUp, timeframePopUp, statusPopUp] {
            popUp.controlSize = .small
            popUp.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            popUp.target = self
            popUp.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        ownerPopUp.action = #selector(ownerChanged)
        ownerPopUp.setAccessibilityLabel("Filter by owner")

        timeframePopUp.action = #selector(timeframeChanged)
        timeframePopUp.setAccessibilityLabel("Filter by timeframe")
        for timeframe in MeetingActionItemTimeframe.allCases {
            timeframePopUp.addItem(withTitle: timeframe.title)
            timeframePopUp.lastItem?.representedObject = timeframe
        }

        statusPopUp.action = #selector(statusChanged)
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

        let filtersBar = NSStackView(views: [ownerPopUp, secondaryFilters])
        filtersBar.orientation = .vertical
        filtersBar.alignment = .leading
        filtersBar.spacing = 4

        tableView.style = .sourceList
        tableView.usesAutomaticRowHeights = true
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.setAccessibilityLabel("Action items")
        tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("actionItem")))
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)

        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        for child in [filterField, filtersBar, scroll, emptyLabel] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            filterField.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            filterField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            filterField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            filtersBar.topAnchor.constraint(equalTo: filterField.bottomAnchor, constant: 6),
            filtersBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            filtersBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            ownerPopUp.widthAnchor.constraint(equalTo: filtersBar.widthAnchor),
            secondaryFilters.widthAnchor.constraint(equalTo: filtersBar.widthAnchor),
            scroll.topAnchor.constraint(equalTo: filtersBar.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            emptyLabel.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 24),
            emptyLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            emptyLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
        ])
    }

    func update(groups: [MeetingActionItemGroup]) {
        self.groups = groups
        rebuildOwnerMenu()
        reloadTable()
    }

    func setFilter(_ newFilter: MeetingActionItemFilter) {
        filter = newFilter
        filterField.stringValue = newFilter.query
        syncFilterPopUps()
        reloadTable()
    }

    func applyToggle(meeting: MeetingFolder, key: String, isDone: Bool) {
        var changed = false
        for groupIndex in groups.indices where groups[groupIndex].meeting == meeting {
            for itemIndex in groups[groupIndex].items.indices where groups[groupIndex].items[itemIndex].key == key {
                groups[groupIndex].items[itemIndex].isDone = isDone
                changed = true
            }
        }
        guard changed else { return }
        reloadTable()
    }

    @objc private func queryChanged() {
        filter.query = filterField.stringValue
        reloadTable()
    }

    @objc private func ownerChanged() {
        filter.owner = (ownerPopUp.selectedItem?.representedObject as? MeetingActionItemOwnerFilter) ?? .all
        reloadTable()
    }

    @objc private func timeframeChanged() {
        guard let selected = timeframePopUp.selectedItem?.representedObject as? MeetingActionItemTimeframe else { return }
        filter.timeframe = selected
        reloadTable()
    }

    @objc private func statusChanged() {
        guard let selected = statusPopUp.selectedItem?.representedObject as? MeetingActionItemStatusFilter else { return }
        filter.status = selected
        reloadTable()
    }

    private func rebuildOwnerMenu() {
        let owners = MeetingActionItems.owners(in: groups)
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
        if !selectPopUp(ownerPopUp, matching: filter.owner) {
            filter.owner = .all
            ownerPopUp.selectItem(at: 0)
        }
    }

    private func syncFilterPopUps() {
        _ = selectPopUp(ownerPopUp, matching: filter.owner)
        _ = selectPopUp(timeframePopUp, matching: filter.timeframe)
        _ = selectPopUp(statusPopUp, matching: filter.status)
    }

    @discardableResult
    private func selectPopUp<Value: Equatable>(_ popUp: NSPopUpButton, matching value: Value) -> Bool {
        guard let item = popUp.itemArray.first(where: { $0.representedObject as? Value == value }) else {
            return false
        }
        popUp.select(item)
        return true
    }

    private func reloadTable() {
        visibleGroups = MeetingActionItems.filter(groups, by: filter, now: now(), calendar: .current)
        var flattened: [DisplayRow] = []
        for group in visibleGroups {
            flattened.append(.header(group))
            for item in group.items {
                flattened.append(.item(item))
            }
        }
        displayRows = flattened

        let origin = scroll.contentView.bounds.origin
        reloading = true
        defer { reloading = false }
        tableView.reloadData()
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)

        if displayRows.isEmpty {
            emptyLabel.stringValue = groups.isEmpty
                ? "No action items found in recent summaries."
                : "No Matching Action Items"
            emptyLabel.isHidden = false
        } else {
            emptyLabel.isHidden = true
        }
    }

    // MARK: NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int { displayRows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch displayRows[row] {
        case .header(let group):
            let id = NSUserInterfaceItemIdentifier("actionHeaderCell")
            let cell = tableView.makeView(withIdentifier: id, owner: self) as? ActionItemHeaderCell
                ?? ActionItemHeaderCell(identifier: id)
            let dateText = MeetingLibrary.dateText(group.start, now: now(), calendar: .current, locale: .current)
            cell.show(title: group.title, dateText: dateText)
            return cell
        case .item(let item):
            let id = NSUserInterfaceItemIdentifier("actionItemCell")
            let cell = tableView.makeView(withIdentifier: id, owner: self) as? ActionItemRowCell
                ?? ActionItemRowCell(identifier: id)
            cell.show(item) { [weak self] done in
                self?.onToggleItem?(item, done)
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
        guard !reloading else { return }
        activate(row: tableView.selectedRow)
    }

    @objc private func rowClicked() {
        guard clickedAlreadySelected else { return }
        clickedAlreadySelected = false
        activate(row: tableView.clickedRow)
    }

    private func activate(row: Int) {
        guard displayRows.indices.contains(row) else { return }
        switch displayRows[row] {
        case .item(let item):
            onSelectItem?(item)
        case .header(let group):
            onSelectMeeting?(group.meeting)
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
        let summary = item.owner.map { "\($0): \(item.task)" } ?? item.task
        checkbox.state = item.isDone ? .on : .off
        checkbox.setAccessibilityLabel(summary)
        label.toolTip = summary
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
