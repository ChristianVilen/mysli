import Cocoa

/// Direction B floating Launcher panel: detached Liquid Glass search capsule + morphing results drawer.
///
/// Takes key status without activating Mysli so the user's previous app remains frontmost.
/// Command key equivalents (`⌘K`, `⌘Return`, `⌘Y`) route through `StatusMenu.applicationMenu()`,
/// while `⌘C` stays on the search field's text editor.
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
    private let modeBadge: LauncherModeBadgeView
    private let searchGlyph = NSImageView()
    let searchField = NSTextField()
    private let calcPill = LauncherCalcPillButton()
    private let modeRail: LauncherModeRailView
    private let drawerSurface: LauncherGlassSurface
    private let tableView = NSTableView()
    private let selectionHighlightView = SlidingSelectionHighlightView(style: .init(
        horizontalInset: LauncherMetrics.selectionInset,
        verticalInset: LauncherMetrics.selectionVerticalInset,
        cornerRadius: LauncherMetrics.selectionRadius,
        springDuration: LauncherMetrics.selectionSpringDuration,
        springBounce: LauncherMetrics.selectionSpringBounce
    ))
    private let scrollView = NSScrollView()
    private let filePreviewPane: LauncherFilePreviewPane
    private let expandedFilePreviewView: LauncherExpandedFilePreviewView
    private let protectedFoldersBar = NSView()
    private let protectedFoldersLabel = NSTextField(labelWithString: "")
    private let protectedFoldersButton = NSButton(title: "Allow", target: nil, action: nil)
    private let emojiGridView: LauncherEmojiGridView
    private let footer = LauncherFooterView()
    private let actionMenuOverlay: LauncherActionMenuOverlay

    private var drawerHeightConstraint: NSLayoutConstraint!
    private var footerHeightConstraint: NSLayoutConstraint!
    private var scrollViewFullTrailingConstraint: NSLayoutConstraint!
    private var scrollViewSplitTrailingConstraint: NSLayoutConstraint!
    private var scrollViewBottomToDrawerConstraint: NSLayoutConstraint!
    private var scrollViewBottomToBannerConstraint: NSLayoutConstraint!
    private var filePreviewBottomConstraint: NSLayoutConstraint!
    private var filePreviewBottomToBannerConstraint: NSLayoutConstraint!
    private var expandedPreviewBottomConstraint: NSLayoutConstraint!
    private var actionMenuBottomConstraint: NSLayoutConstraint!
    private var tableFrameObserver: NSObjectProtocol?
    private var displayObserver: NSObjectProtocol?
    private var anchoredTopLeft: NSPoint?
    private var anchoredVisibleFrame: NSRect?
    private var isDismissing = false
    private var wasExpandedPreviewOpen = false
    private var didAutoFocusQuickLookForPath: String?

    private static func makeSearchPlaceholder(_ text: String) -> NSAttributedString {
        NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: LauncherMetrics.searchFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
    }

    private var cachedPlaceholder: (text: String, attributed: NSAttributedString)?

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
        self.modeBadge = LauncherModeBadgeView(increaseContrast: increaseContrast)
        self.modeRail = LauncherModeRailView(
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast
        )
        self.drawerSurface = LauncherGlassSurface(
            cornerRadius: LauncherMetrics.drawerCornerRadius,
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast
        )
        self.filePreviewPane = LauncherFilePreviewPane(
            reduceMotion: reduceMotion,
            increaseContrast: increaseContrast
        )
        self.expandedFilePreviewView = LauncherExpandedFilePreviewView(
            reduceMotion: reduceMotion,
            increaseContrast: increaseContrast
        )
        self.emojiGridView = LauncherEmojiGridView(increaseContrast: increaseContrast)
        self.actionMenuOverlay = LauncherActionMenuOverlay(
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast
        )

        super.init(contentRect: NSRect(
            origin: .zero,
            size: NSSize(
                width: LauncherMetrics.width,
                height: LauncherMetrics.capsuleHeight + LauncherMetrics.surfaceGap + LauncherMetrics.modeRailHeight + LauncherMetrics.surfaceGap + 240
            )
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
        controller.onPreviewChanged = { [weak self] in self?.syncFilePreviewPane() }
        controller.onPanelShouldClose = { [weak self] in self?.dismiss() }
        controller.fileIconProvider = { [iconCache] path in iconCache.icon(forPath: path) }
    }

    override func resignKey() {
        super.resignKey()
        dismiss()
    }

    override func cancelOperation(_ sender: Any?) {
        controller.escapePressed()
    }

    override func sendEvent(_ event: NSEvent) {
        // When an embedded QLPreviewView (or its out-of-process NSRemoteView) holds first responder,
        // intercept Esc / Return / Numpad Enter / Tab / Shift+Tab before ViewBridge swallows them,
        // while keeping arrow keys, PageUp/PageDown, Home/End, and Space flowing to Quick Look.
        if event.type == .keyDown,
           controller.isExpandedFilePreviewOpen,
           !controller.isActionMenuOpen,
           firstResponder !== searchField.currentEditor() {
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && mods.isEmpty {
                controller.escapePressed()
                return
            }
            if (event.keyCode == 36 || event.keyCode == 76) && mods.isEmpty {
                controller.enterPressed()
                return
            }
            if event.keyCode == 48 && mods.intersection([.command, .option, .control]).isEmpty {
                controller.cycleMode(forward: !mods.contains(.shift))
                return
            }
        }
        super.sendEvent(event)
    }

    // MARK: - LauncherCommandHandling (routed via StatusMenu.applicationMenu())

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleLauncherQuickLook(_:)):
            return controller.canToggleQuickLook
        default:
            return super.validateMenuItem(menuItem)
        }
    }

    @objc func toggleLauncherActions(_ sender: Any?) {
        controller.toggleActionMenu()
    }

    @objc func runLauncherSecondaryAction(_ sender: Any?) {
        controller.runPrimarySecondaryAction()
    }

    @objc func toggleLauncherQuickLook(_ sender: Any?) {
        controller.toggleQuickLook()
    }

    // MARK: - Presentation

    func show(mode: LauncherMode = .all) {
        assert(controller.onStateChanged != nil, "call bindController() before show()")
        let wasVisible = isVisible
        if !wasVisible, let anchor = targetAnchor(mouseLocation: NSEvent.mouseLocation) {
            anchoredTopLeft = anchor.topLeft
            anchoredVisibleFrame = anchor.visibleFrame
        }
        controller.prepareForPresentation(initialMode: mode)

        let animateEntrance = !reduceMotion()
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
        animateEntranceScale(
            key: Self.entranceScaleKey,
            fromScale: LauncherMetrics.entranceScale,
            fallbackSize: NSSize(width: LauncherMetrics.width, height: desiredPanelHeight()),
            duration: LauncherMetrics.entranceDuration,
            bounce: LauncherMetrics.entranceBounce
        )
    }

    func dismiss() {
        guard !isDismissing else { return }
        isDismissing = true
        filePreviewPane.cancelTransition()
        expandedFilePreviewView.clear()
        wasExpandedPreviewOpen = false
        didAutoFocusQuickLookForPath = nil
        makeFirstResponder(nil)
        clearEntranceAnimation(key: Self.entranceScaleKey)
        selectionHighlightView.cancelSlideAnimation()
        orderOut(nil)
        setAlphaImmediately(1)
        controller.noteDismissed()
        isDismissing = false
    }

    func toggle(mode: LauncherMode = .all) {
        if isVisible {
            if mode != .all && controller.mode != mode {
                controller.switchToDirectMode(mode)
                makeKeyAndOrderFront(nil)
                makeFirstResponder(searchField)
                if controller.consumeSelectAllFlag() {
                    searchField.selectText(nil)
                }
            } else {
                dismiss()
            }
        } else {
            show(mode: mode)
        }
    }

    // MARK: - Reload & Layout

    func reload() {
        if searchField.stringValue != controller.query {
            searchField.stringValue = controller.query
            if let editor = searchField.currentEditor() as? NSTextView {
                editor.selectedRange = NSRange(location: (controller.query as NSString).length, length: 0)
            }
        }
        if isVisible, controller.consumeSelectAllFlag() {
            if searchField.currentEditor() == nil {
                makeFirstResponder(searchField)
            }
            if let editor = searchField.currentEditor() as? NSTextView {
                editor.selectedRange = NSRange(location: 0, length: (controller.query as NSString).length)
            } else {
                searchField.selectText(nil)
            }
        }
        let isEmoji = controller.mode == .emoji
        let isFiles = controller.mode == .files
        let isExpanded = controller.isExpandedFilePreviewOpen
        searchField.placeholderAttributedString = searchPlaceholder(for: controller.mode)
        searchField.setAccessibilityLabel(searchAccessibilityLabel(for: controller.mode))
        modeRail.configure(selectedMode: controller.mode)
        modeBadge.configure(mode: controller.mode)
        calcPill.configure(result: controller.calculation, selected: controller.isCalculationSelected)

        // The emoji grid and the expanded preview have their own strip of key hints.
        let showsFooter = !isEmoji && !isExpanded && !isCalcOnlyActionMenu
        footer.isHidden = !showsFooter
        footerHeightConstraint.constant = showsFooter ? LauncherMetrics.footerHeight : 0

        let showDrawer = shouldShowDrawer
        drawerSurface.isHidden = !showDrawer
        if showDrawer {
            drawerHeightConstraint.constant = desiredDrawerHeight() + footerHeightConstraint.constant
        }
        scrollView.isHidden = isEmoji || isCalcOnlyActionMenu || isExpanded
        filePreviewPane.isHidden = !isFiles || isExpanded
        expandedFilePreviewView.isHidden = !isExpanded
        let banner = controller.protectedFoldersBanner
        let showsProtectedBanner = banner != nil
        protectedFoldersBar.isHidden = !showsProtectedBanner
        if let banner {
            protectedFoldersLabel.stringValue = banner.message
            protectedFoldersButton.title = banner.buttonTitle
            protectedFoldersButton.setAccessibilityLabel("\(banner.buttonTitle) Files and Folders")
        }
        if isExpanded {
            scrollViewSplitTrailingConstraint.isActive = false
            scrollViewBottomToBannerConstraint.isActive = false
            scrollViewBottomToDrawerConstraint.isActive = true
            filePreviewBottomConstraint.isActive = false
            filePreviewBottomToBannerConstraint.isActive = false
            scrollViewFullTrailingConstraint.isActive = true
            expandedPreviewBottomConstraint.isActive = true
        } else if isFiles {
            expandedPreviewBottomConstraint.isActive = false
            scrollViewFullTrailingConstraint.isActive = false
            scrollViewSplitTrailingConstraint.isActive = true
            scrollViewBottomToDrawerConstraint.isActive = !showsProtectedBanner
            scrollViewBottomToBannerConstraint.isActive = showsProtectedBanner
            filePreviewBottomConstraint.isActive = !showsProtectedBanner
            filePreviewBottomToBannerConstraint.isActive = showsProtectedBanner
        } else {
            expandedPreviewBottomConstraint.isActive = false
            scrollViewSplitTrailingConstraint.isActive = false
            scrollViewBottomToBannerConstraint.isActive = false
            scrollViewBottomToDrawerConstraint.isActive = true
            filePreviewBottomConstraint.isActive = false
            filePreviewBottomToBannerConstraint.isActive = false
            scrollViewFullTrailingConstraint.isActive = true
        }
        if !isFiles || isExpanded {
            filePreviewPane.cancelTransition()
        }
        if !isExpanded {
            expandedFilePreviewView.clear()
            didAutoFocusQuickLookForPath = nil
            if wasExpandedPreviewOpen && isVisible {
                if searchField.currentEditor() == nil {
                    makeFirstResponder(searchField)
                    if let editor = searchField.currentEditor() as? NSTextView {
                        editor.selectedRange = NSRange(location: (controller.query as NSString).length, length: 0)
                    }
                }
                announceAccessibility("Closed file preview")
            }
        } else if !wasExpandedPreviewOpen && isVisible {
            let name = controller.expandedFilePreviewModel?.name ?? controller.selectedFileMetadata?.name ?? "file"
            announceAccessibility("Opened preview for \(name)")
        }
        wasExpandedPreviewOpen = isExpanded
        emojiGridView.isHidden = !isEmoji || isExpanded
        actionMenuOverlay.update(
            items: controller.actionMenuItems,
            selectedIndex: controller.actionMenuSelectionIndex,
            visible: controller.isActionMenuOpen
        )
        actionMenuBottomConstraint.constant = isEmoji ? -40 : (isExpanded ? -34 : -10)

        updatePanelFrameForCurrentHeight()
        contentView?.layoutSubtreeIfNeeded()

        if isExpanded {
            syncFilePreviewPane(animated: false)
            if controller.isActionMenuOpen && isVisible && searchField.currentEditor() == nil {
                makeFirstResponder(searchField)
            }
        } else if isEmoji {
            emojiGridView.update(
                sections: controller.emojiSections,
                selectedCategory: controller.emojiCategory,
                selectedIndexPath: controller.selectedEmojiIndexPath,
                skinTone: controller.currentSkinTone,
                canInsertDirectly: controller.canInsertEmojiDirectly
            )
            emojiGridView.layoutSubtreeIfNeeded()
        } else {
            prewarmVisibleIcons()
            tableView.reloadData()
            syncSelection(animated: false)
            if controller.selectedRowIndex == controller.rows.firstIndex(where: \.isSelectable) {
                tableView.scrollRowToVisible(0)
            }
        }
    }

    private func searchPlaceholder(for mode: LauncherMode) -> NSAttributedString {
        let text: String = switch mode {
        case .all:
            "Search apps, files, settings, actions, or calculate…"
        case .files:
            "Search local files and folders…"
        case .menu:
            if let name = controller.capturedFrontApp?.localizedName {
                "Search \(name) menus…"
            } else {
                "Search menu items…"
            }
        case .emoji:
            "Search emoji & symbols…"
        }
        if let cached = cachedPlaceholder, cached.text == text {
            return cached.attributed
        }
        let attributed = Self.makeSearchPlaceholder(text)
        cachedPlaceholder = (text, attributed)
        return attributed
    }

    private func searchAccessibilityLabel(for mode: LauncherMode) -> String {
        switch mode {
        case .all:
            return "Search Launcher"
        case .files:
            return "Search local files and folders"
        case .menu:
            if let name = controller.capturedFrontApp?.localizedName {
                return "Search \(name) menus"
            }
            return "Search menu items"
        case .emoji:
            return "Search Emoji and Symbols"
        }
    }

    private var isCalcOnlyActionMenu: Bool {
        controller.mode == .all && controller.rows.isEmpty && controller.calculation != nil && controller.isActionMenuOpen
    }

    private var shouldShowDrawer: Bool {
        if controller.isExpandedFilePreviewOpen { return true }
        if controller.mode == .emoji || controller.mode == .files { return true }
        if controller.isActionMenuOpen { return true }
        if !controller.rows.isEmpty { return true }
        // In Direction B, when an inline calc answer is shown and there are no list matches,
        // the drawer collapses completely so only the floating search capsule + calc pill appear.
        return controller.calculation == nil
    }

    private func desiredDrawerHeight() -> CGFloat {
        if controller.isExpandedFilePreviewOpen {
            var height = LauncherMetrics.expandedPreviewDrawerHeight
            if let visible = anchoredVisibleFrame {
                let topY = anchoredTopLeft?.y ?? visible.maxY
                let chromeAboveDrawer = LauncherMetrics.capsuleHeight + LauncherMetrics.surfaceGap
                    + LauncherMetrics.modeRailHeight + LauncherMetrics.surfaceGap
                let available = topY - visible.minY - chromeAboveDrawer - 16
                height = min(height, max(LauncherMetrics.expandedPreviewMinDrawerHeight, available))
            }
            if controller.isActionMenuOpen {
                height = max(height, actionMenuOverlay.desiredHeight + 48)
            }
            return height.rounded()
        }
        if controller.mode == .emoji {
            var height = LauncherMetrics.emojiDrawerHeight
            if controller.isActionMenuOpen {
                height = max(height, actionMenuOverlay.desiredHeight + 20)
            }
            return height
        }
        if controller.mode == .files {
            var height = LauncherMetrics.filesDrawerHeight
            if controller.isActionMenuOpen {
                height = max(height, actionMenuOverlay.desiredHeight + 20)
            }
            return height
        }
        if isCalcOnlyActionMenu {
            return actionMenuOverlay.desiredHeight + 20
        }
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
        let headerHeight = LauncherMetrics.capsuleHeight + LauncherMetrics.surfaceGap + LauncherMetrics.modeRailHeight
        if drawerSurface.isHidden {
            return headerHeight
        }
        return headerHeight + LauncherMetrics.surfaceGap + drawerHeightConstraint.constant
    }

    private func updatePanelFrameForCurrentHeight() {
        let height = desiredPanelHeight()
        let topLeft = anchoredTopLeft ?? NSPoint(x: frame.minX, y: frame.maxY)
        var y = topLeft.y - height
        if let visible = anchoredVisibleFrame {
            y = max(y, visible.minY)
        }
        let target = NSRect(x: topLeft.x, y: y.rounded(), width: LauncherMetrics.width, height: height)
        if frame != target {
            setFrame(target, display: true, animate: false)
        }
    }

    private func targetAnchor(mouseLocation: CGPoint) -> (topLeft: NSPoint, visibleFrame: NSRect)? {
        let layout = screens.all
        guard let screen = ScreenGeometry.under(mouseLocation, in: layout) ?? layout.first else { return nil }
        let visible = screen.visibleFrame
        let x = (visible.midX - LauncherMetrics.width / 2).rounded()
        let topY = (visible.maxY - visible.height * LauncherMetrics.topFraction).rounded()
        return (NSPoint(x: x, y: topY), visible)
    }

    private func syncSelection(animated: Bool) {
        if controller.isActionMenuOpen {
            actionMenuOverlay.syncSelection(controller.actionMenuSelectionIndex)
        }
        if controller.mode == .emoji {
            emojiGridView.syncSelection(
                controller.selectedEmojiIndexPath,
                selectedEntry: controller.selectedEmojiEntry,
                skinTone: controller.currentSkinTone,
                canInsertDirectly: controller.canInsertEmojiDirectly
            )
            return
        }
        calcPill.configure(result: controller.calculation, selected: controller.isCalculationSelected)
        footer.configure(controller.footerHints)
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
        refreshFilePreviewForSelection()
    }

    private func refreshFilePreviewForSelection() {
        let scale = backingScaleFactor > 0 ? backingScaleFactor : 2.0
        var updatedViaCallback = false
        let previousCallback = controller.onPreviewChanged
        controller.onPreviewChanged = { [weak self] in
            updatedViaCallback = true
            previousCallback?()
            _ = self
        }
        controller.refreshFilePreview(iconProvider: { [iconCache] path in
            iconCache.icon(forPath: path)
        }, scale: scale)
        controller.onPreviewChanged = previousCallback
        if !updatedViaCallback {
            syncFilePreviewPane(animated: true)
        }
    }

    private func syncFilePreviewPane(animated: Bool = true) {
        if controller.isExpandedFilePreviewOpen {
            expandedFilePreviewView.update(
                controller.expandedFilePreviewModel,
                animated: animated
            )
            syncExpandedPreviewFocus()
            return
        }
        guard controller.mode == .files else { return }
        filePreviewPane.update(controller.filePreviewModel, animated: animated)
    }

    private func syncExpandedPreviewFocus() {
        guard isVisible, controller.isExpandedFilePreviewOpen else { return }
        if controller.isActionMenuOpen {
            didAutoFocusQuickLookForPath = nil
            if searchField.currentEditor() == nil {
                makeFirstResponder(searchField)
            }
            return
        }
        if let qlView = expandedFilePreviewView.activeQuickLookView {
            let currentPath = controller.expandedFilePreviewModel?.path
            // Auto-focus QLPreviewView once when a PDF/media preview appears (or after closing ⌘K)
            // so ↑/↓/PageUp/PageDown scroll it immediately, without stealing focus if the user
            // later clicks the search field to type a new query.
            if didAutoFocusQuickLookForPath != currentPath {
                didAutoFocusQuickLookForPath = currentPath
                let alreadyInsideQL = (firstResponder as? NSView)?.isDescendant(of: qlView) == true
                if !alreadyInsideQL {
                    makeFirstResponder(qlView)
                }
            }
        } else {
            didAutoFocusQuickLookForPath = nil
            if searchField.currentEditor() == nil {
                makeFirstResponder(searchField)
            }
        }
    }

    private func announceAccessibility(_ message: String) {
        NSAccessibility.post(
            element: self,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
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
        if !indexes.isEmpty {
            tableView.reloadData(forRowIndexes: indexes, columnIndexes: IndexSet(integer: 0))
        }
        if (controller.mode == .files || controller.isExpandedFilePreviewOpen),
           controller.selectedFileMetadata?.path == path {
            refreshFilePreviewForSelection()
        }
    }

    private func applyDisplayOptions() {
        capsuleSurface.applyDisplayOptions()
        modeBadge.applyDisplayOptions()
        modeRail.applyDisplayOptions()
        drawerSurface.applyDisplayOptions()
        filePreviewPane.applyDisplayOptions()
        expandedFilePreviewView.applyDisplayOptions()
        emojiGridView.applyDisplayOptions()
        actionMenuOverlay.applyDisplayOptions()
    }

    // MARK: - Chrome Construction

    private func buildChrome() {
        let root = NSView(frame: .zero)
        root.wantsLayer = true

        configureCapsule()
        modeRail.onSelectMode = { [weak self] mode in
            self?.controller.selectModeFromRail(mode)
        }
        configureDrawer()

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = LauncherMetrics.surfaceGap
        rootStack.detachesHiddenViews = true
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.addArrangedSubview(capsuleSurface)
        rootStack.addArrangedSubview(modeRail)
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

            modeRail.widthAnchor.constraint(equalToConstant: LauncherMetrics.width),
            modeRail.heightAnchor.constraint(equalToConstant: LauncherMetrics.modeRailHeight),

            drawerSurface.widthAnchor.constraint(equalToConstant: LauncherMetrics.width),
            drawerHeightConstraint,
        ])
    }

    private func configureCapsule() {
        modeBadge.onExitMode = { [weak self] in
            self?.controller.setMode(.all, query: "")
        }
        modeBadge.isHidden = true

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
        searchField.placeholderAttributedString = searchPlaceholder(for: .all)
        searchField.delegate = self
        searchField.setAccessibilityLabel("Search Launcher")
        searchField.translatesAutoresizingMaskIntoConstraints = false

        calcPill.onPress = { [weak self] in self?.calcPillClicked() }
        calcPill.isHidden = true
        calcPill.setContentHuggingPriority(.required, for: .horizontal)
        calcPill.setContentCompressionResistancePriority(.required, for: .horizontal)
        calcPill.translatesAutoresizingMaskIntoConstraints = false

        let row = NSStackView(views: [modeBadge, searchGlyph, searchField, calcPill])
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

        emojiGridView.onSelectCategory = { [weak self] category in
            self?.controller.setEmojiCategory(category)
        }
        emojiGridView.onActivateIndexPath = { [weak self] indexPath in
            self?.controller.activateEmoji(at: indexPath)
        }
        emojiGridView.isHidden = true

        actionMenuOverlay.onSelectIndex = { [weak self] index in
            self?.controller.selectActionMenuRow(index)
        }
        actionMenuOverlay.onExecuteIndex = { [weak self] index in
            self?.controller.executeActionMenuItem(at: index)
        }
        actionMenuOverlay.translatesAutoresizingMaskIntoConstraints = false

        filePreviewPane.isHidden = true

        expandedFilePreviewView.onClose = { [weak self] in
            self?.controller.closeExpandedFilePreview()
        }
        expandedFilePreviewView.isHidden = true

        configureProtectedFoldersBar()

        drawerSurface.content.addSubview(scrollView)
        drawerSurface.content.addSubview(filePreviewPane)
        drawerSurface.content.addSubview(protectedFoldersBar)
        drawerSurface.content.addSubview(expandedFilePreviewView)
        drawerSurface.content.addSubview(emojiGridView)
        drawerSurface.content.addSubview(footer)
        drawerSurface.content.addSubview(actionMenuOverlay)
        footerHeightConstraint = footer.heightAnchor.constraint(equalToConstant: LauncherMetrics.footerHeight)

        scrollViewFullTrailingConstraint = scrollView.trailingAnchor.constraint(
            equalTo: drawerSurface.content.trailingAnchor,
            constant: -LauncherMetrics.tableHorizontalInset
        )
        scrollViewSplitTrailingConstraint = scrollView.trailingAnchor.constraint(
            equalTo: filePreviewPane.leadingAnchor,
            constant: -4
        )
        scrollViewBottomToDrawerConstraint = scrollView.bottomAnchor.constraint(
            equalTo: footer.topAnchor,
            constant: -LauncherMetrics.tableVerticalInset
        )
        scrollViewBottomToBannerConstraint = scrollView.bottomAnchor.constraint(
            equalTo: protectedFoldersBar.topAnchor,
            constant: -4
        )
        filePreviewBottomConstraint = filePreviewPane.bottomAnchor.constraint(
            equalTo: footer.topAnchor
        )
        filePreviewBottomToBannerConstraint = filePreviewPane.bottomAnchor.constraint(
            equalTo: protectedFoldersBar.topAnchor
        )
        expandedPreviewBottomConstraint = expandedFilePreviewView.bottomAnchor.constraint(
            equalTo: drawerSurface.content.bottomAnchor
        )
        actionMenuBottomConstraint = actionMenuOverlay.bottomAnchor.constraint(
            equalTo: footer.topAnchor,
            constant: -10
        )

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: drawerSurface.content.leadingAnchor, constant: LauncherMetrics.tableHorizontalInset),
            scrollViewFullTrailingConstraint,
            scrollView.topAnchor.constraint(equalTo: drawerSurface.content.topAnchor, constant: LauncherMetrics.tableVerticalInset),
            scrollViewBottomToDrawerConstraint,

            filePreviewPane.trailingAnchor.constraint(equalTo: drawerSurface.content.trailingAnchor),
            filePreviewPane.topAnchor.constraint(equalTo: drawerSurface.content.topAnchor),
            filePreviewPane.widthAnchor.constraint(equalToConstant: LauncherMetrics.filePreviewPaneWidth),

            protectedFoldersBar.leadingAnchor.constraint(equalTo: drawerSurface.content.leadingAnchor),
            protectedFoldersBar.trailingAnchor.constraint(equalTo: drawerSurface.content.trailingAnchor),
            protectedFoldersBar.bottomAnchor.constraint(equalTo: footer.topAnchor),
            protectedFoldersBar.heightAnchor.constraint(equalToConstant: 36),

            footer.leadingAnchor.constraint(equalTo: drawerSurface.content.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: drawerSurface.content.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: drawerSurface.content.bottomAnchor),
            footerHeightConstraint,

            expandedFilePreviewView.leadingAnchor.constraint(equalTo: drawerSurface.content.leadingAnchor),
            expandedFilePreviewView.trailingAnchor.constraint(equalTo: drawerSurface.content.trailingAnchor),
            expandedFilePreviewView.topAnchor.constraint(equalTo: drawerSurface.content.topAnchor),

            emojiGridView.leadingAnchor.constraint(equalTo: drawerSurface.content.leadingAnchor),
            emojiGridView.trailingAnchor.constraint(equalTo: drawerSurface.content.trailingAnchor),
            emojiGridView.topAnchor.constraint(equalTo: drawerSurface.content.topAnchor),
            emojiGridView.bottomAnchor.constraint(equalTo: drawerSurface.content.bottomAnchor),

            actionMenuOverlay.trailingAnchor.constraint(equalTo: drawerSurface.content.trailingAnchor, constant: -10),
            actionMenuBottomConstraint,
        ])
    }

    private func configureProtectedFoldersBar() {
        protectedFoldersBar.translatesAutoresizingMaskIntoConstraints = false
        protectedFoldersBar.isHidden = true

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "folder.badge.questionmark", accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false

        protectedFoldersLabel.font = .systemFont(ofSize: 12)
        protectedFoldersLabel.textColor = .secondaryLabelColor
        protectedFoldersLabel.lineBreakMode = .byTruncatingTail
        protectedFoldersLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        protectedFoldersLabel.translatesAutoresizingMaskIntoConstraints = false

        protectedFoldersButton.bezelStyle = .rounded
        protectedFoldersButton.controlSize = .small
        protectedFoldersButton.target = self
        protectedFoldersButton.action = #selector(protectedFoldersClicked)
        protectedFoldersButton.setContentHuggingPriority(.required, for: .horizontal)
        protectedFoldersButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        protectedFoldersButton.translatesAutoresizingMaskIntoConstraints = false

        protectedFoldersBar.addSubview(separator)
        protectedFoldersBar.addSubview(icon)
        protectedFoldersBar.addSubview(protectedFoldersLabel)
        protectedFoldersBar.addSubview(protectedFoldersButton)

        NSLayoutConstraint.activate([
            separator.leadingAnchor.constraint(equalTo: protectedFoldersBar.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: protectedFoldersBar.trailingAnchor),
            separator.topAnchor.constraint(equalTo: protectedFoldersBar.topAnchor),

            icon.leadingAnchor.constraint(equalTo: protectedFoldersBar.leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: protectedFoldersBar.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),

            protectedFoldersLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            protectedFoldersLabel.centerYAnchor.constraint(equalTo: protectedFoldersBar.centerYAnchor),
            protectedFoldersLabel.trailingAnchor.constraint(lessThanOrEqualTo: protectedFoldersButton.leadingAnchor, constant: -10),

            protectedFoldersButton.trailingAnchor.constraint(equalTo: protectedFoldersBar.trailingAnchor, constant: -12),
            protectedFoldersButton.centerYAnchor.constraint(equalTo: protectedFoldersBar.centerYAnchor),
        ])
    }

    @objc private func protectedFoldersClicked() {
        controller.requestProtectedFoldersAccess()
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
        case #selector(NSResponder.insertTab(_:)):
            controller.cycleMode(forward: true)
            return true
        case #selector(NSResponder.insertBacktab(_:)):
            controller.cycleMode(forward: false)
            return true
        case #selector(NSResponder.deleteBackward(_:)):
            return controller.handleBackspaceOnEmptyQuery()
        case #selector(NSResponder.moveUp(_:)):
            if controller.isExpandedFilePreviewOpen && !controller.isActionMenuOpen {
                expandedFilePreviewView.scrollBody(points: -44)
                return true
            }
            controller.moveSelectionUp()
            return true
        case #selector(NSResponder.moveDown(_:)):
            if controller.isExpandedFilePreviewOpen && !controller.isActionMenuOpen {
                expandedFilePreviewView.scrollBody(points: 44)
                return true
            }
            controller.moveSelectionDown()
            return true
        case #selector(NSResponder.pageUp(_:)),
             #selector(NSResponder.scrollPageUp(_:)):
            guard controller.isExpandedFilePreviewOpen && !controller.isActionMenuOpen else { return false }
            expandedFilePreviewView.scrollBody(pageDelta: -1)
            return true
        case #selector(NSResponder.pageDown(_:)),
             #selector(NSResponder.scrollPageDown(_:)):
            guard controller.isExpandedFilePreviewOpen && !controller.isActionMenuOpen else { return false }
            expandedFilePreviewView.scrollBody(pageDelta: 1)
            return true
        case #selector(NSResponder.scrollToBeginningOfDocument(_:)),
             #selector(NSResponder.moveToBeginningOfDocument(_:)):
            guard controller.isExpandedFilePreviewOpen && !controller.isActionMenuOpen else { return false }
            expandedFilePreviewView.scrollBodyToTop()
            return true
        case #selector(NSResponder.scrollToEndOfDocument(_:)),
             #selector(NSResponder.moveToEndOfDocument(_:)):
            guard controller.isExpandedFilePreviewOpen && !controller.isActionMenuOpen else { return false }
            expandedFilePreviewView.scrollBodyToBottom()
            return true
        case #selector(NSResponder.moveLeft(_:)):
            guard controller.mode == .emoji, !controller.isActionMenuOpen else { return false }
            controller.moveEmojiLeft()
            return true
        case #selector(NSResponder.moveRight(_:)):
            guard controller.mode == .emoji, !controller.isActionMenuOpen else { return false }
            controller.moveEmojiRight()
            return true
        case #selector(NSResponder.insertNewline(_:)):
            controller.enterPressed()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            controller.escapePressed()
            return true
        default:
            return false
        }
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
        if let reused = tableView.makeView(withIdentifier: Self.rowViewID, owner: self) as? TransparentEmphasizedRowView {
            return reused
        }
        let rowView = TransparentEmphasizedRowView()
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
            cell.configure(message: controller.emptyStateMessage)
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
