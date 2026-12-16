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
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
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
    private var queryRestoredWithoutTyping = false

    private(set) var mode: LauncherMode = .all
    private(set) var query = ""
    private(set) var shouldSelectAllOnPresent = false
    private(set) var calculation: LauncherCalculationResult?
    private(set) var rows: [LauncherRow] = []
    private(set) var selection: Selection = .none
    private(set) var emojiCategory: LauncherEmojiCategory = .all
    private(set) var emojiSections: [LauncherEmojiSection] = []
    private(set) var selectedEmojiIndexPath: IndexPath?
    private(set) var actionMenu: ActionMenuState?
    private(set) var isPresented = false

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

    var selectedEmojiEntry: LauncherEmojiEntry? {
        guard let indexPath = selectedEmojiIndexPath,
              emojiSections.indices.contains(indexPath.section),
              emojiSections[indexPath.section].entries.indices.contains(indexPath.item) else {
            return nil
        }
        return emojiSections[indexPath.section].entries[indexPath.item]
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
        actions: LauncherActionExecutor = .inert,
        emojiIndex: LauncherEmojiIndex = LauncherEmojiIndex(),
        emojiInserter: LauncherEmojiInserter = .inert(),
        emojiSkinTone: @escaping () -> LauncherEmojiSkinTone = { .default }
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

        rebuildAppEntries(from: appIndex.items)
        appIndex.onChange = { [weak self] items in
            self?.appsDidChange(items)
        }
    }

    isolated deinit {
        cancelMeetingRefresh()
    }

    // MARK: - Lifecycle

    func prepareForPresentation(initialMode: LauncherMode = .all) {
        let interval = signposter.beginInterval("PanelOpen")
        defer { signposter.endInterval("PanelOpen", interval) }

        isPresented = true
        actionMenu = nil
        presentationMode = initialMode
        mode = initialMode
        emojiCategory = .all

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
        shouldSelectAllOnPresent = (initialMode == .emoji) || shouldRestore
        queryRestoredWithoutTyping = shouldRestore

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

        recompute(notify: true, preservingSelection: false)
    }

    func noteDismissed() {
        guard isPresented else { return }
        isPresented = false
        cancelMeetingRefresh()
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
        }
        mode = newMode
        emojiCategory = .all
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
        if mode == .all, let emojiQuery = Self.emojiPrefixRemainder(from: newQuery) {
            setMode(.emoji, query: emojiQuery)
            return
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
        guard emojiCategory != category || actionMenu != nil else { return }
        emojiCategory = category
        actionMenu = nil
        recompute(notify: true, preservingSelection: false)
    }

    func selectEmoji(at indexPath: IndexPath) {
        guard mode == .emoji, isValidEmojiIndexPath(indexPath) else { return }
        let menuWasOpen = actionMenu != nil
        actionMenu = nil
        selectedEmojiIndexPath = indexPath
        if menuWasOpen {
            onStateChanged?()
        } else {
            onSelectionChanged?()
        }
    }

    func activateEmoji(at indexPath: IndexPath) {
        guard mode == .emoji, isValidEmojiIndexPath(indexPath) else { return }
        actionMenu = nil
        selectedEmojiIndexPath = indexPath
        if let entry = selectedEmojiEntry {
            pickEmoji(entry, tone: currentSkinTone, insertDirectly: true)
        }
    }

    func moveEmojiLeft() { moveEmojiHorizontally(delta: -1) }
    func moveEmojiRight() { moveEmojiHorizontally(delta: 1) }

    func moveEmojiDown() {
        if actionMenu != nil { stepSelection(delta: 1); return }
        moveEmojiVertically(delta: 1)
    }

    func moveEmojiUp() {
        if actionMenu != nil { stepSelection(delta: -1); return }
        moveEmojiVertically(delta: -1)
    }

    func moveSelectionDown() {
        mode == .emoji && actionMenu == nil ? moveEmojiDown() : stepSelection(delta: 1)
    }

    func moveSelectionUp() {
        mode == .emoji && actionMenu == nil ? moveEmojiUp() : stepSelection(delta: -1)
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
        openActionMenu: Bool = false
    ) {
        self.appEntries = apps.map(LauncherRanker.IndexedEntry.init)
        self.mysliEntries = mysli.map(LauncherRanker.IndexedEntry.init)
        self.meetingEntries = meetings.map(LauncherRanker.IndexedEntry.init)
        self.isPresented = true
        self.mode = mode
        self.emojiCategory = emojiCategory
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
        let rawQuery = query
        frecencyStore.recordPick(
            itemID: item.id,
            kind: Self.frecencyKind(for: item.category),
            rawQuery: rawQuery
        )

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
            case .switchMode:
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
        case .openSystemSetting, .runMysliAction, .switchMode: nil
        }
    }

    private static func emojiPrefixRemainder(from rawQuery: String) -> String? {
        let strippedLeading = rawQuery.drop { $0 == " " || $0 == "\t" }
        guard strippedLeading.first == ":" else { return nil }
        var remainder = strippedLeading.dropFirst()
        if remainder.first == " " {
            remainder = remainder.dropFirst()
        }
        return String(remainder)
    }

    private func isValidEmojiIndexPath(_ indexPath: IndexPath) -> Bool {
        emojiSections.indices.contains(indexPath.section)
            && emojiSections[indexPath.section].entries.indices.contains(indexPath.item)
    }

    private func firstEmojiIndexPath() -> IndexPath? {
        for (sectionIndex, section) in emojiSections.enumerated() where !section.entries.isEmpty {
            return IndexPath(item: 0, section: sectionIndex)
        }
        return nil
    }

    private func emojiIndexPath(forEntryID id: String) -> IndexPath? {
        for (sectionIndex, section) in emojiSections.enumerated() {
            if let itemIndex = section.entries.firstIndex(where: { $0.id == id }) {
                return IndexPath(item: itemIndex, section: sectionIndex)
            }
        }
        return nil
    }

    private func setSelectedEmojiIndexPath(_ indexPath: IndexPath?) {
        guard indexPath != selectedEmojiIndexPath else { return }
        selectedEmojiIndexPath = indexPath
        onSelectionChanged?()
    }

    private func moveEmojiHorizontally(delta: Int) {
        guard mode == .emoji, actionMenu == nil, !emojiSections.isEmpty else { return }
        guard let current = selectedEmojiIndexPath else {
            setSelectedEmojiIndexPath(firstEmojiIndexPath())
            return
        }
        let nextItem = current.item + delta
        let count = emojiSections[current.section].entries.count
        if (0..<count).contains(nextItem) {
            setSelectedEmojiIndexPath(IndexPath(item: nextItem, section: current.section))
        } else if delta > 0, current.section + 1 < emojiSections.count,
                  !emojiSections[current.section + 1].entries.isEmpty {
            setSelectedEmojiIndexPath(IndexPath(item: 0, section: current.section + 1))
        } else if delta < 0, current.section > 0 {
            let prevCount = emojiSections[current.section - 1].entries.count
            if prevCount > 0 {
                setSelectedEmojiIndexPath(IndexPath(item: prevCount - 1, section: current.section - 1))
            }
        }
    }

    private func moveEmojiVertically(delta: Int) {
        guard mode == .emoji, !emojiSections.isEmpty else { return }
        guard let current = selectedEmojiIndexPath else {
            setSelectedEmojiIndexPath(firstEmojiIndexPath())
            return
        }
        let cols = Self.emojiGridColumns
        let count = emojiSections[current.section].entries.count
        let row = current.item / cols
        let col = current.item % cols
        let lastRow = max(0, (count - 1) / cols)

        if delta > 0 {
            if row < lastRow {
                setSelectedEmojiIndexPath(IndexPath(item: min((row + 1) * cols + col, count - 1), section: current.section))
            } else if current.section + 1 < emojiSections.count {
                let nextCount = emojiSections[current.section + 1].entries.count
                if nextCount > 0 {
                    setSelectedEmojiIndexPath(IndexPath(item: min(col, nextCount - 1), section: current.section + 1))
                }
            }
        } else {
            if row > 0 {
                setSelectedEmojiIndexPath(IndexPath(item: (row - 1) * cols + col, section: current.section))
            } else if current.section > 0 {
                let prevCount = emojiSections[current.section - 1].entries.count
                if prevCount > 0 {
                    let prevLastRow = (prevCount - 1) / cols
                    setSelectedEmojiIndexPath(IndexPath(item: min(prevLastRow * cols + col, prevCount - 1), section: current.section - 1))
                }
            }
        }
    }

    private static func frecencyKind(for category: LauncherItemCategory) -> LauncherFrecencyKind {
        switch category {
        case .app: .app
        case .systemSetting: .systemSetting
        case .mysliAction: .mysliAction
        case .meeting: .meeting
        }
    }

    // MARK: - Indexing & Recompute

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

    private func recompute(notify: Bool, preservingSelection: Bool) {
        let interval = signposter.beginInterval("QueryRerank")
        defer { signposter.endInterval("QueryRerank", interval) }

        if mode == .emoji {
            recomputeEmoji(notify: notify, preservingSelection: preservingSelection)
            return
        }

        emojiSections = []
        selectedEmojiIndexPath = nil

        let previousSelection = selection
        let previousSelectedItemID = selectedItem?.id
        let previousMenu = actionMenu
        let previousMenuActionID = previousMenu.flatMap { menu in
            menu.items.indices.contains(menu.selectionIndex) ? menu.items[menu.selectionIndex].id : nil
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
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
        emojiSections = emojiIndex.sections(
            query: query,
            category: emojiCategory,
            frecencyStore: frecencyStore,
            frequentLimit: Self.emojiGridColumns
        )

        let defaultPath = firstEmojiIndexPath()
        if preservingSelection, let previousEntryID, let preserved = emojiIndexPath(forEntryID: previousEntryID) {
            selectedEmojiIndexPath = preserved
        } else {
            selectedEmojiIndexPath = defaultPath
        }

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
