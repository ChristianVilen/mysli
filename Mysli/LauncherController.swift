import Cocoa
import os

struct LauncherMatchedItem: Equatable, Sendable {
    let item: LauncherItem
    let matchedUTF16Ranges: [NSRange]
    let score: Double
}

enum LauncherRow: Equatable, Sendable {
    case sectionHeader(String)
    case item(LauncherMatchedItem)

    var isSelectable: Bool {
        if case .item = self { return true }
        return false
    }

    var matchedItem: LauncherMatchedItem? {
        if case .item(let matched) = self { return matched }
        return nil
    }
}

struct LauncherActionMenuItem: Equatable, Sendable, Identifiable {
    enum Execution: Equatable, Sendable {
        case primary(LauncherItem)
        case secondary(LauncherSecondaryAction, LauncherItem)
        case copyCalculation(value: String)
    }

    let id: String
    let title: String
    let symbolName: String
    let shortcutHint: String?
    let execution: Execution
}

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

    private let appIndex: LauncherAppIndex
    private let runningApps: any LauncherRunningAppControlling
    private let systemSettingsEntries: [LauncherRanker.IndexedEntry]
    private let mysliState: () -> LauncherMysliState
    private let appName: String
    private let meetingSource: LauncherMeetingSource
    private let meetingsFolder: () -> URL
    private let customRefreshMeetings: MeetingsRefresh?
    private let calculator: LauncherCalculator
    let frecencyStore: LauncherFrecencyStore
    private let now: () -> Date
    private let actions: LauncherActionExecutor
    private let signposter = OSSignposter(subsystem: Log.subsystem, category: Log.launcher.category)

    private var appEntries: [LauncherRanker.IndexedEntry] = []
    private var mysliEntries: [LauncherRanker.IndexedEntry] = []
    private var meetingEntries: [LauncherRanker.IndexedEntry] = []
    private var meetingRefreshTask: Task<Void, Never>?
    private var meetingRefreshGeneration = 0

    private var lastDismissedAt: Date?
    private var lastQuery = ""
    private var queryRestoredWithoutTyping = false

    private(set) var query = ""
    private(set) var shouldSelectAllOnPresent = false
    private(set) var calculation: LauncherCalculationResult?
    private(set) var rows: [LauncherRow] = []
    private(set) var selection: Selection = .none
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
        actions: LauncherActionExecutor = .inert
    ) {
        self.appIndex = appIndex
        self.runningApps = runningApps
        self.systemSettingsEntries = systemSettingItems.map(LauncherRanker.IndexedEntry.init)
        self.mysliState = mysliState
        self.appName = appName
        self.meetingSource = meetingSource
        self.meetingsFolder = meetingsFolder
        self.customRefreshMeetings = refreshMeetings
        self.calculator = calculator
        self.frecencyStore = frecencyStore
        self.now = now
        self.actions = actions

        rebuildAppEntries(from: appIndex.items)
        appIndex.onChange = { [weak self] items in
            self?.appsDidChange(items)
        }
    }

    isolated deinit {
        cancelMeetingRefresh()
    }

    // MARK: - Lifecycle

    func prepareForPresentation() {
        let interval = signposter.beginInterval("PanelOpen")
        defer { signposter.endInterval("PanelOpen", interval) }

        isPresented = true
        actionMenu = nil

        let currentTime = now()
        let shouldRestore: Bool
        if let dismissedAt = lastDismissedAt, !lastQuery.isEmpty {
            let elapsed = currentTime.timeIntervalSince(dismissedAt)
            shouldRestore = elapsed >= 0 && elapsed <= Self.queryMemoryWindow
        } else {
            shouldRestore = false
        }
        query = shouldRestore ? lastQuery : ""
        shouldSelectAllOnPresent = shouldRestore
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
        let showedMeeting = rows.contains { $0.matchedItem?.item.category == .meeting }
        if showedMeeting {
            lastQuery = ""
            lastDismissedAt = nil
        } else {
            lastQuery = query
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

    // MARK: - Query & Navigation

    func setQuery(_ newQuery: String) {
        guard newQuery != query else { return }
        query = newQuery
        shouldSelectAllOnPresent = false
        queryRestoredWithoutTyping = false
        actionMenu = nil
        recompute(notify: true, preservingSelection: false)
    }

    func moveSelectionDown() { stepSelection(delta: 1) }
    func moveSelectionUp() { stepSelection(delta: -1) }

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
        openActionMenu: Bool = false
    ) {
        self.appEntries = apps.map(LauncherRanker.IndexedEntry.init)
        self.mysliEntries = mysli.map(LauncherRanker.IndexedEntry.init)
        self.meetingEntries = meetings.map(LauncherRanker.IndexedEntry.init)
        self.isPresented = true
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
        if selection == .calculation, let calc = calculation {
            var items: [LauncherActionMenuItem] = [
                LauncherActionMenuItem(
                    id: "calc.copy",
                    title: "Copy Result",
                    symbolName: "doc.on.doc",
                    shortcutHint: "↵",
                    execution: .copyCalculation(value: calc.copyValue)
                )
            ]
            if calc.formattedValue != calc.copyValue {
                items.append(LauncherActionMenuItem(
                    id: "calc.copyFormatted",
                    title: "Copy Formatted (\(calc.formattedValue))",
                    symbolName: "doc.on.clipboard",
                    shortcutHint: nil,
                    execution: .copyCalculation(value: calc.formattedValue)
                ))
            }
            return items
        }

        guard let item = selectedItem else { return [] }
        let (primaryTitle, primarySymbol): (String, String) = switch item.category {
        case .app: ("Open \(item.title)", "arrow.up.forward.app")
        case .systemSetting: ("Open Settings Pane", "gearshape")
        case .mysliAction: ("Run Action", "play")
        case .meeting: ("Open Meeting", "doc.text")
        }

        var result: [LauncherActionMenuItem] = [
            LauncherActionMenuItem(
                id: "primary.\(item.id)",
                title: primaryTitle,
                symbolName: primarySymbol,
                shortcutHint: "↵",
                execution: .primary(item)
            )
        ]

        for secondary in item.secondaryActions {
            result.append(LauncherActionMenuItem(
                id: "secondary.\(secondary.kind.rawValue)",
                title: secondary.title,
                symbolName: secondary.symbolName,
                shortcutHint: secondary.shortcutHint,
                execution: .secondary(secondary, item)
            ))
        }
        return result
    }

    private func executeMenuAction(_ action: LauncherActionMenuItem) {
        switch action.execution {
        case .primary(let item):
            executePrimaryAction(for: item)
        case .secondary(let secondary, let item):
            executeSecondaryAction(secondary, on: item)
        case .copyCalculation(let value):
            copyCalculation(value: value)
        }
    }

    private func executePrimaryAction(for item: LauncherItem) {
        let rawQuery = query
        frecencyStore.recordPick(
            itemID: item.id,
            kind: Self.frecencyKind(for: item.category),
            rawQuery: rawQuery
        )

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
        lastDismissedAt = nil
        work()
    }

    private static func fileURL(for item: LauncherItem) -> URL? {
        switch item.primaryAction {
        case .openApp(let url, _): url
        case .openMeeting(let folderURL): folderURL
        case .openSystemSetting, .runMysliAction: nil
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
           !queryRestoredWithoutTyping,
           !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            recompute(notify: true, preservingSelection: true)
        }
    }

    private func appsDidChange(_ items: [LauncherItem]) {
        rebuildAppEntries(from: items)
        if isPresented {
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
                if targetStillSelected {
                    let refreshed = buildActionMenuItems()
                    if refreshed.isEmpty {
                        actionMenu = nil
                    } else {
                        let preservedIndex = previousMenuActionID
                            .flatMap { id in refreshed.firstIndex { $0.id == id } }
                            ?? min(previousMenu.selectionIndex, refreshed.count - 1)
                        actionMenu = ActionMenuState(items: refreshed, selectionIndex: preservedIndex)
                    }
                } else {
                    actionMenu = nil
                }
            }
        } else {
            selection = defaultSelection
        }

        if notify {
            onStateChanged?()
        }
    }
}
