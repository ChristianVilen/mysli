import Cocoa

/// In-panel action list overlay toggled by `Command+K`. Rendered as a crisp `.popover` material
/// (or solid surface under Reduce Transparency) with a drop shadow so it never nests
/// `NSGlassEffectView` inside `drawerSurface`'s glass.
@MainActor
final class LauncherActionMenuOverlay: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("LauncherActionMenuCell")
    private static let rowIdentifier = NSUserInterfaceItemIdentifier("LauncherActionMenuRow")
    private static let cornerRadius: CGFloat = 12

    private let cardView = NSView()
    private let materialView = NSVisualEffectView()
    private let reduceTransparency: () -> Bool
    private let increaseContrast: () -> Bool

    private let headerLabel = NSTextField(labelWithString: "ACTIONS")
    private let escCap = LauncherKeycapView(text: "Esc")
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private var heightConstraint: NSLayoutConstraint!

    private var items: [LauncherActionMenuItem] = []
    private var selectedIndex = 0
    var onSelectIndex: ((Int) -> Void)?
    var onExecuteIndex: ((Int) -> Void)?

    var desiredHeight: CGFloat {
        min(CGFloat(items.count) * LauncherMetrics.actionMenuRowHeight + 44, LauncherMetrics.actionMenuMaxHeight)
    }

    init(
        reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency },
        increaseContrast: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    ) {
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        isHidden = true

        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = Self.cornerRadius
        cardView.layer?.masksToBounds = true
        cardView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cardView)

        materialView.material = .popover
        materialView.blendingMode = .withinWindow
        materialView.state = .active
        materialView.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(materialView)

        headerLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        headerLabel.textColor = .secondaryLabelColor
        headerLabel.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [headerLabel, spacer, escCap])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.distribution = .fill
        header.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ActionColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.rowHeight = LauncherMetrics.actionMenuRowHeight
        tableView.intercellSpacing = .zero
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = false
        tableView.refusesFirstResponder = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)

        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        for child in [header, divider, scrollView] {
            cardView.addSubview(child)
        }

        heightConstraint = heightAnchor.constraint(equalToConstant: 120)

        NSLayoutConstraint.activate([
            cardView.leadingAnchor.constraint(equalTo: leadingAnchor),
            cardView.trailingAnchor.constraint(equalTo: trailingAnchor),
            cardView.topAnchor.constraint(equalTo: topAnchor),
            cardView.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: LauncherMetrics.actionMenuWidth),
            heightConstraint,

            materialView.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
            materialView.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
            materialView.topAnchor.constraint(equalTo: cardView.topAnchor),
            materialView.bottomAnchor.constraint(equalTo: cardView.bottomAnchor),

            header.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -10),
            header.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 8),

            divider.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
            divider.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            divider.heightAnchor.constraint(equalToConstant: 1),

            scrollView.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 6),
            scrollView.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -6),
            scrollView.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 4),
            scrollView.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -6),
        ])

        setAccessibilityElement(false)
        tableView.setAccessibilityRole(.menu)
        tableView.setAccessibilityLabel("Launcher actions menu")
        applyDisplayOptions()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(items: [LauncherActionMenuItem], selectedIndex: Int, visible: Bool) {
        self.items = items
        self.selectedIndex = selectedIndex
        let wasHidden = isHidden
        isHidden = !visible || items.isEmpty
        guard !isHidden else { return }

        heightConstraint.constant = desiredHeight
        tableView.reloadData()
        syncSelection(selectedIndex)
        if wasHidden, items.indices.contains(selectedIndex) {
            NSAccessibility.post(
                element: tableView,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: "Actions menu opened, \(items[selectedIndex].title)",
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ]
            )
        }
    }

    func syncSelection(_ index: Int) {
        selectedIndex = index
        guard items.indices.contains(index) else { return }
        tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        tableView.scrollRowToVisible(index)
    }

    func applyDisplayOptions() {
        let solid = reduceTransparency()
        let highContrast = increaseContrast()
        materialView.isHidden = solid

        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cardView.layer?.backgroundColor = solid ? NSColor.controlBackgroundColor.cgColor : nil
            cardView.layer?.borderWidth = highContrast ? 1.5 : 0.5
            let borderColor: NSColor = if highContrast {
                .labelColor
            } else {
                NSColor.labelColor.withAlphaComponent(isDark ? 0.18 : 0.14)
            }
            cardView.layer?.borderColor = borderColor.cgColor

            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = isDark ? 0.42 : 0.18
            layer?.shadowRadius = 12
            layer?.shadowOffset = CGSize(width: 0, height: -4)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDisplayOptions()
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow
        guard items.indices.contains(row) else { return }
        onSelectIndex?(row)
        onExecuteIndex?(row)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        if let reused = tableView.makeView(withIdentifier: Self.rowIdentifier, owner: self) as? ActionMenuRowView {
            return reused
        }
        let view = ActionMenuRowView()
        view.identifier = Self.rowIdentifier
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? ActionMenuCellView)
            ?? ActionMenuCellView(identifier: Self.cellIdentifier)
        cell.configure(items[row])
        return cell
    }
}

private final class ActionMenuRowView: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        isSelected ? .emphasized : .normal
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected else { return }
        let rect = bounds.insetBy(dx: 2, dy: 1)
        NSColor.selectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
    }
}

private final class ActionMenuCellView: NSTableCellView {
    private let icon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let shortcutCap = LauncherKeycapView(text: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        icon.imageScaling = .scaleProportionallyDown
        titleLabel.font = .systemFont(ofSize: 12.5)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        textField = titleLabel
        imageView = icon

        let stack = NSStackView(views: [icon, titleLabel, shortcutCap])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.distribution = .fill
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 15),
            icon.heightAnchor.constraint(equalToConstant: 15),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    func configure(_ action: LauncherActionMenuItem) {
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        icon.image = NSImage(systemSymbolName: action.symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        titleLabel.stringValue = action.title
        if let hint = action.shortcutHint {
            shortcutCap.setText(hint)
            shortcutCap.isHidden = false
        } else {
            shortcutCap.isHidden = true
        }
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(action.title)
        applyColors()
    }

    private func applyColors() {
        let highlighted = backgroundStyle == .emphasized
        titleLabel.textColor = highlighted ? .alternateSelectedControlTextColor : .labelColor
        icon.contentTintColor = highlighted ? .alternateSelectedControlTextColor : .secondaryLabelColor
        shortcutCap.setEmphasized(highlighted)
    }
}
