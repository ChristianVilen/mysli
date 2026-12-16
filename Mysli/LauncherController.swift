import Cocoa
import os

/// Injectable execution boundary for Launcher side effects so production wires real macOS / Mysli
/// services and unit tests inject deterministic fakes without launching apps or touching pasteboards.
@MainActor
struct LauncherActionExecutor {
    var openApp: (URL, String?) -> Void
    var openURL: (URL) -> Void
    var revealInFinder: (URL) -> Void
    var copyToPasteboard: (String) -> Void
    var runMysliAction: (LauncherMysliActionID) -> Void
    var openMeeting: (URL) -> Void

    static func live(
        runMysliAction: @escaping (LauncherMysliActionID) -> Void,
        openMeeting: @escaping (URL) -> Void
    ) -> LauncherActionExecutor {
        LauncherActionExecutor(
            openApp: { url, _ in
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
                    if let error {
                        Log.launcher.error("Could not open application: \(ErrorTag(error))")
                    }
                }
            },
            openURL: { url in
                if !NSWorkspace.shared.open(url) {
                    Log.launcher.error("Could not open launcher URL")
                }
            },
            revealInFinder: { url in
                NSWorkspace.shared.activateFileViewerSelecting([url])
            },
            copyToPasteboard: { text in
                // Deliberately writes without transient markers so copied calc results and paths
                // enter Clipboard History normally.
                LauncherEmojiInserter.systemCopyToPasteboard(text)
            },
            runMysliAction: runMysliAction,
            openMeeting: openMeeting
        )
    }

    static let inert = LauncherActionExecutor(
        openApp: { _, _ in },
        openURL: { _ in },
        revealInFinder: { _ in },
        copyToPasteboard: { _ in },
        runMysliAction: { _ in },
        openMeeting: { _ in }
    )
}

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
    private let frontmostApp: @MainActor () -> LauncherFrontApp?
    private let menuBarSource: LauncherMenuBarSource
    private let signposter = OSSignposter(subsystem: Log.subsystem, category: Log.launcher.category)

    private var appEntries: [LauncherRanker.IndexedEntry] = []
    private var mysliEntries: [LauncherRanker.IndexedEntry] = []
    private var meetingEntries: [LauncherRanker.IndexedEntry] = []
    private var meetingRefreshTask: Task<Void, Never>?
    private var meetingRefreshGeneration = 0
    private var menuLoadState: LauncherMenuSessionState = .idle
    private var menuLoadTask: Task<Void, Never>?
    private var menuLoadGeneration = 0

    private var lastDismissedAt: Date?
    private var lastQuery = ""
    private var lastMode: LauncherMode = .all
    private var presentationMode: LauncherMode = .all
    private var rootSourcesRefreshed = false
    private var queryRestoredWithoutTyping = false
    private var emojiGrid = LauncherEmojiGridState()

    private(set) var mode: LauncherMode = .all
    private(set) var capturedFrontApp: LauncherFrontApp?
    private(set) var query = ""
    private(set) var shouldSelectAllOnPresent = false
    private(set) var calculation: LauncherCalculationResult?
    private(set) var rows: [LauncherRow] = []
    private(set) var selection: Selection = .none
    private(set) var actionMenu: ActionMenuState?
    private(set) var isPresented = false

    var emojiCategory: LauncherEmojiCategory { emojiGrid.category }
    var emojiSections: [LauncherEmojiSection] { emojiGrid.sections }
    var selectedEmojiIndexPath: IndexPath? { emojiGrid.selectedIndexPath }
    var selectedEmojiEntry: LauncherEmojiEntry? { emojiGrid.selectedEntry }
    var isMenuLoading: Bool { menuLoadState.isLoading }
    var menuStatusMessage: String? {
        guard mode == .menu else { return nil }
        return menuLoadState.statusMessage(frontApp: capturedFrontApp, hasRows: !rows.isEmpty)
    }

    var onStateChanged: (() -> Void)?
    var onSelectionChanged: (() -> Void)?
    var onPanelShouldClose: (() -> Void)?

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
        actions: LauncherActionExecutor = .inert,
        emojiIndex: LauncherEmojiIndex = LauncherEmojiIndex(),
        emojiInserter: LauncherEmojiInserter = .inert(),
        emojiSkinTone: @escaping () -> LauncherEmojiSkinTone = { .default },
        frontmostApp: @escaping @MainActor () -> LauncherFrontApp? = { LauncherFrontApp.currentFrontmost() },
        menuBarSource: LauncherMenuBarSource = LauncherMenuBarSource()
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
        self.frontmostApp = frontmostApp
        self.menuBarSource = menuBarSource

        rebuildAppEntries(from: appIndex.items)
        appIndex.onChange = { [weak self] items in
            self?.appsDidChange(items)
        }
    }

    isolated deinit {
        cancelMeetingRefresh()
        cancelMenuLoad(clearState: false)
    }

    // MARK: - Lifecycle

    func prepareForPresentation(initialMode: LauncherMode = .all) {
        let interval = signposter.beginInterval("PanelOpen")
        defer { signposter.endInterval("PanelOpen", interval) }

        isPresented = true
        actionMenu = nil
        presentationMode = initialMode
        rootSourcesRefreshed = false
        mode = initialMode
        emojiGrid.category = .all
        capturedFrontApp = frontmostApp()
        cancelMenuLoad(clearState: true)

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
        if initialMode == .all {
            refreshRootSourcesIfNeeded()
        } else if initialMode == .menu {
            beginMenuLoadIfNeeded()
        }

        recompute(notify: true, preservingSelection: false)
    }

    func noteDismissed() {
        guard isPresented else { return }
        isPresented = false
        rootSourcesRefreshed = false
        cancelMeetingRefresh()
        cancelMenuLoad(clearState: true)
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

    func setMode(_ newMode: LauncherMode, query newQuery: String = "") {
        if newMode == .all {
            presentationMode = .all
            refreshRootSourcesIfNeeded()
        }
        if newMode == .menu {
            beginMenuLoadIfNeeded()
        } else if case .loading = menuLoadState {
            cancelMenuLoad(clearState: true)
        }
        mode = newMode
        emojiGrid.category = .all
        actionMenu = nil
        query = newQuery
        shouldSelectAllOnPresent = false
        queryRestoredWithoutTyping = false
        recompute(notify: true, preservingSelection: false)
    }

    func cycleMode(forward: Bool = true) {
        let modes = LauncherMode.allCases
        guard let currentIndex = modes.firstIndex(of: mode), modes.count > 1 else { return }
        let delta = forward ? 1 : -1
        let nextIndex = (currentIndex + delta + modes.count) % modes.count
        setMode(modes[nextIndex], query: "")
    }

    func handleBackspaceOnEmptyQuery() -> Bool {
        guard mode != .all, query.isEmpty else { return false }
        setMode(.all, query: "")
        return true
    }

    func setQuery(_ newQuery: String) {
        if mode == .all {
            if let emojiQuery = LauncherEmojiGridState.prefixRemainder(from: newQuery) {
                setMode(.emoji, query: emojiQuery)
                return
            }
            if let menuQuery = LauncherMenuSessionState.prefixRemainder(from: newQuery) {
                setMode(.menu, query: menuQuery)
                return
            }
        }
        guard newQuery != query else { return }
        query = newQuery
        shouldSelectAllOnPresent = false
        queryRestoredWithoutTyping = false
        actionMenu = nil
        recompute(notify: true, preservingSelection: false)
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
        if mode != .all && mode != presentationMode {
            setMode(.all, query: "")
            return
        }
        onPanelShouldClose?()
    }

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
        menuAccessibilityDenied: Bool = false
    ) {
        cancelMenuLoad(clearState: true)
        self.appEntries = apps.map(LauncherRanker.IndexedEntry.init)
        self.mysliEntries = mysli.map(LauncherRanker.IndexedEntry.init)
        self.meetingEntries = meetings.map(LauncherRanker.IndexedEntry.init)
        self.capturedFrontApp = frontApp ?? menuSnapshot?.frontApp
        if menuAccessibilityDenied {
            self.menuLoadState = .accessibilityDenied
        } else if let menuSnapshot {
            self.menuLoadState = .loaded(menuSnapshot, LauncherMenuBarSearchIndex(snapshot: menuSnapshot))
        } else if mode == .menu {
            self.menuLoadState = .unavailable
        } else {
            self.menuLoadState = .idle
        }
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
        if case .runMenuItem(let id, _) = item.primaryAction {
            guard let snapshot = menuLoadState.loadedSnapshot else {
                dismissAndRun {}
                return
            }
            let source = menuBarSource
            dismissAndRun {
                Task {
                    _ = await source.press(itemID: id, in: snapshot)
                }
            }
            return
        }

        let rawQuery = query
        if let kind = Self.frecencyKind(for: item.category),
           item.id != LauncherMenuSessionState.grantAccessibilityItemID {
            frecencyStore.recordPick(itemID: item.id, kind: kind, rawQuery: rawQuery)
        }

        if case .switchMode(let targetMode) = item.primaryAction {
            setMode(targetMode, query: "")
            return
        }

        dismissAndRun { [actions] in
            switch item.primaryAction {
            case .openApp(let url, let bundleID):
                actions.openApp(url, bundleID)
            case .openSystemSetting(let url):
                actions.openURL(url)
            case .runMysliAction(let actionID):
                actions.runMysliAction(actionID)
            case .openMeeting(let folderURL):
                actions.openMeeting(folderURL)
            case .switchMode, .runMenuItem:
                break
            }
        }
    }

    private func executeSecondaryAction(_ secondary: LauncherSecondaryAction, on item: LauncherItem) {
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
            case .copyMenuPath:
                if case .runMenuItem(_, let fullPath) = item.primaryAction {
                    actions.copyToPasteboard(fullPath)
                }
            case .hideApp, .quitApp, .forceQuitApp:
                _ = LauncherRunningApps.perform(secondary.kind, on: item, using: runningApps)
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
        guard let app = capturedFrontApp else {
            cancelMenuLoad(clearState: false)
            menuLoadState = .unavailable
            return
        }
        guard menuBarSource.isAccessibilityTrusted else {
            cancelMenuLoad(clearState: false)
            menuLoadState = .accessibilityDenied
            return
        }
        if case .loaded(let snapshot, _) = menuLoadState, snapshot.frontApp.pid == app.pid {
            return
        }
        if case .loading = menuLoadState {
            return
        }

        cancelMenuLoad(clearState: false)
        let generation = menuLoadGeneration
        let source = menuBarSource
        menuLoadState = .loading
        menuLoadTask = Task { @MainActor [weak self] in
            let result = await source.loadMenuBar(for: app)
            guard !Task.isCancelled else { return }
            self?.menuBarDidLoad(result, generation: generation)
        }
    }

    private func cancelMenuLoad(clearState: Bool) {
        menuLoadTask?.cancel()
        menuLoadTask = nil
        menuLoadGeneration += 1
        if clearState {
            menuLoadState = .idle
        }
    }

    private func menuBarDidLoad(_ result: LauncherMenuBarLoadResult, generation: Int) {
        guard generation == menuLoadGeneration else { return }
        menuLoadTask = nil
        switch result {
        case .loaded(let snapshot):
            menuLoadState = .loaded(snapshot, LauncherMenuBarSearchIndex(snapshot: snapshot))
        case .accessibilityDenied:
            menuLoadState = .accessibilityDenied
        case .unavailable:
            menuLoadState = .unavailable
        }
        if isPresented, mode == .menu {
            recompute(notify: true, preservingSelection: true)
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
        if mode == .menu {
            calculation = nil
            rows = menuLoadState.rows(trimmedQuery: trimmed, frontApp: capturedFrontApp, appName: appName)
        } else if trimmed.isEmpty {
            calculation = nil
            rows = LauncherRanker.emptyQueryRows(
                apps: appEntries,
                mysli: mysliEntries,
                systemSettings: systemSettingsEntries,
                modeEntries: modeEntries,
                frecencyBoost: frecencyStore.frecencyBoost(for:query:)
            )
        } else {
            calculation = calculator.evaluate(trimmed)
            rows = LauncherRanker.searchRows(
                for: trimmed,
                apps: appEntries,
                mysli: mysliEntries,
                systemSettings: systemSettingsEntries,
                meetings: queryRestoredWithoutTyping ? [] : meetingEntries,
                modeEntries: modeEntries,
                appName: appName,
                frecencyBoost: frecencyStore.frecencyBoost(for:query:)
            )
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
