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

    static let queryMemoryWindow: TimeInterval = 10
    static let maxEmptySuggestions = 10
    static let maxTopHits = 5
    static let maxVisibleResults = 30
    private static let aliasScorePenalty = 8

    private struct IndexedEntry {
        let item: LauncherItem
        let foldedTitle: FoldedText
        let foldedAliases: [FoldedText]

        init(_ item: LauncherItem) {
            self.item = item
            self.foldedTitle = LauncherTextFolding.fold(item.title)
            self.foldedAliases = item.searchAliases.map(LauncherTextFolding.fold)
        }
    }

    private let appIndex: LauncherAppIndex
    private let runningApps: any LauncherRunningAppControlling
    private let systemSettingsEntries: [IndexedEntry]
    private let mysliState: () -> LauncherMysliState
    private let appName: String
    private let meetingsFolder: () -> URL
    private let refreshMeetings: MeetingsRefresh
    private let calculator: LauncherCalculator
    let frecencyStore: LauncherFrecencyStore
    private let now: () -> Date
    private let actions: LauncherActionExecutor
    private let signposter = OSSignposter(subsystem: Log.subsystem, category: "launcher")

    private var appEntries: [IndexedEntry] = []
    private var mysliEntries: [IndexedEntry] = []
    private var meetingEntries: [IndexedEntry] = []

    private var lastDismissedAt: Date?
    private var lastQuery: String = ""

    private(set) var query: String = ""
    private(set) var shouldSelectAllOnPresent = false
    private(set) var calculation: LauncherCalculationResult?
    private(set) var isCalculationSelected = false
    private(set) var rows: [LauncherRow] = []
    private(set) var selectedRowIndex: Int?
    private(set) var isActionMenuOpen = false
    private(set) var actionMenuItems: [LauncherActionMenuItem] = []
    private(set) var actionMenuSelectionIndex = 0
    private(set) var isPresented = false

    var onStateChanged: (() -> Void)?
    var onSelectionChanged: (() -> Void)?
    var onPanelShouldClose: (() -> Void)?

    var selectedItem: LauncherItem? {
        guard !isCalculationSelected,
              let index = selectedRowIndex,
              rows.indices.contains(index),
              case .item(let matched) = rows[index] else {
            return nil
        }
        return matched.item
    }

    var selectedMatchedItem: LauncherMatchedItem? {
        guard !isCalculationSelected,
              let index = selectedRowIndex,
              rows.indices.contains(index),
              case .item(let matched) = rows[index] else {
            return nil
        }
        return matched
    }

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
        meetingsFolder: @escaping () -> URL = { Settings().meetingsFolder },
        refreshMeetings: MeetingsRefresh? = nil,
        calculator: LauncherCalculator = LauncherCalculator(),
        frecencyStore: LauncherFrecencyStore = LauncherFrecencyStore(),
        now: @escaping () -> Date = Date.init,
        actions: LauncherActionExecutor = .inert
    ) {
        self.appIndex = appIndex
        self.runningApps = runningApps
        self.systemSettingsEntries = systemSettingItems.map(IndexedEntry.init)
        self.mysliState = mysliState
        self.appName = appName
        self.meetingsFolder = meetingsFolder
        if let refreshMeetings {
            self.refreshMeetings = refreshMeetings
        } else {
            var activeTask: Task<Void, Never>?
            self.refreshMeetings = { root, completion in
                activeTask?.cancel()
                activeTask = Task { @MainActor in
                    let items = await meetingSource.loadItems(in: root)
                    guard !Task.isCancelled else { return }
                    completion(items)
                }
            }
        }
        self.calculator = calculator
        self.frecencyStore = frecencyStore
        self.now = now
        self.actions = actions

        rebuildAppEntries(from: appIndex.items)
        appIndex.onChange = { [weak self] items in
            self?.appsDidChange(items)
        }
    }

    // MARK: - Lifecycle

    func prepareForPresentation() {
        let interval = signposter.beginInterval("PanelOpen")
        defer { signposter.endInterval("PanelOpen", interval) }

        isPresented = true
        isActionMenuOpen = false
        actionMenuItems = []
        actionMenuSelectionIndex = 0

        let currentTime = now()
        if let dismissedAt = lastDismissedAt,
           !lastQuery.isEmpty,
           let elapsed = Optional(currentTime.timeIntervalSince(dismissedAt)),
           elapsed >= 0,
           elapsed <= Self.queryMemoryWindow {
            query = lastQuery
            shouldSelectAllOnPresent = true
        } else {
            query = ""
            shouldSelectAllOnPresent = false
        }

        rebuildAppEntries(from: appIndex.items)
        rebuildMysliEntries()

        let root = meetingsFolder()
        refreshMeetings(root) { [weak self] items in
            guard let self else { return }
            self.meetingEntries = items.map(IndexedEntry.init)
            if self.isPresented, !self.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.recompute(notify: true)
            }
        }

        recompute(notify: true)
    }

    func noteDismissed() {
        guard isPresented else { return }
        isPresented = false
        lastQuery = query
        lastDismissedAt = now()
        shouldSelectAllOnPresent = false
        isActionMenuOpen = false
        actionMenuItems = []
        actionMenuSelectionIndex = 0
    }

    func consumeSelectAllFlag() -> Bool {
        let should = shouldSelectAllOnPresent
        shouldSelectAllOnPresent = false
        return should
    }

    func clearHistory() {
        frecencyStore.clear()
        if isPresented {
            recompute(notify: true)
        }
    }

    // MARK: - Query & Navigation

    func setQuery(_ newQuery: String) {
        guard newQuery != query else { return }
        query = newQuery
        shouldSelectAllOnPresent = false
        isActionMenuOpen = false
        actionMenuItems = []
        actionMenuSelectionIndex = 0
        recompute(notify: true)
    }

    func moveSelectionDown() {
        if isActionMenuOpen {
            guard !actionMenuItems.isEmpty else { return }
            actionMenuSelectionIndex = (actionMenuSelectionIndex + 1) % actionMenuItems.count
            onSelectionChanged?()
            return
        }

        if isCalculationSelected {
            if let first = firstSelectableRowIndex() {
                isCalculationSelected = false
                selectedRowIndex = first
                onSelectionChanged?()
            }
            return
        }

        guard let current = selectedRowIndex else {
            if let first = firstSelectableRowIndex() {
                selectedRowIndex = first
                onSelectionChanged?()
            }
            return
        }

        if let next = nextSelectableRowIndex(after: current) {
            selectedRowIndex = next
            onSelectionChanged?()
        } else if calculation != nil {
            isCalculationSelected = true
            selectedRowIndex = nil
            onSelectionChanged?()
        } else if let first = firstSelectableRowIndex(), first != current {
            selectedRowIndex = first
            onSelectionChanged?()
        }
    }

    func moveSelectionUp() {
        if isActionMenuOpen {
            guard !actionMenuItems.isEmpty else { return }
            actionMenuSelectionIndex = (actionMenuSelectionIndex - 1 + actionMenuItems.count) % actionMenuItems.count
            onSelectionChanged?()
            return
        }

        if isCalculationSelected {
            if let last = lastSelectableRowIndex() {
                isCalculationSelected = false
                selectedRowIndex = last
                onSelectionChanged?()
            }
            return
        }

        guard let current = selectedRowIndex else {
            if let last = lastSelectableRowIndex() {
                selectedRowIndex = last
                onSelectionChanged?()
            }
            return
        }

        if let previous = previousSelectableRowIndex(before: current) {
            selectedRowIndex = previous
            onSelectionChanged?()
        } else if calculation != nil {
            isCalculationSelected = true
            selectedRowIndex = nil
            onSelectionChanged?()
        } else if let last = lastSelectableRowIndex(), last != current {
            selectedRowIndex = last
            onSelectionChanged?()
        }
    }

    func selectRow(_ index: Int) {
        guard rows.indices.contains(index), rows[index].isSelectable else { return }
        if isActionMenuOpen {
            isActionMenuOpen = false
            actionMenuItems = []
            actionMenuSelectionIndex = 0
        }
        isCalculationSelected = false
        selectedRowIndex = index
        onSelectionChanged?()
    }

    func selectActionMenuRow(_ index: Int) {
        guard isActionMenuOpen, actionMenuItems.indices.contains(index) else { return }
        actionMenuSelectionIndex = index
        onSelectionChanged?()
    }

    // MARK: - Actions & Key Commands

    func enterPressed() {
        if isActionMenuOpen {
            guard actionMenuItems.indices.contains(actionMenuSelectionIndex) else { return }
            executeMenuAction(actionMenuItems[actionMenuSelectionIndex])
            return
        }

        if isCalculationSelected, let calc = calculation {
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
        if isActionMenuOpen {
            isActionMenuOpen = false
            actionMenuItems = []
            actionMenuSelectionIndex = 0
            onStateChanged?()
            return
        }
        onPanelShouldClose?()
    }

    func toggleActionMenu() {
        if isActionMenuOpen {
            isActionMenuOpen = false
            actionMenuItems = []
            actionMenuSelectionIndex = 0
            onStateChanged?()
            return
        }

        let menu = buildActionMenuItems()
        guard !menu.isEmpty else { return }
        actionMenuItems = menu
        actionMenuSelectionIndex = 0
        isActionMenuOpen = true
        onStateChanged?()
    }

    func runPrimarySecondaryAction() {
        if isActionMenuOpen {
            isActionMenuOpen = false
            actionMenuItems = []
            actionMenuSelectionIndex = 0
        }

        if isCalculationSelected, let calc = calculation {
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
        guard isActionMenuOpen, actionMenuItems.indices.contains(index) else { return }
        executeMenuAction(actionMenuItems[index])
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
        self.appEntries = apps.map(IndexedEntry.init)
        self.mysliEntries = mysli.map(IndexedEntry.init)
        self.meetingEntries = meetings.map(IndexedEntry.init)
        self.isPresented = true
        self.query = query
        self.isActionMenuOpen = false
        self.actionMenuItems = []
        self.actionMenuSelectionIndex = 0
        recompute(notify: false)
        if openActionMenu {
            toggleActionMenu()
        } else {
            onStateChanged?()
        }
    }
    #endif

    // MARK: - Private execution

    private func buildActionMenuItems() -> [LauncherActionMenuItem] {
        if isCalculationSelected, let calc = calculation {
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
        let primaryTitle: String
        let primarySymbol: String
        switch item.category {
        case .app:
            primaryTitle = "Open \(item.title)"
            primarySymbol = "arrow.up.forward.app"
        case .systemSetting:
            primaryTitle = "Open Settings Pane"
            primarySymbol = "gearshape"
        case .mysliAction:
            primaryTitle = "Run Action"
            primarySymbol = "play"
        case .meeting:
            primaryTitle = "Open Meeting"
            primarySymbol = "doc.text"
        case .submode:
            primaryTitle = "Open"
            primarySymbol = "arrow.right"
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
                id: "secondary.\(secondary.id)",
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
        if let kind = Self.frecencyKind(for: item.category) {
            frecencyStore.recordPick(itemID: item.id, kind: kind, rawQuery: rawQuery)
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
            case .enterMode:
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
        work()
    }

    private static func fileURL(for item: LauncherItem) -> URL? {
        switch item.primaryAction {
        case .openApp(let url, _): return url
        case .openMeeting(let folderURL): return folderURL
        case .openSystemSetting, .runMysliAction, .enterMode: return nil
        }
    }

    private static func frecencyKind(for category: LauncherItemCategory) -> LauncherFrecencyKind? {
        switch category {
        case .app: .app
        case .systemSetting: .systemSetting
        case .mysliAction: .mysliAction
        case .meeting: .meeting
        case .submode: nil
        }
    }

    // MARK: - Indexing & Ranking

    private func appsDidChange(_ items: [LauncherItem]) {
        rebuildAppEntries(from: items)
        if isPresented {
            recompute(notify: true)
        }
    }

    private func rebuildAppEntries(from items: [LauncherItem]) {
        let enriched = LauncherRunningApps.enrich(items, using: runningApps)
        appEntries = enriched.map(IndexedEntry.init)
    }

    private func rebuildMysliEntries() {
        let items = LauncherMysliActions.items(for: mysliState(), appName: appName)
        mysliEntries = items.map(IndexedEntry.init)
    }

    private func recompute(notify: Bool) {
        let interval = signposter.beginInterval("QueryRerank")
        defer { signposter.endInterval("QueryRerank", interval) }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            calculation = nil
            isCalculationSelected = false
            rows = buildEmptyQueryRows()
            selectedRowIndex = firstSelectableRowIndex()
        } else {
            calculation = calculator.evaluate(trimmed)
            rows = buildSearchRows(for: trimmed)
            if calculation != nil {
                isCalculationSelected = true
                selectedRowIndex = nil
            } else {
                isCalculationSelected = false
                selectedRowIndex = firstSelectableRowIndex()
            }
        }

        if notify {
            onStateChanged?()
        }
    }

    private func buildEmptyQueryRows() -> [LauncherRow] {
        // Screen-sharing safety: NEVER include meeting titles in empty-query suggestions.
        let eligibleApps = appEntries.map(\.item).filter { $0.allowInEmptySuggestions && $0.category != .meeting }
        let eligibleMysli = mysliEntries.map(\.item).filter { $0.allowInEmptySuggestions && $0.category != .meeting }
        let eligibleSettings = systemSettingsEntries.map(\.item).filter { $0.allowInEmptySuggestions && $0.category != .meeting }

        let allEligible = eligibleApps + eligibleMysli + eligibleSettings
        var byID: [String: LauncherItem] = [:]
        for item in allEligible where byID[item.id] == nil {
            byID[item.id] = item
        }

        // 1. Top frecency items across apps, Mysli actions, and System Settings.
        var frecencyCandidates: [(item: LauncherItem, boost: Double)] = []
        for item in allEligible {
            let boost = frecencyStore.frecencyBoost(for: item.id, query: "")
            if boost > 0 {
                frecencyCandidates.append((item, boost))
            }
        }
        frecencyCandidates.sort { lhs, rhs in
            if lhs.boost != rhs.boost { return lhs.boost > rhs.boost }
            return Self.tieBreak(lhs.item, rhs.item)
        }

        var suggestions: [LauncherMatchedItem] = []
        var usedIDs: Set<String> = []
        for candidate in frecencyCandidates {
            guard suggestions.count < Self.maxEmptySuggestions else { break }
            if usedIDs.insert(candidate.item.id).inserted {
                suggestions.append(LauncherMatchedItem(
                    item: candidate.item,
                    matchedUTF16Ranges: [],
                    score: candidate.boost
                ))
            }
        }

        // 2. Fill remaining suggestion slots with running/top apps, then Mysli actions.
        let fallbackApps = eligibleApps.sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning && !rhs.isRunning }
            return Self.tieBreak(lhs, rhs)
        }
        let appTarget = min(Self.maxEmptySuggestions, max(suggestions.count, 6))
        for item in fallbackApps where suggestions.count < appTarget {
            if usedIDs.insert(item.id).inserted {
                suggestions.append(LauncherMatchedItem(item: item, matchedUTF16Ranges: [], score: 0))
            }
        }

        for item in eligibleMysli where suggestions.count < Self.maxEmptySuggestions {
            if usedIDs.insert(item.id).inserted {
                suggestions.append(LauncherMatchedItem(item: item, matchedUTF16Ranges: [], score: 0))
            }
        }

        for item in fallbackApps where suggestions.count < Self.maxEmptySuggestions {
            if usedIDs.insert(item.id).inserted {
                suggestions.append(LauncherMatchedItem(item: item, matchedUTF16Ranges: [], score: 0))
            }
        }

        guard !suggestions.isEmpty else { return [] }
        return [.sectionHeader("Suggestions")] + suggestions.map(LauncherRow.item)
    }

    private func buildSearchRows(for trimmedQuery: String) -> [LauncherRow] {
        let fuzzyQuery = LauncherFuzzyQuery(trimmedQuery)
        guard !fuzzyQuery.isEmpty else { return buildEmptyQueryRows() }

        var matched: [LauncherMatchedItem] = []
        let allEntries = appEntries + mysliEntries + systemSettingsEntries + meetingEntries
        matched.reserveCapacity(min(allEntries.count, 64))

        for entry in allEntries {
            let titleMatch = LauncherFuzzyMatcher.match(query: fuzzyQuery, candidate: entry.foldedTitle)
            var bestAliasScore: Int?
            for alias in entry.foldedAliases {
                if let aliasScore = LauncherFuzzyMatcher.scoreOnly(query: fuzzyQuery, candidate: alias) {
                    let adjusted = aliasScore - Self.aliasScorePenalty
                    if bestAliasScore == nil || adjusted > bestAliasScore! {
                        bestAliasScore = adjusted
                    }
                }
            }

            let baseScore: Int
            let ranges: [NSRange]
            switch (titleMatch, bestAliasScore) {
            case (.some(let tm), .some(let aliasScore)):
                baseScore = max(tm.score, aliasScore)
                ranges = tm.matchedUTF16Ranges
            case (.some(let tm), .none):
                baseScore = tm.score
                ranges = tm.matchedUTF16Ranges
            case (.none, .some(let aliasScore)):
                baseScore = aliasScore
                ranges = []
            case (.none, .none):
                continue
            }

            let boost = frecencyStore.frecencyBoost(for: entry.item.id, query: trimmedQuery)
            matched.append(LauncherMatchedItem(
                item: entry.item,
                matchedUTF16Ranges: ranges,
                score: Double(baseScore) + boost
            ))
        }

        guard !matched.isEmpty else { return [] }

        matched.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return Self.tieBreak(lhs.item, rhs.item)
        }

        let capped = Array(matched.prefix(Self.maxVisibleResults))
        if capped.count <= Self.maxTopHits + 1 {
            return [.sectionHeader("Results")] + capped.map(LauncherRow.item)
        }

        var result: [LauncherRow] = [.sectionHeader("Top Hits")]
        let topHits = capped.prefix(Self.maxTopHits)
        result.append(contentsOf: topHits.map(LauncherRow.item))

        let remainder = capped.dropFirst(Self.maxTopHits)
        let categoryOrder: [(LauncherItemCategory, String)] = [
            (.app, "Applications"),
            (.mysliAction, appName),
            (.systemSetting, "System Settings"),
            (.meeting, "Meetings"),
        ]
        for (category, headerTitle) in categoryOrder {
            let group = remainder.filter { $0.item.category == category }
            if !group.isEmpty {
                result.append(.sectionHeader(headerTitle))
                result.append(contentsOf: group.map(LauncherRow.item))
            }
        }
        return result
    }

    private static func tieBreak(_ lhs: LauncherItem, _ rhs: LauncherItem) -> Bool {
        let lhsPriority = categoryPriority(lhs.category)
        let rhsPriority = categoryPriority(rhs.category)
        if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
        let order = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
        if order != .orderedSame { return order == .orderedAscending }
        return lhs.id < rhs.id
    }

    private static func categoryPriority(_ category: LauncherItemCategory) -> Int {
        switch category {
        case .app: 0
        case .mysliAction: 1
        case .systemSetting: 2
        case .meeting: 3
        case .submode: 4
        }
    }

    private func firstSelectableRowIndex() -> Int? {
        rows.firstIndex(where: \.isSelectable)
    }

    private func lastSelectableRowIndex() -> Int? {
        rows.lastIndex(where: \.isSelectable)
    }

    private func nextSelectableRowIndex(after current: Int) -> Int? {
        guard current + 1 < rows.count else { return nil }
        for index in (current + 1)..<rows.count where rows[index].isSelectable {
            return index
        }
        return nil
    }

    private func previousSelectableRowIndex(before current: Int) -> Int? {
        guard current > 0 else { return nil }
        for index in stride(from: current - 1, through: 0, by: -1) where rows[index].isSelectable {
            return index
        }
        return nil
    }
}
