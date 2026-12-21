import Cocoa

@MainActor
final class SettingsSidebarController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    let tableView: NSTableView
    let searchField = NSSearchField()
    let backButton = NSButton(title: "Back", target: nil, action: nil)
    /// Runs at the first search, so that the pages behind the results can wait until then.
    var makeCatalog: () -> [SettingsSearchDestination] = { [] }
    private lazy var catalog = makeCatalog()
    private var enabledTools: Set<MysliTool> = MysliTool.defaultSelection
    private(set) var isDrawerExpanded = false
    private var rows: [SettingsSidebarRow] = []
    private var selectedPage: SettingsPage = .general
    /// Whether each catalog entry was available at the last search.
    private var searchedAvailability: [Bool] = []
    private var reloading = false
    private let resultStatus = SettingsLayout.label("", size: 11, secondary: true)
    private let brandHeaderView: NSView
    private var searchBelowBrandConstraint: NSLayoutConstraint!
    private var searchBelowBackConstraint: NSLayoutConstraint!
    private var hostedBackAction: (() -> Void)?
    private(set) var isSearching = false
    var resultItems: [SettingsSearchItem] { rows.compactMap(\.item) }
    var onSelect: ((SettingsSidebarRow) -> Void)?
    var onSearchChanged: (() -> Void)?

    init() {
        let navigationTable = SettingsNavigationTable()
        tableView = navigationTable
        brandHeaderView = Self.brandHeader()
        super.init(nibName: nil, bundle: nil)
        rows = SettingsSidebarRow.navigation(enabledTools: enabledTools, drawerExpanded: isDrawerExpanded)
        let root = NSView(frame: .zero)
        view = root
        tableView.style = .sourceList
        tableView.rowSizeStyle = .medium
        tableView.floatsGroupRows = false
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.allowsEmptySelection = false
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.setAccessibilityLabel("Settings pages")
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("page"))
        tableView.addTableColumn(column)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(activateRow)
        navigationTable.onReturn = { [weak self] in
            self?.handle(#selector(NSResponder.insertNewline(_:))) ?? false
        }
        searchField.placeholderString = "Search Settings"
        searchField.setAccessibilityLabel("Search Settings")
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.maximumRecents = 0
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(refreshSearchResults)
        resultStatus.isHidden = true
        backButton.isHidden = true
        backButton.bezelStyle = .accessoryBarAction
        backButton.isBordered = false
        backButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        backButton.symbolConfiguration = NSImage.SymbolConfiguration(scale: .small)
        backButton.imagePosition = .imageLeading
        backButton.imageHugsTitle = true
        backButton.alignment = .left
        backButton.font = .systemFont(ofSize: 13, weight: .medium)
        backButton.contentTintColor = .labelColor
        backButton.keyEquivalent = ""
        backButton.setAccessibilityLabel("Back")
        backButton.toolTip = "Back to workspace"
        backButton.target = self
        backButton.action = #selector(backClicked)
        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let search = SettingsLayout.stack([searchField, resultStatus], spacing: 8)
        searchField.widthAnchor.constraint(equalTo: search.widthAnchor).isActive = true
        resultStatus.widthAnchor.constraint(equalTo: search.widthAnchor).isActive = true
        for child in [brandHeaderView, backButton, search, scroll] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        // An app icon leaves clear space around its artwork (100 of 1024 points), so the
        // image starts that far left of the search field to line up the visible edges.
        let iconClearSpace = (Self.brandIconSize * 100 / 1024).rounded()
        let brandTopConstraint = brandHeaderView.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 12)
        let backTopConstraint = backButton.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 10)
        searchBelowBrandConstraint = search.topAnchor.constraint(equalTo: brandHeaderView.bottomAnchor, constant: 16)
        searchBelowBackConstraint = search.topAnchor.constraint(equalTo: backButton.bottomAnchor, constant: 10)
        NSLayoutConstraint.activate([
            brandHeaderView.leadingAnchor.constraint(equalTo: search.leadingAnchor, constant: -iconClearSpace),
            brandHeaderView.trailingAnchor.constraint(equalTo: search.trailingAnchor),
            brandTopConstraint,
            backButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            backButton.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -12),
            backButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 20),
            backTopConstraint,
            search.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            search.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            searchBelowBrandConstraint,
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        tableView.reloadData()
    }

    func setHostedBackAction(_ action: (() -> Void)?) {
        hostedBackAction = action
        let isHosted = action != nil
        brandHeaderView.isHidden = isHosted
        backButton.isHidden = !isHosted
        searchBelowBrandConstraint.isActive = !isHosted
        searchBelowBackConstraint.isActive = isHosted
    }

    @objc private func backClicked() {
        hostedBackAction?()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func updateEnabledTools(_ tools: Set<MysliTool>) {
        guard tools != enabledTools else { return }
        enabledTools = tools
        // If the currently viewed tool was just turned off, keep it visible inside the drawer.
        if let activeTool = selectedPage.tool, !enabledTools.contains(activeTool) {
            isDrawerExpanded = true
        }
        if !isSearching { reloadNavigationRows() }
    }

    func setDrawerExpanded(_ expanded: Bool) {
        guard expanded != isDrawerExpanded else { return }
        isDrawerExpanded = expanded
        if !isSearching { reloadNavigationRows() }
    }

    func toggleDrawer() {
        setDrawerExpanded(!isDrawerExpanded)
    }

    func select(_ page: SettingsPage) {
        selectedPage = page
        if !isSearching, let tool = page.tool, !enabledTools.contains(tool), !isDrawerExpanded {
            isDrawerExpanded = true
            reloadNavigationRows()
            return
        }
        guard !isSearching, let row = row(of: page), tableView.selectedRow != row else { return }
        reloading = true
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
        reloading = false
    }

    /// The table row of `page`, or nil while search results replace the pages or the tool is in the closed drawer.
    func row(of page: SettingsPage) -> Int? {
        rows.firstIndex {
            if case .page(let candidate) = $0 { return candidate == page }
            return false
        }
    }

    /// The table row of the turned-off tools drawer toggle, or nil when all tools are enabled or while searching.
    var drawerToggleRow: Int? {
        rows.firstIndex {
            if case .drawerToggle = $0 { return true }
            return false
        }
    }

    private func reloadNavigationRows() {
        let nextRows = SettingsSidebarRow.navigation(enabledTools: enabledTools, drawerExpanded: isDrawerExpanded)
        reloading = true
        rows = nextRows
        tableView.reloadData()
        if let row = row(of: selectedPage) {
            tableView.allowsEmptySelection = false
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            tableView.scrollRowToVisible(row)
        } else {
            tableView.allowsEmptySelection = true
            tableView.deselectAll(nil)
        }
        reloading = false
        NSAccessibility.post(element: tableView, notification: .layoutChanged)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        guard rows.indices.contains(row), case .header = rows[row] else { return false }
        return true
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        guard rows.indices.contains(row) else { return false }
        switch rows[row] {
        case .header: return false
        case .drawerToggle:
            // Clicking the drawer row toggles the turned-off tools without losing the active page.
            toggleDrawer()
            return false
        case .page, .result: return true
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !reloading else { return }
        let row = tableView.selectedRow
        guard rows.indices.contains(row), case .page = rows[row] else { return }
        onSelect?(rows[row])
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let page: SettingsPage
        switch rows[row] {
        case .header(let title): return headerCell(title)
        case .drawerToggle(let count, let expanded): return drawerToggleCell(count: count, expanded: expanded)
        case .page(let shown): page = shown
        case .result(let destination): page = destination.item.page
        }
        let item = rows[row].item
        let identifier = NSUserInterfaceItemIdentifier(item == nil ? "pageCell" : "searchCell")
        let cell: SettingsNavigationCell
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? SettingsNavigationCell {
            cell = reused
        } else {
            cell = SettingsNavigationCell()
            cell.identifier = identifier
            let icon = NSImageView()
            icon.setAccessibilityElement(false)
            let label = NSTextField(labelWithString: "")
            label.font = .systemFont(ofSize: NSFont.systemFontSize)
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            cell.imageView = icon
            cell.textField = label
            let copy = SettingsLayout.stack([label], spacing: 2)
            if item != nil {
                let pageName = cell.pageLabel
                pageName.font = .systemFont(ofSize: 11)
                pageName.textColor = .secondaryLabelColor
                pageName.lineBreakMode = .byTruncatingTail
                SettingsLayout.add(pageName, to: copy)
            }
            label.widthAnchor.constraint(equalTo: copy.widthAnchor).isActive = true
            for child in [icon, copy] {
                child.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(child)
            }
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 20),
                icon.heightAnchor.constraint(equalToConstant: 20),
                copy.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
                copy.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                copy.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }
        let isDisabledTool = item == nil && page.tool.map { !enabledTools.contains($0) } == true
        cell.imageView?.image = page.icon(size: 20)
        cell.imageView?.alphaValue = isDisabledTool ? 0.55 : 1
        cell.textField?.stringValue = item?.title ?? page.title
        cell.textField?.textColor = isDisabledTool ? .secondaryLabelColor : .labelColor
        if let item {
            cell.pageLabel.stringValue = switch item.kind {
            case .setting: page.title
            case .page: "Settings page"
            case .guide: "\(page.title) · Guide"
            }
            cell.toolTip = "\(page.title) > \(item.title)"
            cell.setAccessibilityLabel("\(item.title), \(cell.pageLabel.stringValue)")
        } else if isDisabledTool {
            cell.setAccessibilityLabel("\(page.title), off")
        } else {
            cell.setAccessibilityLabel(page.title)
        }
        return cell
    }

    /// The source list styles the text of a group row as a section header.
    private func headerCell(_ title: String) -> NSView {
        let identifier = NSUserInterfaceItemIdentifier("headerCell")
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            reused.textField?.stringValue = title
            return reused
        }
        let cell = NSTableCellView()
        cell.identifier = identifier
        let label = NSTextField(labelWithString: title)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    private func drawerToggleCell(count: Int, expanded: Bool) -> NSView {
        let identifier = NSUserInterfaceItemIdentifier("drawerToggleCell")
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView()
            cell.identifier = identifier
            let chevron = NSImageView()
            chevron.setAccessibilityElement(false)
            chevron.contentTintColor = .secondaryLabelColor
            let label = NSTextField(labelWithString: "")
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            cell.imageView = chevron
            cell.textField = label
            for child in [chevron, label] {
                child.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(child)
            }
            NSLayoutConstraint.activate([
                chevron.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                chevron.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                chevron.widthAnchor.constraint(equalToConstant: 20),
                chevron.heightAnchor.constraint(equalToConstant: 20),
                label.leadingAnchor.constraint(equalTo: chevron.trailingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }
        let symbolName = expanded ? "chevron.down" : "chevron.right"
        let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        cell.imageView?.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        let title = "More tools (\(count))"
        cell.textField?.stringValue = title
        cell.setAccessibilityRole(.disclosureTriangle)
        cell.setAccessibilityLabel("\(title), \(expanded ? "expanded" : "collapsed")")
        return cell
    }

    func clearSearch() {
        guard isSearching || !searchField.stringValue.isEmpty else { return }
        searchField.stringValue = ""
        refreshSearchResults()
    }

    @objc func refreshSearchResults() {
        let searching = !searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        searchedAvailability = catalog.map { $0.isAvailable() }
        let available = zip(catalog, searchedAvailability).filter(\.1).map(\.0)
        let results = SettingsSearch.matches(searchField.stringValue, in: available.map(\.item)).map { available[$0] }
        let nextRows = searching
            ? results.map(SettingsSidebarRow.result)
            : SettingsSidebarRow.navigation(enabledTools: enabledTools, drawerExpanded: isDrawerExpanded)
        reloading = true
        tableView.allowsEmptySelection = true
        tableView.deselectAll(nil)
        if searching != isSearching {
            // A new row size style makes every loaded row again at once, so remove the old rows first.
            rows = []
            tableView.reloadData()
        }
        tableView.rowSizeStyle = searching ? .custom : .medium
        tableView.rowHeight = searching ? 46 : 24
        isSearching = searching
        rows = nextRows
        tableView.reloadData()
        tableView.setAccessibilityLabel(isSearching ? "Settings search results" : "Settings pages")
        let selection = isSearching ? (rows.isEmpty ? nil : 0) : row(of: selectedPage)
        if let selection {
            tableView.selectRowIndexes(IndexSet(integer: selection), byExtendingSelection: false)
            tableView.scrollRowToVisible(selection)
        }
        tableView.allowsEmptySelection = isSearching || selection == nil
        resultStatus.isHidden = !isSearching
        resultStatus.stringValue = rows.isEmpty ? "No results. Try another word."
            : "\(rows.count) \(rows.count == 1 ? "result" : "results")"
        reloading = false
        onSearchChanged?()
        NSAccessibility.post(element: tableView, notification: .layoutChanged)
    }

    /// Searches again when a setting appeared or went away since the last search.
    func refreshSearchResultsIfAvailabilityChanged() {
        guard isSearching, catalog.map({ $0.isAvailable() }) != searchedAvailability else { return }
        refreshSearchResults()
    }

    @objc private func activateRow() {
        let row = tableView.selectedRow
        guard rows.indices.contains(row), case .result = rows[row] else { return }
        onSelect?(rows[row])
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        handle(commandSelector)
    }

    private func handle(_ command: Selector) -> Bool {
        guard isSearching else { return false }
        switch command {
        case #selector(NSResponder.insertNewline(_:)):
            activateRow()
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            guard !rows.isEmpty else { return true }
            let step = command == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let row = min(max(tableView.selectedRow + step, 0), rows.count - 1)
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            tableView.scrollRowToVisible(row)
        default: return false
        }
        return true
    }

    private static let brandIconSize: CGFloat = 32

    private static func brandHeader() -> NSView {
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.setAccessibilityElement(false)
        icon.widthAnchor.constraint(equalToConstant: brandIconSize).isActive = true
        icon.heightAnchor.constraint(equalToConstant: brandIconSize).isActive = true
        let name = SettingsLayout.label(Bundle.main.appName, size: 15)
        name.font = .systemFont(ofSize: 15, weight: .semibold)
        let words = SettingsLayout.stack(spacing: 2)
        SettingsLayout.add(name, to: words)
        SettingsLayout.add(SettingsLayout.label("Meetings and voice for Mac", size: 11, secondary: true), to: words)
        words.setHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [icon, words])
        header.distribution = .fill
        header.alignment = .centerY
        header.spacing = 10
        return header
    }
}

@MainActor
enum SettingsSidebarRow {
    /// A section title. It cannot be selected.
    case header(String)
    case page(SettingsPage)
    /// Expands or collapses the drawer of turned-off tools.
    case drawerToggle(count: Int, expanded: Bool)
    case result(SettingsSearchDestination)

    static func navigation(enabledTools: Set<MysliTool>, drawerExpanded: Bool) -> [SettingsSidebarRow] {
        var result: [SettingsSidebarRow] = [.page(.general), .header("Core")]
        if enabledTools.contains(.meetings) { result.append(.page(.meetings)) }
        result.append(.page(.knowledgeBases))
        if enabledTools.contains(.dictation) { result.append(.page(.dictation)) }
        result.append(.page(.ai))

        let activeUtilities = MysliTool.utilityTools.filter { enabledTools.contains($0) }
        if !activeUtilities.isEmpty {
            result.append(.header("Utilities"))
            result += activeUtilities.map { .page(SettingsPage.page(for: $0)) }
        }

        let disabledTools = MysliTool.allCases.filter { !enabledTools.contains($0) }
        if !disabledTools.isEmpty {
            result.append(.drawerToggle(count: disabledTools.count, expanded: drawerExpanded))
            if drawerExpanded {
                result += disabledTools.map { .page(SettingsPage.page(for: $0)) }
            }
        }

        result += [.header("App"), .page(.permissions), .page(.help)]
        return result
    }

    var item: SettingsSearchItem? {
        guard case .result(let destination) = self else { return nil }
        return destination.item
    }
}

private final class SettingsNavigationCell: NSTableCellView {
    let pageLabel = NSTextField(labelWithString: "")
}

private final class SettingsNavigationTable: NSTableView {
    var onReturn: (() -> Bool)?

    override func keyDown(with event: NSEvent) {
        let key = event.charactersIgnoringModifiers
        if (key == "\r" || key == "\u{3}"), onReturn?() == true { return }
        super.keyDown(with: event)
    }
}
