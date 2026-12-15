import Cocoa

/// Direction B floating Launcher panel: detached Liquid Glass search capsule + morphing results drawer.
///
/// Takes key status without activating Mysli so the user's previous app remains frontmost.
/// Command key equivalents (`⌘K`, `⌘Return`, `⌘C`) route exclusively through `StatusMenu.applicationMenu()`.
@MainActor
final class LauncherPanel: FloatingPanel, LauncherCommandHandling {
    static let entranceScaleKey = "launcher.panel.entranceScale"

    private static let headerCellID = NSUserInterfaceItemIdentifier("LauncherHeaderCell")
    private static let itemCellID = NSUserInterfaceItemIdentifier("LauncherItemCell")
    private static let emptyCellID = NSUserInterfaceItemIdentifier("LauncherEmptyCell")
    private static let rowViewID = NSUserInterfaceItemIdentifier("LauncherRowView")

    private let controller: LauncherController
    private let screens: Screens
    private let reduceMotion: () -> Bool
    private let iconCache: LauncherIconCache

    private let rootStack = NSStackView()
    private let capsuleSurface: LauncherGlassSurface
    private let searchGlyph = NSImageView()
    let searchField = NSTextField()
    private let calcPill = LauncherCalcPillButton()
    /// Reserved vertical slot between capsule and drawer where Phase 2's quick-mode rail mounts.
    private let modeRailSlot = NSView()
    private let drawerSurface: LauncherGlassSurface
    private let tableView = NSTableView()
    private let selectionHighlightView = LauncherSelectionHighlightView()
    private let scrollView = NSScrollView()
    private let actionMenuOverlay: LauncherActionMenuOverlay

    private var drawerHeightConstraint: NSLayoutConstraint!
    private var tableFrameObserver: NSObjectProtocol?
    private var displayObserver: NSObjectProtocol?
    private var anchoredTopLeft: NSPoint?
    private var isDismissing = false

    private let searchPlaceholder = NSAttributedString(
        string: "Search apps, settings, actions, or calculate…",
        attributes: [
            .font: NSFont.systemFont(ofSize: LauncherMetrics.searchFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
    )

    init(
        controller: LauncherController,
        screens: Screens = SystemScreens(),
        iconCache: LauncherIconCache = LauncherIconCache(),
        reduceMotion: @escaping () -> Bool = { Motion.isReduced },
        reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency },
        increaseContrast: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    ) {
        self.controller = controller
        self.screens = screens
        self.iconCache = iconCache
        self.reduceMotion = reduceMotion
        self.capsuleSurface = LauncherGlassSurface(
            cornerRadius: LauncherMetrics.capsuleCornerRadius,
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast
        )
        self.drawerSurface = LauncherGlassSurface(
            cornerRadius: LauncherMetrics.drawerCornerRadius,
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast
        )
        self.actionMenuOverlay = LauncherActionMenuOverlay(
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast
        )

        super.init(contentRect: NSRect(
            origin: .zero,
            size: NSSize(width: LauncherMetrics.width, height: LauncherMetrics.capsuleHeight + LauncherMetrics.surfaceGap + 240)
        ))

        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        buildChrome()

        iconCache.onIconReady = { [weak self] path in
            self?.reloadRows(forIconPath: path)
        }
        displayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyDisplayOptions() }
        }
    }

    isolated deinit {
        if let tableFrameObserver {
            NotificationCenter.default.removeObserver(tableFrameObserver)
        }
        if let displayObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(displayObserver)
        }
    }

    override var canBecomeKey: Bool { true }

    func bindController() {
        controller.onStateChanged = { [weak self] in self?.reload() }
        controller.onSelectionChanged = { [weak self] in self?.syncSelection(animated: true) }
        controller.onPanelShouldClose = { [weak self] in self?.dismiss() }
    }

    override func resignKey() {
        super.resignKey()
        dismiss()
    }

    override func cancelOperation(_ sender: Any?) {
        controller.escapePressed()
    }

    // MARK: - LauncherCommandHandling (routed via StatusMenu.applicationMenu())

    @objc func toggleLauncherActions(_ sender: Any?) {
        controller.toggleActionMenu()
    }

    @objc func runLauncherSecondaryAction(_ sender: Any?) {
        controller.runPrimarySecondaryAction()
    }

    // MARK: - Presentation

    func show() {
        assert(controller.onStateChanged != nil, "call bindController() before show()")
        controller.prepareForPresentation()
        searchField.stringValue = controller.query
        reload()

        if let topLeft = targetTopLeft(mouseLocation: NSEvent.mouseLocation) {
            anchoredTopLeft = topLeft
            updatePanelFrameForCurrentHeight()
        }

        let animateEntrance = !reduceMotion()
        let wasVisible = isVisible
        if !wasVisible {
            setAlphaImmediately(animateEntrance ? 0 : 1)
        }

        makeKeyAndOrderFront(nil)
        makeFirstResponder(searchField)
        if controller.consumeSelectAllFlag() {
            searchField.selectText(nil)
        }

        guard !wasVisible, animateEntrance else { return }
        fadeIn(duration: LauncherMetrics.entranceFadeDuration, timingFunction: Motion.easeOut)
        animateEntranceScale()
    }

    func dismiss() {
        guard !isDismissing else { return }
        isDismissing = true
        makeFirstResponder(nil)
        clearEntranceAnimation()
        selectionHighlightView.cancelSlideAnimation()
        orderOut(nil)
        setAlphaImmediately(1)
        controller.noteDismissed()
        isDismissing = false
    }

    func toggle() {
        if isVisible {
            dismiss()
        } else {
            show()
        }
    }

    // MARK: - Reload & Layout

    func reload() {
        if searchField.stringValue != controller.query {
            searchField.stringValue = controller.query
        }
        calcPill.configure(result: controller.calculation, selected: controller.isCalculationSelected)
        prewarmVisibleIcons()

        let showDrawer = shouldShowDrawer
        drawerSurface.isHidden = !showDrawer
        actionMenuOverlay.update(
            items: controller.actionMenuItems,
            selectedIndex: controller.actionMenuSelectionIndex,
            visible: controller.isActionMenuOpen
        )
        if showDrawer {
            let targetDrawerHeight = desiredDrawerHeight()
            drawerHeightConstraint.constant = targetDrawerHeight
        }

        updatePanelFrameForCurrentHeight()
        contentView?.layoutSubtreeIfNeeded()
        tableView.reloadData()
        syncSelection(animated: false)
        if controller.selectedRowIndex == controller.rows.firstIndex(where: \.isSelectable) {
            tableView.scrollRowToVisible(0)
        }
    }

    private var shouldShowDrawer: Bool {
        if controller.isActionMenuOpen { return true }
        if !controller.rows.isEmpty { return true }
        // In Direction B, when an inline calc answer is shown and there are no list matches,
        // the drawer collapses completely so only the floating search capsule + calc pill appear.
        return controller.calculation == nil
    }

    private func desiredDrawerHeight() -> CGFloat {
        var contentHeight: CGFloat = LauncherMetrics.tableVerticalInset * 2
        if controller.rows.isEmpty {
            contentHeight += LauncherMetrics.emptyRowHeight
        } else {
            for row in controller.rows {
                switch row {
                case .sectionHeader: contentHeight += LauncherMetrics.sectionHeaderHeight
                case .item: contentHeight += LauncherMetrics.itemRowHeight
                }
            }
        }
        var height = min(contentHeight, LauncherMetrics.maxDrawerHeight)
        if controller.isActionMenuOpen {
            height = max(height, max(LauncherMetrics.actionMenuMinDrawerHeight, actionMenuOverlay.desiredHeight + 20))
        }
        return height
    }

    private func desiredPanelHeight() -> CGFloat {
        if drawerSurface.isHidden {
            return LauncherMetrics.capsuleHeight
        }
        return LauncherMetrics.capsuleHeight + LauncherMetrics.surfaceGap + drawerHeightConstraint.constant
    }

    private func updatePanelFrameForCurrentHeight() {
        let height = desiredPanelHeight()
        let topLeft = anchoredTopLeft ?? NSPoint(x: frame.minX, y: frame.maxY)
        let target = NSRect(x: topLeft.x, y: topLeft.y - height, width: LauncherMetrics.width, height: height)
        if frame != target {
            setFrame(target, display: true, animate: false)
        }
    }

    private func targetTopLeft(mouseLocation: CGPoint) -> NSPoint? {
        let layout = screens.all
        guard let screen = ScreenGeometry.under(mouseLocation, in: layout) ?? layout.first else { return nil }
        let visible = screen.visibleFrame
        let x = (visible.midX - LauncherMetrics.width / 2).rounded()
        let topY = (visible.maxY - visible.height * LauncherMetrics.topFraction).rounded()
        return NSPoint(x: x, y: topY)
    }

    private func syncSelection(animated: Bool) {
        calcPill.configure(result: controller.calculation, selected: controller.isCalculationSelected)
        if controller.isActionMenuOpen {
            actionMenuOverlay.syncSelection(controller.actionMenuSelectionIndex)
        }
        if !controller.isCalculationSelected,
           let row = controller.selectedRowIndex,
           row >= 0,
           row < tableView.numberOfRows,
           controller.rows.indices.contains(row),
           controller.rows[row].isSelectable {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            tableView.scrollRowToVisible(row)
            updateSelectionHighlight(row: row, animated: animated)
        } else {
            tableView.deselectAll(nil)
            selectionHighlightView.hide()
        }
    }

    private func repositionSelectionHighlightIfNeeded() {
        guard !controller.isCalculationSelected,
              let row = controller.selectedRowIndex,
              row >= 0,
              row < tableView.numberOfRows else { return }
        updateSelectionHighlight(row: row, animated: false)
    }

    private func updateSelectionHighlight(row: Int, animated: Bool) {
        let rowRect = tableView.rect(ofRow: row)
        guard rowRect.height > 0 else {
            selectionHighlightView.hide()
            return
        }
        let rectInClip = scrollView.contentView.convert(rowRect, from: tableView)
        selectionHighlightView.move(toRowRect: rectInClip, animated: animated, reduceMotion: reduceMotion())
    }

    private func prewarmVisibleIcons() {
        let paths = controller.visibleItems.compactMap(\.iconPath)
        iconCache.prewarm(paths: paths)
    }

    private func reloadRows(forIconPath path: String) {
        var indexes = IndexSet()
        for (index, row) in controller.rows.enumerated() {
            if case .item(let matched) = row, matched.item.iconPath == path {
                indexes.insert(index)
            }
        }
        guard !indexes.isEmpty else { return }
        tableView.reloadData(forRowIndexes: indexes, columnIndexes: IndexSet(integer: 0))
    }

    private func applyDisplayOptions() {
        capsuleSurface.applyDisplayOptions()
        drawerSurface.applyDisplayOptions()
        actionMenuOverlay.applyDisplayOptions()
    }

    // MARK: - Entrance Animation

    private func animateEntranceScale() {
        clearEntranceAnimation()
        guard let layer = contentView?.layer else { return }
        let size = layer.bounds.size == .zero
            ? NSSize(width: LauncherMetrics.width, height: desiredPanelHeight())
            : layer.bounds.size
        let spring = CASpringAnimation(
            perceptualDuration: LauncherMetrics.entranceDuration,
            bounce: LauncherMetrics.entranceBounce
        )
        spring.keyPath = "transform"
        spring.fromValue = layer.scaledAboutCenter(LauncherMetrics.entranceScale, size: size)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: Self.entranceScaleKey)
    }

    private func clearEntranceAnimation() {
        guard let layer = contentView?.layer else { return }
        layer.removeAnimation(forKey: Self.entranceScaleKey)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    // MARK: - Chrome Construction

    private func buildChrome() {
        let root = NSView(frame: .zero)
        root.wantsLayer = true

        configureCapsule()
        configureDrawer()

        modeRailSlot.isHidden = true
        modeRailSlot.translatesAutoresizingMaskIntoConstraints = false

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = LauncherMetrics.surfaceGap
        rootStack.detachesHiddenViews = true
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.addArrangedSubview(capsuleSurface)
        rootStack.addArrangedSubview(modeRailSlot)
        rootStack.addArrangedSubview(drawerSurface)

        root.addSubview(rootStack)
        contentView = root

        drawerHeightConstraint = drawerSurface.heightAnchor.constraint(equalToConstant: 240)

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: root.topAnchor),
            rootStack.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            capsuleSurface.widthAnchor.constraint(equalToConstant: LauncherMetrics.width),
            capsuleSurface.heightAnchor.constraint(equalToConstant: LauncherMetrics.capsuleHeight),

            drawerSurface.widthAnchor.constraint(equalToConstant: LauncherMetrics.width),
            drawerHeightConstraint,
        ])
    }

    private func configureCapsule() {
        searchGlyph.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        searchGlyph.contentTintColor = .secondaryLabelColor
        searchGlyph.imageScaling = .scaleProportionallyUpOrDown
        searchGlyph.translatesAutoresizingMaskIntoConstraints = false

        searchField.isBezeled = false
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: LauncherMetrics.searchFontSize)
        searchField.textColor = .labelColor
        searchField.maximumNumberOfLines = 1
        searchField.cell?.usesSingleLineMode = true
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        searchField.placeholderAttributedString = searchPlaceholder
        searchField.delegate = self
        searchField.setAccessibilityLabel("Search Launcher")
        searchField.translatesAutoresizingMaskIntoConstraints = false

        calcPill.onPress = { [weak self] in self?.calcPillClicked() }
        calcPill.isHidden = true
        calcPill.setContentHuggingPriority(.required, for: .horizontal)
        calcPill.setContentCompressionResistancePriority(.required, for: .horizontal)
        calcPill.translatesAutoresizingMaskIntoConstraints = false

        let row = NSStackView(views: [searchGlyph, searchField, calcPill])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = LauncherMetrics.searchIconGap
        row.detachesHiddenViews = true
        row.translatesAutoresizingMaskIntoConstraints = false

        capsuleSurface.content.addSubview(row)
        NSLayoutConstraint.activate([
            searchGlyph.widthAnchor.constraint(equalToConstant: LauncherMetrics.searchGlyphSize),
            searchGlyph.heightAnchor.constraint(equalToConstant: LauncherMetrics.searchGlyphSize),
            row.leadingAnchor.constraint(equalTo: capsuleSurface.content.leadingAnchor, constant: LauncherMetrics.capsuleHorizontalInset),
            row.trailingAnchor.constraint(equalTo: capsuleSurface.content.trailingAnchor, constant: -LauncherMetrics.capsuleHorizontalInset),
            row.centerYAnchor.constraint(equalTo: capsuleSurface.content.centerYAnchor),
        ])
    }

    private func configureDrawer() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("LauncherColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.intercellSpacing = .zero
        tableView.gridStyleMask = []
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.selectionHighlightStyle = .regular
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.backgroundColor = .clear
        tableView.floatsGroupRows = false
        tableView.refusesFirstResponder = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)
        tableView.doubleAction = #selector(rowDoubleClicked)
        tableView.setAccessibilityLabel("Launcher results")

        scrollView.documentView = tableView
        scrollView.contentView.addSubview(selectionHighlightView, positioned: .below, relativeTo: tableView)
        tableView.postsFrameChangedNotifications = true
        tableFrameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: tableView,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.repositionSelectionHighlightIfNeeded() }
        }
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        actionMenuOverlay.onSelectIndex = { [weak self] index in
            self?.controller.selectActionMenuRow(index)
        }
        actionMenuOverlay.onExecuteIndex = { [weak self] index in
            self?.controller.executeActionMenuItem(at: index)
        }
        actionMenuOverlay.translatesAutoresizingMaskIntoConstraints = false

        drawerSurface.content.addSubview(scrollView)
        drawerSurface.content.addSubview(actionMenuOverlay)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: drawerSurface.content.leadingAnchor, constant: LauncherMetrics.tableHorizontalInset),
            scrollView.trailingAnchor.constraint(equalTo: drawerSurface.content.trailingAnchor, constant: -LauncherMetrics.tableHorizontalInset),
            scrollView.topAnchor.constraint(equalTo: drawerSurface.content.topAnchor, constant: LauncherMetrics.tableVerticalInset),
            scrollView.bottomAnchor.constraint(equalTo: drawerSurface.content.bottomAnchor, constant: -LauncherMetrics.tableVerticalInset),

            actionMenuOverlay.trailingAnchor.constraint(equalTo: drawerSurface.content.trailingAnchor, constant: -10),
            actionMenuOverlay.bottomAnchor.constraint(equalTo: drawerSurface.content.bottomAnchor, constant: -10),
        ])
    }

    // MARK: - Pointer Actions

    @objc private func calcPillClicked() {
        controller.copyCalculation()
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow
        guard controller.rows.indices.contains(row), controller.rows[row].isSelectable else { return }
        controller.selectRow(row)
    }

    @objc private func rowDoubleClicked() {
        let row = tableView.clickedRow
        guard controller.rows.indices.contains(row), controller.rows[row].isSelectable else { return }
        controller.selectRow(row)
        controller.enterPressed()
    }
}

// MARK: - NSTextFieldDelegate

extension LauncherPanel: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        controller.setQuery(searchField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveUp(_:)):
            controller.moveSelectionUp()
        case #selector(NSResponder.moveDown(_:)):
            controller.moveSelectionDown()
        case #selector(NSResponder.insertNewline(_:)):
            controller.enterPressed()
        case #selector(NSResponder.cancelOperation(_:)):
            controller.escapePressed()
        default:
            return false
        }
        return true
    }
}

// MARK: - NSTableViewDataSource & NSTableViewDelegate

extension LauncherPanel: NSTableViewDataSource {
    func numberOfRows(in tableView: NSTableView) -> Int {
        max(controller.rows.count, 1)
    }
}

extension LauncherPanel: NSTableViewDelegate {
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        if let reused = tableView.makeView(withIdentifier: Self.rowViewID, owner: self) as? LauncherTableRowView {
            return reused
        }
        let rowView = LauncherTableRowView()
        rowView.identifier = Self.rowViewID
        return rowView
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        guard controller.rows.indices.contains(row) else { return false }
        if case .sectionHeader = controller.rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        controller.rows.indices.contains(row) && controller.rows[row].isSelectable
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard controller.rows.indices.contains(row) else { return LauncherMetrics.emptyRowHeight }
        switch controller.rows[row] {
        case .sectionHeader: return LauncherMetrics.sectionHeaderHeight
        case .item: return LauncherMetrics.itemRowHeight
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard controller.rows.indices.contains(row) else {
            let cell = (tableView.makeView(withIdentifier: Self.emptyCellID, owner: self) as? LauncherEmptyCellView)
                ?? LauncherEmptyCellView(identifier: Self.emptyCellID)
            cell.configure(message: controller.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                           ? "No suggestions yet"
                           : "No matching apps, settings, or actions")
            return cell
        }

        switch controller.rows[row] {
        case .sectionHeader(let title):
            let cell = (tableView.makeView(withIdentifier: Self.headerCellID, owner: self) as? LauncherSectionHeaderCellView)
                ?? LauncherSectionHeaderCellView(identifier: Self.headerCellID)
            cell.configure(title: title)
            return cell

        case .item(let matched):
            let cell = (tableView.makeView(withIdentifier: Self.itemCellID, owner: self) as? LauncherItemCellView)
                ?? LauncherItemCellView(identifier: Self.itemCellID)
            let icon = matched.item.iconPath.flatMap { iconCache.icon(forPath: $0) }
            cell.configure(matched: matched, icon: icon)
            return cell
        }
    }
}
