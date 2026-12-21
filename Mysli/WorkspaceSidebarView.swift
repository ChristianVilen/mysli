import AppKit

enum WorkspaceTab: Int, Equatable, CaseIterable {
    case home
    case meetings
    case ask
    case settings

    static let primaryItems: [WorkspaceTab] = [.home, .meetings, .ask]

    var title: String {
        switch self {
        case .home: "Home"
        case .meetings: "Meetings"
        case .ask: "Ask"
        case .settings: "Settings"
        }
    }

    var symbolName: String {
        switch self {
        case .home: "house"
        case .meetings: "waveform"
        case .ask: "sparkles"
        case .settings: "gearshape"
        }
    }
}

/// Sidebar navigation for the unified workspace window using a native `.sourceList` table.
@MainActor
final class WorkspaceSidebarController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private static let brandIconSize: CGFloat = 20

    var onSelect: ((WorkspaceTab) -> Void)?
    private(set) var selectedItem: WorkspaceTab = .home

    let tableView: NSTableView
    let settingsButton = HoverRowButton(cornerRadius: 8)

    private var reloading = false

    init() {
        let navTable = WorkspaceSidebarTable()
        tableView = navTable
        super.init(nibName: nil, bundle: nil)

        let root = NSView(frame: .zero)
        view = root

        tableView.style = .sourceList
        tableView.rowSizeStyle = .medium
        tableView.floatsGroupRows = false
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.allowsEmptySelection = false
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.setAccessibilityLabel("Workspace navigation")
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("workspace-nav"))
        tableView.addTableColumn(column)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(activateRow)
        navTable.onReturn = { [weak self] in
            self?.activateSelectedRow() ?? false
        }

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        let brand = Self.makeBrandRow()

        let footerSeparator = NSBox()
        footerSeparator.boxType = .separator

        let gearIcon = NSImageView()
        let gearConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        gearIcon.image = NSImage(systemSymbolName: WorkspaceTab.settings.symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(gearConfig)
        gearIcon.contentTintColor = .labelColor
        gearIcon.translatesAutoresizingMaskIntoConstraints = false
        gearIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        gearIcon.setContentHuggingPriority(.required, for: .horizontal)
        gearIcon.setContentCompressionResistancePriority(.required, for: .horizontal)

        let settingsLabel = NSTextField(labelWithString: WorkspaceTab.settings.title)
        settingsLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
        settingsLabel.textColor = .labelColor
        settingsLabel.lineBreakMode = .byTruncatingTail
        settingsLabel.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        settingsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let shortcutHint = NSTextField(labelWithString: "⌘,")
        shortcutHint.font = .systemFont(ofSize: 11)
        shortcutHint.textColor = .secondaryLabelColor
        shortcutHint.setContentHuggingPriority(.required, for: .horizontal)
        shortcutHint.setContentCompressionResistancePriority(.required, for: .horizontal)

        let footerRow = NSStackView(views: [gearIcon, settingsLabel, shortcutHint])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.distribution = .fill
        footerRow.spacing = 8
        footerRow.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        SettingsLayout.fill(footerRow, in: settingsButton)
        HoverRowButton.hideInternalAccessibility(in: footerRow)

        settingsButton.target = self
        settingsButton.action = #selector(settingsClicked)
        settingsButton.setAccessibilityLabel("Settings")
        settingsButton.toolTip = "Settings (⌘,)"

        for child in [brand, scroll, footerSeparator, settingsButton] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }

        // Align the 20 pt brand icon box with the 20 pt nav and Settings icon boxes on one 16 pt rail
        // so both visible icons (~18-19 pt) and labels (44 pt) line up down the sidebar.
        NSLayoutConstraint.activate([
            brand.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 10),
            brand.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            brand.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            scroll.topAnchor.constraint(equalTo: brand.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footerSeparator.topAnchor, constant: -6),

            footerSeparator.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            footerSeparator.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            footerSeparator.bottomAnchor.constraint(equalTo: settingsButton.topAnchor, constant: -6),

            settingsButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            settingsButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            settingsButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            settingsButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 30)
        ])

        tableView.reloadData()
        setSelected(.home)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setSelected(_ item: WorkspaceTab) {
        selectedItem = item
        guard let index = WorkspaceTab.primaryItems.firstIndex(of: item) else {
            reloading = true
            tableView.allowsEmptySelection = true
            tableView.deselectAll(nil)
            reloading = false
            return
        }
        reloading = true
        tableView.allowsEmptySelection = false
        if tableView.selectedRow != index {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        reloading = false
    }

    func selectItem(_ item: WorkspaceTab) {
        setSelected(item)
        onSelect?(item)
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        WorkspaceTab.primaryItems.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard WorkspaceTab.primaryItems.indices.contains(row) else { return nil }
        let item = WorkspaceTab.primaryItems[row]
        let cell = NSTableCellView()
        let icon = NSImageView()
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        icon.image = NSImage(systemSymbolName: item.symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        icon.contentTintColor = .labelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let label = NSTextField(labelWithString: item.title)
        label.font = .systemFont(ofSize: 13)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false

        cell.imageView = icon
        cell.textField = label
        cell.addSubview(icon)
        cell.addSubview(label)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        cell.setAccessibilityLabel(item.title)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !reloading else { return }
        _ = activateSelectedRow()
    }

    @objc private func activateRow() {
        _ = activateSelectedRow()
    }

    @discardableResult
    private func activateSelectedRow() -> Bool {
        let row = tableView.selectedRow
        guard WorkspaceTab.primaryItems.indices.contains(row) else { return false }
        let item = WorkspaceTab.primaryItems[row]
        selectedItem = item
        onSelect?(item)
        return true
    }

    @objc private func settingsClicked() {
        selectItem(.settings)
    }

    private static func makeBrandRow() -> NSView {
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.setAccessibilityElement(false)
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: brandIconSize),
            icon.heightAnchor.constraint(equalToConstant: brandIconSize)
        ])

        let title = NSTextField(labelWithString: Bundle.main.appName)
        title.font = .systemFont(ofSize: 13.5, weight: .semibold)
        title.textColor = .labelColor
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [icon, title])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }
}

private final class WorkspaceSidebarTable: NSTableView {
    var onReturn: (() -> Bool)?

    override func keyDown(with event: NSEvent) {
        let key = event.charactersIgnoringModifiers
        if (key == "\r" || key == "\u{3}"), onReturn?() == true { return }
        super.keyDown(with: event)
    }
}
