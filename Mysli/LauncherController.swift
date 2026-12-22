import Cocoa
import os

/// Coordinates Launcher sources, fuzzy + frecency ranking, offline calculator evaluation,
/// 10-second query memory, and primary / `⌘K` / `⌘↵` action execution.
@MainActor
final class LauncherController {
    typealias MeetingsRefresh = @MainActor (_ root: URL, _ completion: @escaping @MainActor ([LauncherItem]) -> Void) -> Void

    enum Selection: Equatable {
        case none
        case calculation
        case row(Int)
    }

    struct ActionMenuState: Equatable {
        var items: [LauncherActionMenuItem]
        var selectionIndex = 0
    }

    struct ProtectedFoldersBanner: Equatable {
        let message: String
        let buttonTitle: String
    }

    static let queryMemoryWindow: TimeInterval = 10
    static let emojiGridColumns = 10

    private let appIndex: LauncherAppIndex
    private let runningApps: any LauncherRunningAppControlling
    private let systemSettingsEntries: [LauncherRanker.IndexedEntry]
    private let modeEntries: [LauncherRanker.IndexedEntry]
    private let mysliState: () -> LauncherMysliState
    private let appName: String
    private let meetingSource: LauncherMeetingSource
    private let meetingsFolder: () -> URL
    private let customRefreshMeetings: MeetingsRefresh?
    private let calculator: LauncherCalculator
    let frecencyStore: LauncherFrecencyStore
    private let now: () -> Date
    private let actions: LauncherActionExecutor
    private let emojiIndex: LauncherEmojiIndex
    private let emojiInserter: LauncherEmojiInserter
    private let emojiSkinTone: () -> LauncherEmojiSkinTone
    private let protectedFoldersAccess: () -> ProtectedFolderAccess
    private let requestProtectedFolders: () -> Void
    private let frontmostApp: @MainActor () -> LauncherFrontApp?
    private let menuSession: LauncherMenuSession
    private let fileSession: LauncherFileSession
    private let signposter = OSSignposter(subsystem: Log.subsystem, category: Log.launcher.category)

    private var appEntries: [LauncherRanker.IndexedEntry] = []
    private var mysliEntries: [LauncherRanker.IndexedEntry] = []
    private var meetingEntries: [LauncherRanker.IndexedEntry] = []
    private var meetingRefreshTask: Task<Void, Never>?
    private var meetingRefreshGeneration = 0

    private var lastDismissedAt: Date?
    private var lastQuery = ""
    private var lastMode: LauncherMode = .all
    private var presentationMode: LauncherMode = .all
    private var rootSourcesRefreshed = false
    private var queryRestoredWithoutTyping = false
    private var emojiGrid = LauncherEmojiGridState()

    private(set) var mode: LauncherMode = .all
    private(set) var query = ""
    private(set) var shouldSelectAllOnPresent = false
    private(set) var calculation: LauncherCalculationResult?
    private(set) var rows: [LauncherRow] = []
    private(set) var selection: Selection = .none
    private(set) var actionMenu: ActionMenuState?
    private(set) var isPresented = false

    var capturedFrontApp: LauncherFrontApp? { menuSession.capturedFrontApp }
    var emojiCategory: LauncherEmojiCategory { emojiGrid.category }
    var emojiSections: [LauncherEmojiSection] { emojiGrid.sections }
    var selectedEmojiIndexPath: IndexPath? { emojiGrid.selectedIndexPath }
    var selectedEmojiEntry: LauncherEmojiEntry? { emojiGrid.selectedEntry }
    var isMenuLoading: Bool { menuSession.isLoading }
    var isExpandedFilePreviewOpen: Bool { fileSession.isExpandedPreviewOpen }
    var canToggleQuickLook: Bool {
        if fileSession.isExpandedPreviewOpen { return true }
        guard let file = selectedFileMetadata else { return false }
        return !file.isDataless
    }
    var filePreviewModel: LauncherFilePreviewModel? { fileSession.previewModel }
    var expandedFilePreviewModel: LauncherFilePreviewModel? { fileSession.expandedPreviewModel }
    var selectedFileMetadata: LauncherFileMetadata? {
        guard case .openFile(_, let metadata) = selectedItem?.primaryAction else { return nil }
        return metadata
    }
    var emptyStateMessage: String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if mode == .files {
            return fileSession.emptyStateMessage(trimmedQuery: trimmed)
        }
        if mode == .menu, let message = menuSession.emptyStateMessage(hasRows: !rows.isEmpty) {
            return message
        }
        if trimmed.isEmpty {
            return "No suggestions yet"
        }
        return "No matching apps, settings, or actions"
    }

    var footerHints: LauncherFooterHints {
        let note = mode == .menu && !rows.isEmpty && menuSession.wasCut ? "Not all menus were read" : nil
        let escapeTitle = escapeReturnsToAll ? "Back" : "Close"
        if isCalculationSelected {
            return LauncherFooterHints(note: note, returnTitle: "Copy", escapeTitle: escapeTitle)
        }
        guard let item = selectedItem else {
            return LauncherFooterHints(note: note, escapeTitle: escapeTitle)
        }
        let returnTitle = switch item.primaryAction {
        case .runMysliAction(.openPermissions): "Open Permissions"
        case .runMysliAction, .runMenuItem: "Run"
        case .openApp, .openSystemSetting, .openMeeting, .switchMode, .openFile: "Open"
        }
        return LauncherFooterHints(
            note: note,
            returnTitle: returnTitle,
            commandReturnTitle: item.secondaryActions.first?.title,
            canPreview: canToggleQuickLook,
            escapeTitle: escapeTitle
        )
    }

    var onStateChanged: (() -> Void)?
    var onSelectionChanged: (() -> Void)?
    var onPreviewChanged: (() -> Void)?
    var onPanelShouldClose: (() -> Void)?
    var fileIconProvider: ((String) -> NSImage?)?

    var isCalculationSelected: Bool { selection == .calculation }
    var selectedRowIndex: Int? {
        if case .row(let index) = selection { return index }
        return nil
    }
    var isActionMenuOpen: Bool { actionMenu != nil }
    var actionMenuItems: [LauncherActionMenuItem] { actionMenu?.items ?? [] }
    var actionMenuSelectionIndex: Int { actionMenu?.selectionIndex ?? 0 }
    var currentSkinTone: LauncherEmojiSkinTone { emojiSkinTone() }
    var canInsertEmojiDirectly: Bool { emojiInserter.canInsertDirectly }
    var protectedFoldersBanner: ProtectedFoldersBanner? {
        guard mode == .files, !fileSession.isExpandedPreviewOpen else { return nil }
        switch protectedFoldersAccess() {
        case .granted:
            return nil
        case .notDetermined:
            return ProtectedFoldersBanner(
                message: "Desktop, Documents, and Downloads are not enabled.",
                buttonTitle: "Allow"
            )
        case .denied:
            return ProtectedFoldersBanner(
                message: "Desktop, Documents, and Downloads access is off in System Settings.",
                buttonTitle: "Open Settings"
            )
        }
    }

    var selectedMatchedItem: LauncherMatchedItem? {
        guard case .row(let index) = selection,
              rows.indices.contains(index),
              case .item(let matched) = rows[index] else {
            return nil
        }
        return matched
    }

    var selectedItem: LauncherItem? { selectedMatchedItem?.item }

    var visibleItems: [LauncherItem] {
        rows.compactMap { $0.matchedItem?.item }
    }

    init(
        appIndex: LauncherAppIndex,
        runningApps: any LauncherRunningAppControlling = WorkspaceRunningAppController(),
        systemSettingItems: [LauncherItem] = LauncherSystemSettings.items,
        mysliState: @escaping () -> LauncherMysliState = { LauncherMysliState() },
        appName: String = Bundle.main.appName,
        meetingSource: LauncherMeetingSource = LauncherMeetingSource(),
        meetingsFolder: @escaping () -> URL,
        refreshMeetings: MeetingsRefresh? = nil,
        calculator: LauncherCalculator = LauncherCalculator(),
        frecencyStore: LauncherFrecencyStore,
        now: @escaping () -> Date = Date.init,
        calendar: Calendar = .autoupdatingCurrent,
        actions: LauncherActionExecutor = .inert,
        emojiIndex: LauncherEmojiIndex = LauncherEmojiIndex(),
        emojiInserter: LauncherEmojiInserter = .inert(),
        emojiSkinTone: @escaping () -> LauncherEmojiSkinTone = { .default },
        protectedFoldersAccess: @escaping () -> ProtectedFolderAccess = { .granted },
        requestProtectedFolders: @escaping () -> Void = {},
        frontmostApp: @escaping @MainActor () -> LauncherFrontApp? = { LauncherFrontApp.currentFrontmost() },
        menuBarSource: LauncherMenuBarSource = LauncherMenuBarSource(),
        fileIndex: any LauncherFileIndexing = InertLauncherFileIndex(),
        thumbnailLoader: any LauncherFileThumbnailLoading = InertFileThumbnailLoader(),
        contentLoader: any LauncherFileContentLoading = InertFileContentLoader()
    ) {
        self.appIndex = appIndex
        self.runningApps = runningApps
        self.systemSettingsEntries = systemSettingItems.map(LauncherRanker.IndexedEntry.init)
        self.modeEntries = LauncherItem.modeEntries.map(LauncherRanker.IndexedEntry.init)
        self.mysliState = mysliState
        self.appName = appName
        self.meetingSource = meetingSource
        self.meetingsFolder = meetingsFolder
        self.customRefreshMeetings = refreshMeetings
        self.calculator = calculator
        self.frecencyStore = frecencyStore
        self.now = now
        self.actions = actions
        self.emojiIndex = emojiIndex
        self.emojiInserter = emojiInserter
        self.emojiSkinTone = emojiSkinTone
        self.protectedFoldersAccess = protectedFoldersAccess
        self.requestProtectedFolders = requestProtectedFolders
        self.frontmostApp = frontmostApp
        self.menuSession = LauncherMenuSession(menuBarSource: menuBarSource)
        self.fileSession = LauncherFileSession(
            fileIndex: fileIndex,
            thumbnailLoader: thumbnailLoader,
            contentLoader: contentLoader,
            now: now,
            calendar: calendar
        )

        rebuildAppEntries(from: appIndex.items)
        appIndex.onChange = { [weak self] items in
            self?.appsDidChange(items)
        }
    }

    isolated deinit {
        cancelMeetingRefresh()
        menuSession.cancel(clearState: false)
    }

    // MARK: - Lifecycle

    func prepareForPresentation(initialMode: LauncherMode = .all) {
        let interval = signposter.beginInterval("PanelOpen")
        defer { signposter.endInterval("PanelOpen", interval) }

        isPresented = true
        emojiInserter.cancelPending()
        actionMenu = nil
        presentationMode = initialMode
        rootSourcesRefreshed = false
        mode = initialMode
        emojiGrid.category = .all
        menuSession.captureFrontApp(frontmostApp())

        let currentTime = now()
        let withinWindow: Bool
        if let dismissedAt = lastDismissedAt {
            let elapsed = currentTime.timeIntervalSince(dismissedAt)
            withinWindow = elapsed >= 0 && elapsed <= Self.queryMemoryWindow
        } else {
            withinWindow = false
        }
        let shouldRestore = withinWindow && lastMode == initialMode && !lastQuery.isEmpty
        query = shouldRestore ? lastQuery : ""
        shouldSelectAllOnPresent = (initialMode != .all) || shouldRestore
        queryRestoredWithoutTyping = shouldRestore

        cancelMeetingRefresh()
        fileSession.reset()
        if initialMode == .all {
            refreshRootSourcesIfNeeded()
        } else if initialMode == .menu {
            beginMenuLoadIfNeeded()
        }

        recompute(notify: true, preservingSelection: false)
        scheduleFileSearchIfNeeded()
    }

    func noteDismissed() {
        guard isPresented else { return }
        isPresented = false
        rootSourcesRefreshed = false
        cancelMeetingRefresh()
        menuSession.reset()
        fileSession.reset()
        let showedMeeting = mode == .all && rows.contains { $0.matchedItem?.item.category == .meeting }
        if showedMeeting {
            lastQuery = ""
            lastMode = .all
            lastDismissedAt = nil
        } else {
            lastQuery = query
            lastMode = mode
            lastDismissedAt = now()
        }
        shouldSelectAllOnPresent = false
        queryRestoredWithoutTyping = false
        actionMenu = nil
    }

    func consumeSelectAllFlag() -> Bool {
        let should = shouldSelectAllOnPresent
        shouldSelectAllOnPresent = false
        return should
    }

    func clearHistory() {
        frecencyStore.clear()
        if isPresented {
            recompute(notify: true, preservingSelection: false)
        }
    }

    // MARK: - Mode, Query & Navigation

    func setMode(_ newMode: LauncherMode, query newQuery: String = "", selectQuery: Bool = false) {
        if newMode == .all {
            presentationMode = .all
            refreshRootSourcesIfNeeded()
        }
        fileSession.closeExpandedPreview()
        if newMode == .menu {
            beginMenuLoadIfNeeded()
        } else {
            menuSession.cancelIfLoading()
        }
        if newMode == .files {
            fileSession.clearMatchesForNewQuery()
        } else if newMode == .all {
            fileSession.clearMatchesForNewQuery()
            fileSession.clearRecentFiles()
        } else {
            fileSession.reset()
        }
        mode = newMode
        emojiGrid.category = .all
        actionMenu = nil
        query = newQuery
        shouldSelectAllOnPresent = selectQuery && !newQuery.isEmpty
        queryRestoredWithoutTyping = false
        recompute(notify: true, preservingSelection: false)
        scheduleFileSearchIfNeeded()
    }

    func switchToDirectMode(_ targetMode: LauncherMode) {
        presentationMode = targetMode
        setMode(targetMode, query: "")
        shouldSelectAllOnPresent = true
    }

    func selectModeFromRail(_ targetMode: LauncherMode) {
        guard targetMode != mode else { return }
        setMode(targetMode, query: query, selectQuery: !query.isEmpty)
    }

    func cycleMode(forward: Bool = true) {
        let modes = LauncherMode.allCases
        guard let currentIndex = modes.firstIndex(of: mode), modes.count > 1 else { return }
        let delta = forward ? 1 : -1
        let nextIndex = (currentIndex + delta + modes.count) % modes.count
        setMode(modes[nextIndex], query: query, selectQuery: !query.isEmpty)
    }

    func handleBackspaceOnEmptyQuery() -> Bool {
        if actionMenu != nil {
            actionMenu = nil
            onStateChanged?()
            return true
        }
        if fileSession.closeExpandedPreview() {
            onStateChanged?()
            return true
        }
        guard mode != .all, query.isEmpty else { return false }
        setMode(.all, query: "")
        return true
    }

    func setQuery(_ newQuery: String) {
        guard newQuery != query else { return }
        query = newQuery
        shouldSelectAllOnPresent = false
        queryRestoredWithoutTyping = false
        actionMenu = nil
        fileSession.closeExpandedPreview()
        if mode == .all || mode == .files {
            fileSession.clearMatchesForNewQuery()
        }
        recompute(notify: true, preservingSelection: false)
        scheduleFileSearchIfNeeded()
    }

    func setEmojiCategory(_ category: LauncherEmojiCategory) {
        guard mode == .emoji else { return }
        guard emojiGrid.category != category || actionMenu != nil else { return }
        emojiGrid.category = category
        actionMenu = nil
        recompute(notify: true, preservingSelection: false)
    }

    func selectEmoji(at indexPath: IndexPath) {
        guard mode == .emoji, emojiGrid.isValid(indexPath) else { return }
        let menuWasOpen = actionMenu != nil
        actionMenu = nil
        emojiGrid.select(indexPath)
        if menuWasOpen {
            onStateChanged?()
        } else {
            onSelectionChanged?()
        }
    }

    func activateEmoji(at indexPath: IndexPath) {
        guard mode == .emoji, emojiGrid.isValid(indexPath) else { return }
        actionMenu = nil
        emojiGrid.select(indexPath)
        if let entry = selectedEmojiEntry {
            pickEmoji(entry, tone: currentSkinTone, insertDirectly: true)
        }
    }

    func moveEmojiLeft() {
        guard mode == .emoji, actionMenu == nil else { return }
        if emojiGrid.moveHorizontally(delta: -1) { onSelectionChanged?() }
    }

    func moveEmojiRight() {
        guard mode == .emoji, actionMenu == nil else { return }
        if emojiGrid.moveHorizontally(delta: 1) { onSelectionChanged?() }
    }

    func moveEmojiDown() { moveSelectionDown() }
    func moveEmojiUp() { moveSelectionUp() }

    func moveSelectionDown() {
        if mode == .emoji && actionMenu == nil {
            if emojiGrid.moveVertically(delta: 1, columns: Self.emojiGridColumns) { onSelectionChanged?() }
        } else {
            stepSelection(delta: 1)
        }
    }

    func moveSelectionUp() {
        if mode == .emoji && actionMenu == nil {
            if emojiGrid.moveVertically(delta: -1, columns: Self.emojiGridColumns) { onSelectionChanged?() }
        } else {
            stepSelection(delta: -1)
        }
    }

    func selectRow(_ index: Int) {
        guard rows.indices.contains(index), rows[index].isSelectable else { return }
        actionMenu = nil
        selection = .row(index)
        onSelectionChanged?()
    }

    func selectActionMenuRow(_ index: Int) {
        guard var menu = actionMenu, menu.items.indices.contains(index) else { return }
        menu.selectionIndex = index
        actionMenu = menu
        onSelectionChanged?()
    }

    // MARK: - Actions & Key Commands

    func enterPressed() {
        if let menu = actionMenu {
            guard menu.items.indices.contains(menu.selectionIndex) else { return }
            executeMenuAction(menu.items[menu.selectionIndex])
            return
        }

        if mode == .emoji {
            if let entry = selectedEmojiEntry {
                pickEmoji(entry, tone: currentSkinTone, insertDirectly: true)
            }
            return
        }

        if selection == .calculation, let calc = calculation {
            copyCalculation(value: calc.copyValue)
            return
        }

        if let item = selectedItem {
            executePrimaryAction(for: item)
            return
        }

        if let calc = calculation {
            copyCalculation(value: calc.copyValue)
        }
    }

    func escapePressed() {
        if actionMenu != nil {
            actionMenu = nil
            onStateChanged?()
            return
        }
        if fileSession.closeExpandedPreview() {
            onStateChanged?()
            return
        }
        if escapeReturnsToAll {
            setMode(.all, query: "")
            return
        }
        onPanelShouldClose?()
    }

    private var escapeReturnsToAll: Bool { mode != .all && mode != presentationMode }

    func toggleActionMenu() {
        if actionMenu != nil {
            actionMenu = nil
            onStateChanged?()
            return
        }

        let items = buildActionMenuItems()
        guard !items.isEmpty else { return }
        actionMenu = ActionMenuState(items: items, selectionIndex: 0)
        onStateChanged?()
    }

    func toggleQuickLook() {
        let closedActionMenu = actionMenu != nil
        if closedActionMenu {
            actionMenu = nil
            if fileSession.isExpandedPreviewOpen {
                fileSession.closeExpandedPreview()
                onStateChanged?()
                return
            }
        }
        let iconLookup: @MainActor (String) -> NSImage? = { [weak self] path in
            self?.fileIconProvider?(path)
        }
        var notified = false
        fileSession.toggleExpandedPreview(
            for: selectedFileMetadata,
            iconProvider: iconLookup,
            onStateChanged: { [weak self] in
                notified = true
                self?.onStateChanged?()
            },
            onPreviewChanged: { [weak self] in self?.onPreviewChanged?() },
            onDatalessDiscovered: { [weak self] in
                guard let self, self.isPresented else { return }
                self.recompute(notify: true, preservingSelection: true)
            }
        )
        if closedActionMenu, !notified {
            onStateChanged?()
        }
    }

    func requestProtectedFoldersAccess() {
        onPanelShouldClose?()
        requestProtectedFolders()
    }

    func closeExpandedFilePreview() {
        guard fileSession.closeExpandedPreview() else { return }
        actionMenu = nil
        onStateChanged?()
    }

    func refreshFilePreview(iconProvider: @escaping @MainActor (String) -> NSImage?, scale: CGFloat) {
        fileSession.updatePreview(
            for: selectedFileMetadata,
            mode: mode,
            iconProvider: iconProvider,
            scale: scale,
            onPreviewChanged: { [weak self] in
                self?.onPreviewChanged?()
            },
            onExpandedCollapsed: { [weak self] in
                self?.onStateChanged?()
            },
            onDatalessDiscovered: { [weak self] in
                guard let self, self.isPresented else { return }
                self.recompute(notify: true, preservingSelection: true)
            }
        )
    }

    func runPrimarySecondaryAction() {
        actionMenu = nil

        if mode == .emoji {
            if let entry = selectedEmojiEntry {
                pickEmoji(entry, tone: currentSkinTone, insertDirectly: false)
            }
            return
        }

        if selection == .calculation, let calc = calculation {
            copyCalculation(value: calc.copyValue)
            return
        }

        guard let item = selectedItem, let secondary = item.secondaryActions.first else { return }
        executeSecondaryAction(secondary, on: item)
    }

    func copyCalculation(value: String? = nil) {
        guard let text = value ?? calculation?.copyValue else { return }
        dismissAndRun { [actions] in
            actions.copyToPasteboard(text)
        }
    }

    func executeActionMenuItem(at index: Int) {
        guard let menu = actionMenu, menu.items.indices.contains(index) else { return }
        executeMenuAction(menu.items[index])
    }

    // MARK: - Preview / Test seeding

    #if DEBUG
    func seedPreviewState(
        apps: [LauncherItem],
        mysli: [LauncherItem] = [],
        meetings: [LauncherItem] = [],
        query: String = "",
        mode: LauncherMode = .all,
        emojiCategory: LauncherEmojiCategory = .all,
        openActionMenu: Bool = false,
        frontApp: LauncherFrontApp? = nil,
        menuSnapshot: LauncherMenuBarSnapshot? = nil,
        menuAccessibilityDenied: Bool = false,
        fileMatches: [LauncherFileMatch] = [],
        recentFiles: [LauncherFileMetadata] = [],
        fileIndexState: LauncherFileIndexState = .ready(entryCount: 149_409),
        filePreviewVisual: LauncherFilePreviewModel.Visual? = nil,
        expandedFilePreviewVisual: LauncherFilePreviewModel.Visual? = nil
    ) {
        menuSession.seedPreviewState(
            frontApp: frontApp,
            menuSnapshot: menuSnapshot,
            menuAccessibilityDenied: menuAccessibilityDenied,
            mode: mode
        )
        fileSession.seedPreviewState(
            matches: fileMatches,
            recent: recentFiles,
            indexState: fileIndexState,
            previewVisual: filePreviewVisual,
            expandedPreviewVisual: expandedFilePreviewVisual
        )
        self.appEntries = apps.map(LauncherRanker.IndexedEntry.init)
        self.mysliEntries = mysli.map(LauncherRanker.IndexedEntry.init)
        self.meetingEntries = meetings.map(LauncherRanker.IndexedEntry.init)
        self.isPresented = true
        self.presentationMode = mode
        self.rootSourcesRefreshed = true
        self.mode = mode
        self.emojiGrid.category = emojiCategory
        self.query = query
        self.queryRestoredWithoutTyping = false
        self.actionMenu = nil
        recompute(notify: false, preservingSelection: false)
        if openActionMenu {
            toggleActionMenu()
        } else {
            onStateChanged?()
        }
    }
    #endif

    // MARK: - Private execution & selection

    private func stepSelection(delta: Int) {
        if var menu = actionMenu {
            guard !menu.items.isEmpty else { return }
            menu.selectionIndex = (menu.selectionIndex + delta + menu.items.count) % menu.items.count
            actionMenu = menu
            onSelectionChanged?()
            return
        }

        // Arrows scroll the expanded preview rather than jumping to another file.
        if fileSession.isExpandedPreviewOpen {
            return
        }

        var stops: [Selection] = []
        if calculation != nil {
            stops.append(.calculation)
        }
        for (index, row) in rows.enumerated() where row.isSelectable {
            stops.append(.row(index))
        }
        guard !stops.isEmpty else { return }

        let next: Selection
        if let current = stops.firstIndex(of: selection) {
            next = stops[(current + delta + stops.count) % stops.count]
        } else {
            next = delta >= 0 ? stops[0] : stops[stops.count - 1]
        }
        guard next != selection else { return }
        selection = next
        onSelectionChanged?()
    }

    private func buildActionMenuItems() -> [LauncherActionMenuItem] {
        if mode == .emoji {
            guard let entry = selectedEmojiEntry else { return [] }
            return LauncherActionMenuItem.items(for: entry, tone: currentSkinTone, canInsertDirectly: canInsertEmojiDirectly)
        }
        if selection == .calculation, let calc = calculation {
            return LauncherActionMenuItem.items(for: calc)
        }
        guard let item = selectedItem else { return [] }
        return LauncherActionMenuItem.items(for: item)
    }

    private func executeMenuAction(_ action: LauncherActionMenuItem) {
        switch action.execution {
        case .primary(let item):
            executePrimaryAction(for: item)
        case .secondary(let secondary, let item):
            executeSecondaryAction(secondary, on: item)
        case .copyCalculation(let value):
            copyCalculation(value: value)
        case .insertEmoji(let entry, let tone):
            pickEmoji(entry, tone: tone, insertDirectly: true)
        case .copyEmoji(let entry, let tone):
            pickEmoji(entry, tone: tone, insertDirectly: false)
        case .copyText(let text):
            dismissAndRun { [actions] in
                actions.copyToPasteboard(text)
            }
        }
    }

    private func pickEmoji(_ entry: LauncherEmojiEntry, tone: LauncherEmojiSkinTone, insertDirectly: Bool) {
        let rawQuery = query
        let glyph = entry.glyph(for: tone)
        frecencyStore.recordPick(itemID: entry.id, kind: .emoji, rawQuery: rawQuery)
        dismissAndRun { [emojiInserter] in
            if insertDirectly {
                emojiInserter.insert(glyph)
            } else {
                emojiInserter.copy(glyph)
            }
        }
    }

    private func executePrimaryAction(for item: LauncherItem) {
        if item.recordsFrecency, let kind = Self.frecencyKind(for: item.category) {
            frecencyStore.recordPick(itemID: item.id, kind: kind, rawQuery: query)
        }

        switch item.primaryAction {
        case .switchMode(let targetMode):
            setMode(targetMode, query: "")
        case .runMenuItem(let id, _):
            menuSession.executePress(itemID: id, dismissAndRun: dismissAndRun)
        case .openApp(let url, let bundleID):
            dismissAndRun { [actions] in actions.openApp(url, bundleID) }
        case .openSystemSetting(let url):
            dismissAndRun { [actions] in actions.openURL(url) }
        case .runMysliAction(let actionID):
            dismissAndRun { [actions] in actions.runMysliAction(actionID) }
        case .openMeeting(let folderURL):
            dismissAndRun { [actions] in actions.openMeeting(folderURL) }
        case .openFile(let url, _):
            dismissAndRun { [actions] in actions.openURL(url) }
        }
    }

    private func executeSecondaryAction(_ secondary: LauncherSecondaryAction, on item: LauncherItem) {
        if secondary.kind == .quickLook {
            toggleQuickLook()
            return
        }

        dismissAndRun { [actions, runningApps] in
            switch secondary.kind {
            case .revealInFinder:
                if let url = Self.fileURL(for: item) {
                    actions.revealInFinder(url)
                }
            case .copyPath:
                if let url = Self.fileURL(for: item) {
                    actions.copyToPasteboard(url.path)
                }
            case .copyFile:
                if let url = Self.fileURL(for: item) {
                    actions.copyFileToPasteboard(url)
                }
            case .copyMenuPath:
                if case .runMenuItem(_, let fullPath) = item.primaryAction {
                    actions.copyToPasteboard(fullPath)
                }
            case .hideApp, .quitApp, .forceQuitApp:
                _ = LauncherRunningApps.perform(secondary.kind, on: item, using: runningApps)
            case .quickLook:
                break
            }
        }
    }

    private func dismissAndRun(_ work: () -> Void) {
        onPanelShouldClose?()
        noteDismissed()
        lastQuery = ""
        lastMode = .all
        lastDismissedAt = nil
        work()
    }

    private static func fileURL(for item: LauncherItem) -> URL? {
        switch item.primaryAction {
        case .openApp(let url, _): url
        case .openMeeting(let folderURL): folderURL
        case .openFile(let url, _): url
        case .openSystemSetting, .runMysliAction, .switchMode, .runMenuItem: nil
        }
    }

    private static func frecencyKind(for category: LauncherItemCategory) -> LauncherFrecencyKind? {
        switch category {
        case .app: .app
        case .systemSetting: .systemSetting
        case .mysliAction: .mysliAction
        case .meeting: .meeting
        case .menuItem: nil
        case .file: .file
        }
    }

    // MARK: - Indexing & Recompute

    private func refreshRootSourcesIfNeeded() {
        guard !rootSourcesRefreshed else { return }
        rootSourcesRefreshed = true

        refreshRunningAppStates()

        let state = mysliState()
        mysliEntries = LauncherMysliActions.items(for: state, appName: appName)
            .map(LauncherRanker.IndexedEntry.init)

        cancelMeetingRefresh()
        if state.enabledTools.contains(.meetings) {
            let generation = meetingRefreshGeneration
            let root = meetingsFolder()
            if let customRefreshMeetings {
                customRefreshMeetings(root) { [weak self] items in
                    self?.meetingsDidLoad(items, generation: generation)
                }
            } else {
                let source = meetingSource
                meetingRefreshTask = Task { @MainActor [weak self] in
                    let items = await source.loadItems(in: root)
                    guard !Task.isCancelled else { return }
                    self?.meetingsDidLoad(items, generation: generation)
                }
            }
        } else {
            meetingEntries = []
        }
    }

    private func cancelMeetingRefresh() {
        meetingRefreshTask?.cancel()
        meetingRefreshTask = nil
        meetingRefreshGeneration += 1
    }

    private func meetingsDidLoad(_ items: [LauncherItem], generation: Int) {
        guard generation == meetingRefreshGeneration else { return }
        meetingRefreshTask = nil
        meetingEntries = items.map(LauncherRanker.IndexedEntry.init)
        if isPresented,
           mode == .all,
           !queryRestoredWithoutTyping,
           !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            recompute(notify: true, preservingSelection: true)
        }
    }

    private func appsDidChange(_ items: [LauncherItem]) {
        rebuildAppEntries(from: items)
        if isPresented, mode == .all {
            recompute(notify: true, preservingSelection: true)
        }
    }

    private func rebuildAppEntries(from items: [LauncherItem]) {
        let enriched = LauncherRunningApps.enrich(items, using: runningApps)
        appEntries = enriched.map(LauncherRanker.IndexedEntry.init)
    }

    private func refreshRunningAppStates() {
        let snapshot = LauncherRunningApps.snapshot(using: runningApps)
        for index in appEntries.indices {
            appEntries[index].item = LauncherRunningApps.enrich(appEntries[index].item, snapshot: snapshot)
        }
    }

    private func beginMenuLoadIfNeeded() {
        menuSession.beginLoadIfNeeded { [weak self] in
            guard let self, self.isPresented, self.mode == .menu else { return }
            self.recompute(notify: true, preservingSelection: true)
        }
    }

    private func scheduleFileSearchIfNeeded() {
        guard isPresented, mode == .all || mode == .files else { return }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeMode = mode
        fileSession.scheduleSearch(
            mode: activeMode,
            trimmedQuery: trimmed,
            frecencyStore: frecencyStore
        ) { [weak self] in
            guard let self, self.isPresented, self.mode == activeMode else { return }
            // In All mode, preserve synchronous app/calc selection so late-arriving files
            // never steal Return. In Files mode, preserve user selection if rows already existed
            // (e.g. recent files refresh) and otherwise select the top match for the new query.
            let preserve = activeMode == .all || (trimmed.isEmpty && self.selectedItem != nil)
            self.recompute(notify: true, preservingSelection: preserve)
        }
    }

    private func recompute(notify: Bool, preservingSelection: Bool) {
        let interval = signposter.beginInterval("QueryRerank")
        defer { signposter.endInterval("QueryRerank", interval) }

        if mode == .emoji {
            recomputeEmoji(notify: notify, preservingSelection: preservingSelection)
            return
        }

        emojiGrid.clear()

        let previousSelection = selection
        let previousSelectedItemID = selectedItem?.id
        let previousMenu = actionMenu
        let previousMenuActionID = previousMenu.flatMap { menu in
            menu.items.indices.contains(menu.selectionIndex) ? menu.items[menu.selectionIndex].id : nil
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let boost = frecencyStore.boostLookup(for: trimmed)
        let frecencyBoost: (String, String) -> Double = { itemID, _ in boost.boost(for: itemID) }
        if mode == .files {
            calculation = nil
            rows = fileSession.filesModeRows(
                trimmedQuery: trimmed,
                frecencyBoost: frecencyBoost
            )
        } else if mode == .menu {
            calculation = nil
            rows = menuSession.rows(trimmedQuery: trimmed, appName: appName)
        } else if trimmed.isEmpty {
            calculation = nil
            rows = LauncherRanker.emptyQueryRows(
                apps: appEntries,
                mysli: mysliEntries,
                systemSettings: systemSettingsEntries,
                modeEntries: modeEntries,
                frecencyBoost: frecencyBoost
            )
        } else {
            calculation = calculator.evaluate(trimmed)
            var combined = LauncherRanker.searchRows(
                for: trimmed,
                apps: appEntries,
                mysli: mysliEntries,
                systemSettings: systemSettingsEntries,
                meetings: queryRestoredWithoutTyping ? [] : meetingEntries,
                modeEntries: modeEntries,
                appName: appName,
                frecencyBoost: frecencyBoost
            )
            combined.append(contentsOf: fileSession.rootFileRows(
                frecencyBoost: frecencyBoost,
                query: trimmed
            ))
            rows = combined
        }

        let defaultSelection: Selection = if calculation != nil {
            .calculation
        } else if let first = rows.firstIndex(where: \.isSelectable) {
            .row(first)
        } else {
            .none
        }

        if preservingSelection {
            if previousSelection == .calculation, calculation != nil {
                selection = .calculation
            } else if let itemID = previousSelectedItemID,
                      let preservedRow = rows.firstIndex(where: { $0.matchedItem?.item.id == itemID }) {
                selection = .row(preservedRow)
            } else {
                selection = defaultSelection
            }

            if let previousMenu {
                let targetStillSelected = (previousSelection == .calculation && selection == .calculation)
                    || (previousSelectedItemID != nil && selectedItem?.id == previousSelectedItemID)
                reconcileActionMenu(previousMenu, actionID: previousMenuActionID, targetStillSelected: targetStillSelected)
            }
        } else {
            selection = defaultSelection
        }

        if fileSession.isExpandedPreviewOpen,
           selectedFileMetadata?.path != fileSession.expandedPreviewModel?.path {
            fileSession.closeExpandedPreview()
        }

        if notify {
            onStateChanged?()
        }
    }

    private func recomputeEmoji(notify: Bool, preservingSelection: Bool) {
        let previousEntryID = selectedEmojiEntry?.id
        let previousMenu = actionMenu
        let previousMenuActionID = previousMenu.flatMap { menu in
            menu.items.indices.contains(menu.selectionIndex) ? menu.items[menu.selectionIndex].id : nil
        }

        calculation = nil
        rows = []
        selection = .none
        let sections = emojiIndex.sections(
            query: query,
            category: emojiGrid.category,
            frecencyStore: frecencyStore,
            frequentLimit: Self.emojiGridColumns
        )
        emojiGrid.reload(sections: sections, preservingSelection: preservingSelection)

        if preservingSelection, let previousMenu {
            let sameTarget = previousEntryID != nil && selectedEmojiEntry?.id == previousEntryID
            reconcileActionMenu(previousMenu, actionID: previousMenuActionID, targetStillSelected: sameTarget)
        } else {
            actionMenu = nil
        }

        if fileSession.isExpandedPreviewOpen,
           selectedFileMetadata?.path != fileSession.expandedPreviewModel?.path {
            fileSession.closeExpandedPreview()
        }

        if notify {
            onStateChanged?()
        }
    }

    private func reconcileActionMenu(_ previousMenu: ActionMenuState, actionID: String?, targetStillSelected: Bool) {
        guard targetStillSelected else {
            actionMenu = nil
            return
        }
        let refreshed = buildActionMenuItems()
        guard !refreshed.isEmpty else {
            actionMenu = nil
            return
        }
        let preservedIndex = actionID
            .flatMap { id in refreshed.firstIndex { $0.id == id } }
            ?? min(previousMenu.selectionIndex, refreshed.count - 1)
        actionMenu = ActionMenuState(items: refreshed, selectionIndex: preservedIndex)
    }
}
