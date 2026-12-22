import Foundation

/// Pre-folded fuzzy search index for one captured menu bar snapshot.
struct LauncherMenuBarSearchIndex: Sendable {
    struct MatchedMenuItem: Sendable, Equatable {
        let item: LauncherMenuBarItem
        let titleMatchedUTF16Ranges: [NSRange]
        let score: Int
    }

    private struct Entry: Sendable {
        let index: Int
        let item: LauncherMenuBarItem
        let foldedTitle: FoldedText
        let foldedFullPath: FoldedText
    }

    private static let breadcrumbPenalty = 64
    private static let outOfOrderPenalty = 16
    private static let titleTokenBonus = 12
    private static let maxQueryTokens = 6

    private let entries: [Entry]

    init(snapshot: LauncherMenuBarSnapshot) {
        self.init(items: snapshot.items)
    }

    init(items: [LauncherMenuBarItem]) {
        self.entries = items.enumerated().map { idx, item in
            Entry(
                index: idx,
                item: item,
                foldedTitle: LauncherTextFolding.fold(item.title),
                foldedFullPath: LauncherTextFolding.fold(item.fullPath)
            )
        }
    }

    /// Groups all items by top-level menu in menu-bar order.
    func emptyQueryGroups() -> [(sectionTitle: String, items: [LauncherMenuBarItem])] {
        var groups: [(sectionTitle: String, items: [LauncherMenuBarItem])] = []
        var indexBySection: [String: Int] = [:]
        for entry in entries {
            let section = entry.item.topLevelMenu
            if let existing = indexBySection[section] {
                groups[existing].items.append(entry.item)
            } else {
                indexBySection[section] = groups.count
                groups.append((sectionTitle: section, items: [entry.item]))
            }
        }
        return groups
    }

    /// Fuzzy-searches leaf titles (preferred) and full breadcrumb paths, supporting multi-word queries.
    func search(query: String, limit: Int = 50) -> [MatchedMenuItem] {
        guard limit > 0, !entries.isEmpty else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let tokenized = LauncherFuzzyQuery.tokenized(trimmed, maxTokens: Self.maxQueryTokens)
        guard !tokenized.fullQuery.isEmpty else { return [] }

        var results: [(matched: MatchedMenuItem, order: Int)] = []
        results.reserveCapacity(min(entries.count, limit))

        for entry in entries {
            guard (entry.foldedFullPath.bitmask & tokenized.requiredMask) == tokenized.requiredMask else { continue }
            if let matched = matchEntry(entry, fullQuery: tokenized.fullQuery, tokenQueries: tokenized.tokenQueries) {
                results.append((matched, entry.index))
            }
        }

        results.sort { lhs, rhs in
            if lhs.matched.score != rhs.matched.score { return lhs.matched.score > rhs.matched.score }
            return lhs.order < rhs.order
        }
        return results.prefix(limit).map(\.matched)
    }

    private func matchEntry(
        _ entry: Entry, fullQuery: LauncherFuzzyQuery, tokenQueries: [LauncherFuzzyQuery]
    ) -> MatchedMenuItem? {
        if let titleMatch = LauncherFuzzyMatcher.match(query: fullQuery, candidate: entry.foldedTitle) {
            return MatchedMenuItem(
                item: entry.item,
                titleMatchedUTF16Ranges: titleMatch.matchedUTF16Ranges,
                score: titleMatch.score
            )
        }

        let orderedPathScore = LauncherFuzzyMatcher.scoreOnly(query: fullQuery, candidate: entry.foldedFullPath)
        if tokenQueries.count >= 2 {
            var tokenTotal = 0
            var titleRanges: [NSRange] = []
            var matchedTitleToken = false
            for token in tokenQueries {
                if orderedPathScore == nil {
                    guard let pathScore = LauncherFuzzyMatcher.scoreOnly(query: token, candidate: entry.foldedFullPath) else {
                        return nil
                    }
                    tokenTotal += pathScore
                }
                if let titleTokenMatch = LauncherFuzzyMatcher.match(query: token, candidate: entry.foldedTitle) {
                    matchedTitleToken = true
                    titleRanges.append(contentsOf: titleTokenMatch.matchedUTF16Ranges)
                }
            }
            let baseScore = orderedPathScore.map { $0 - Self.breadcrumbPenalty }
                ?? ((tokenTotal / tokenQueries.count) - Self.breadcrumbPenalty - Self.outOfOrderPenalty)
            return MatchedMenuItem(
                item: entry.item,
                titleMatchedUTF16Ranges: Self.mergeRanges(titleRanges),
                score: baseScore + (matchedTitleToken ? Self.titleTokenBonus : 0)
            )
        }

        guard let orderedPathScore else { return nil }
        return MatchedMenuItem(
            item: entry.item,
            titleMatchedUTF16Ranges: [],
            score: orderedPathScore - Self.breadcrumbPenalty
        )
    }

    private static func mergeRanges(_ rawRanges: [NSRange]) -> [NSRange] {
        guard rawRanges.count > 1 else { return rawRanges.filter { $0.length > 0 } }
        let sorted = rawRanges.sorted {
            $0.location != $1.location ? $0.location < $1.location : $0.length < $1.length
        }
        var merged: [NSRange] = []
        merged.reserveCapacity(sorted.count)
        for range in sorted where range.length > 0 {
            if let last = merged.indices.last,
               range.location <= merged[last].location + merged[last].length {
                let end = max(merged[last].location + merged[last].length, range.location + range.length)
                merged[last].length = end - merged[last].location
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}

/// Pure menu-search session state, status messaging, and row construction.
enum LauncherMenuSessionState: Sendable {
    case idle
    case loading
    case loaded(LauncherMenuBarSnapshot, LauncherMenuBarSearchIndex)
    case accessibilityDenied
    case unavailable

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    var loadedSnapshot: LauncherMenuBarSnapshot? {
        if case .loaded(let snapshot, _) = self { return snapshot }
        return nil
    }

    func statusMessage(frontApp: LauncherFrontApp?, hasRows: Bool) -> String? {
        switch self {
        case .idle, .accessibilityDenied:
            return nil
        case .loading:
            return frontApp.map { "Reading \($0.localizedName) menus…" } ?? "Reading menus…"
        case .unavailable:
            return frontApp.map { "No menu items found for \($0.localizedName)" } ?? "No menu items found"
        case .loaded(let snapshot, _):
            if snapshot.items.isEmpty {
                return snapshot.truncated
                    ? "Not all menus were read"
                    : "No menu items found for \(snapshot.frontApp.localizedName)"
            }
            if hasRows { return nil }
            return snapshot.truncated
                ? "No matching menu items.\nNot all menus were read."
                : "No matching menu items"
        }
    }

    func rows(trimmedQuery: String, frontApp: LauncherFrontApp?, appName: String) -> [LauncherRow] {
        switch self {
        case .accessibilityDenied:
            let frontAppName = frontApp?.localizedName ?? "the frontmost app"
            let grantItem = LauncherItem(
                id: "mysli.menu.grantAccessibility",
                category: .mysliAction,
                title: "Grant \(MysliPermission.accessibility.title) for Menu Search",
                subtitle: "Open \(appName) Permissions to search \(frontAppName) menus",
                symbolName: "lock.shield",
                primaryAction: .runMysliAction(.openPermissions),
                allowInEmptySuggestions: false,
                recordsFrecency: false
            )
            return [
                .sectionHeader("\(MysliPermission.accessibility.title) Required"),
                .item(LauncherMatchedItem(item: grantItem, matchedUTF16Ranges: [], score: 0)),
            ]
        case .idle, .loading, .unavailable:
            return []
        case .loaded(let snapshot, let index):
            if trimmedQuery.isEmpty {
                var result: [LauncherRow] = []
                for group in index.emptyQueryGroups() {
                    result.append(.sectionHeader(group.sectionTitle))
                    result.append(contentsOf: group.items.map {
                        .item(LauncherMatchedItem(item: Self.makeLauncherItem($0), matchedUTF16Ranges: [], score: 0))
                    })
                }
                return result
            }
            let matches = index.search(query: trimmedQuery)
            guard !matches.isEmpty else { return [] }
            var result: [LauncherRow] = [.sectionHeader("\(snapshot.frontApp.localizedName) Menus")]
            result.append(contentsOf: matches.map {
                .item(LauncherMatchedItem(
                    item: Self.makeLauncherItem($0.item),
                    matchedUTF16Ranges: $0.titleMatchedUTF16Ranges,
                    score: Double($0.score)
                ))
            })
            return result
        }
    }

    private static func makeLauncherItem(_ item: LauncherMenuBarItem) -> LauncherItem {
        LauncherItem(
            id: item.id,
            category: .menuItem,
            title: item.title,
            subtitle: item.breadcrumb,
            symbolName: "menubar.rectangle",
            shortcutHint: item.shortcutHint,
            primaryAction: .runMenuItem(id: item.id, fullPath: item.fullPath),
            secondaryActions: [.copyMenuPath],
            allowInEmptySuggestions: false,
            recordsFrecency: false
        )
    }
}

/// Manages one ephemeral menu-search session for the captured frontmost app: async AX walk,
/// background search-index construction, cancellation, and post-dismiss `AXPress` execution.
@MainActor
final class LauncherMenuSession {
    private enum IndexedLoadResult: Sendable {
        case loaded(LauncherMenuBarSnapshot, LauncherMenuBarSearchIndex)
        case accessibilityDenied
        case unavailable
    }

    private let menuBarSource: LauncherMenuBarSource
    private var menuLoadState: LauncherMenuSessionState = .idle
    private var menuLoadTask: Task<Void, Never>?
    private var menuLoadGeneration = 0

    private(set) var capturedFrontApp: LauncherFrontApp?

    init(menuBarSource: LauncherMenuBarSource) {
        self.menuBarSource = menuBarSource
    }

    isolated deinit {
        cancel(clearState: false)
    }

    var isLoading: Bool { menuLoadState.isLoading }
    var wasCut: Bool { menuLoadState.loadedSnapshot?.truncated ?? false }

    func emptyStateMessage(hasRows: Bool) -> String? {
        menuLoadState.statusMessage(frontApp: capturedFrontApp, hasRows: hasRows)
    }

    func rows(trimmedQuery: String, appName: String) -> [LauncherRow] {
        menuLoadState.rows(trimmedQuery: trimmedQuery, frontApp: capturedFrontApp, appName: appName)
    }

    func captureFrontApp(_ app: LauncherFrontApp?) {
        cancel(clearState: true)
        capturedFrontApp = app
    }

    func reset() {
        cancel(clearState: true)
        capturedFrontApp = nil
    }

    func cancel(clearState: Bool) {
        menuLoadTask?.cancel()
        menuLoadTask = nil
        menuLoadGeneration += 1
        if clearState {
            menuLoadState = .idle
        }
    }

    func cancelIfLoading() {
        if case .loading = menuLoadState {
            cancel(clearState: true)
        }
    }

    func beginLoadIfNeeded(onLoaded: @escaping @MainActor () -> Void) {
        guard menuBarSource.isAccessibilityTrusted else {
            cancel(clearState: false)
            menuLoadState = .accessibilityDenied
            return
        }
        guard let app = capturedFrontApp else {
            cancel(clearState: false)
            menuLoadState = .unavailable
            return
        }
        if case .loaded(let snapshot, _) = menuLoadState, snapshot.frontApp.pid == app.pid {
            return
        }
        if case .loading = menuLoadState {
            return
        }

        cancel(clearState: false)
        let generation = menuLoadGeneration
        let source = menuBarSource
        menuLoadState = .loading
        menuLoadTask = Task { @MainActor [weak self] in
            let result = await Self.loadIndexedMenuBar(for: app, using: source)
            guard !Task.isCancelled else { return }
            self?.didLoad(result, generation: generation, onLoaded: onLoaded)
        }
    }

    func executePress(itemID: String, dismissAndRun: (() -> Void) -> Void) {
        guard let snapshot = menuLoadState.loadedSnapshot else {
            dismissAndRun {}
            return
        }
        let source = menuBarSource
        dismissAndRun {
            Task {
                let pressed = await source.press(itemID: itemID, in: snapshot)
                if !pressed {
                    Log.launcher.error("Could not press menu bar item")
                }
            }
        }
    }

    #if DEBUG
    func seedPreviewState(
        frontApp: LauncherFrontApp?,
        menuSnapshot: LauncherMenuBarSnapshot?,
        menuAccessibilityDenied: Bool,
        mode: LauncherMode
    ) {
        cancel(clearState: true)
        capturedFrontApp = frontApp ?? menuSnapshot?.frontApp
        if menuAccessibilityDenied {
            menuLoadState = .accessibilityDenied
        } else if let menuSnapshot {
            menuLoadState = .loaded(menuSnapshot, LauncherMenuBarSearchIndex(snapshot: menuSnapshot))
        } else if mode == .menu {
            menuLoadState = .unavailable
        } else {
            menuLoadState = .idle
        }
    }
    #endif

    private func didLoad(_ result: IndexedLoadResult, generation: Int, onLoaded: @MainActor () -> Void) {
        guard generation == menuLoadGeneration else { return }
        menuLoadTask = nil
        switch result {
        case .loaded(let snapshot, let index):
            menuLoadState = .loaded(snapshot, index)
            if snapshot.truncated {
                Log.launcher.info("Menu search was cut at \(snapshot.items.count) items")
            }
        case .accessibilityDenied:
            menuLoadState = .accessibilityDenied
        case .unavailable:
            menuLoadState = .unavailable
            Log.launcher.info("Menu search unavailable: the app gave no menu bar")
        }
        onLoaded()
    }

    @concurrent
    private static func loadIndexedMenuBar(
        for frontApp: LauncherFrontApp,
        using source: LauncherMenuBarSource
    ) async -> IndexedLoadResult {
        switch await source.loadMenuBar(for: frontApp) {
        case .loaded(let snapshot):
            guard !Task.isCancelled else { return .unavailable }
            let index = LauncherMenuBarSearchIndex(snapshot: snapshot)
            guard !Task.isCancelled else { return .unavailable }
            return .loaded(snapshot, index)
        case .accessibilityDenied:
            return .accessibilityDenied
        case .unavailable:
            return .unavailable
        }
    }
}
