import Foundation

/// Pure fuzzy + frecency ranking and sectioning for Launcher items.
enum LauncherRanker {
    static let maxEmptySuggestions = 10
    static let maxTopHits = 5
    static let maxVisibleResults = 30
    private static let aliasScorePenalty = 8

    struct IndexedEntry: Sendable {
        var item: LauncherItem
        let foldedTitle: FoldedText
        let foldedAliases: [FoldedText]

        init(_ item: LauncherItem) {
            self.item = item
            self.foldedTitle = LauncherTextFolding.fold(item.title)
            self.foldedAliases = item.searchAliases.map(LauncherTextFolding.fold)
        }
    }

    static func emptyQueryRows(
        apps: [IndexedEntry],
        mysli: [IndexedEntry],
        systemSettings: [IndexedEntry],
        modeEntries: [IndexedEntry] = [],
        frecencyBoost: (String, String) -> Double
    ) -> [LauncherRow] {
        // Screen-sharing safety: NEVER include meeting titles in empty-query suggestions.
        let eligibleApps = apps.map(\.item).filter { $0.allowInEmptySuggestions && $0.category != .meeting }
        let eligibleMysli = mysli.map(\.item).filter { $0.allowInEmptySuggestions && $0.category != .meeting }
        let eligibleSettings = systemSettings.map(\.item).filter { $0.allowInEmptySuggestions && $0.category != .meeting }
        let eligibleModes = modeEntries.map(\.item).filter { $0.allowInEmptySuggestions && $0.category != .meeting }

        let allEligible = eligibleApps + eligibleMysli + eligibleModes + eligibleSettings

        var frecencyCandidates: [(item: LauncherItem, boost: Double)] = []
        for item in allEligible {
            let boost = frecencyBoost(item.id, "")
            if boost > 0 {
                frecencyCandidates.append((item, boost))
            }
        }
        frecencyCandidates.sort { lhs, rhs in
            if lhs.boost != rhs.boost { return lhs.boost > rhs.boost }
            return tieBreak(lhs.item, rhs.item)
        }

        var suggestions: [LauncherMatchedItem] = []
        var usedIDs: Set<String> = []
        for candidate in frecencyCandidates {
            guard suggestions.count < maxEmptySuggestions else { break }
            if usedIDs.insert(candidate.item.id).inserted {
                suggestions.append(LauncherMatchedItem(
                    item: candidate.item,
                    matchedUTF16Ranges: [],
                    score: candidate.boost
                ))
            }
        }

        let remainingModes = eligibleModes.filter { !usedIDs.contains($0.id) }
        let nonModeLimit = max(suggestions.count, maxEmptySuggestions - remainingModes.count)

        let fallbackApps = eligibleApps.sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning && !rhs.isRunning }
            return tieBreak(lhs, rhs)
        }
        let appTarget = min(nonModeLimit, max(suggestions.count, 6))
        for item in fallbackApps where suggestions.count < appTarget {
            if usedIDs.insert(item.id).inserted {
                suggestions.append(LauncherMatchedItem(item: item, matchedUTF16Ranges: [], score: 0))
            }
        }

        for item in eligibleMysli where suggestions.count < nonModeLimit {
            if usedIDs.insert(item.id).inserted {
                suggestions.append(LauncherMatchedItem(item: item, matchedUTF16Ranges: [], score: 0))
            }
        }

        for item in fallbackApps where suggestions.count < nonModeLimit {
            if usedIDs.insert(item.id).inserted {
                suggestions.append(LauncherMatchedItem(item: item, matchedUTF16Ranges: [], score: 0))
            }
        }

        for item in remainingModes where suggestions.count < maxEmptySuggestions {
            if usedIDs.insert(item.id).inserted {
                suggestions.append(LauncherMatchedItem(item: item, matchedUTF16Ranges: [], score: 0))
            }
        }

        guard !suggestions.isEmpty else { return [] }
        return [.sectionHeader("Suggestions")] + suggestions.map(LauncherRow.item)
    }

    static func searchRows(
        for trimmedQuery: String,
        apps: [IndexedEntry],
        mysli: [IndexedEntry],
        systemSettings: [IndexedEntry],
        meetings: [IndexedEntry],
        modeEntries: [IndexedEntry] = [],
        appName: String,
        frecencyBoost: (String, String) -> Double
    ) -> [LauncherRow] {
        let fuzzyQuery = LauncherFuzzyQuery(trimmedQuery)
        guard !fuzzyQuery.isEmpty else {
            return emptyQueryRows(
                apps: apps,
                mysli: mysli,
                systemSettings: systemSettings,
                modeEntries: modeEntries,
                frecencyBoost: frecencyBoost
            )
        }

        let allEntries = apps + mysli + modeEntries + systemSettings + meetings
        var matched: [LauncherMatchedItem] = []
        matched.reserveCapacity(min(allEntries.count, 64))

        for entry in allEntries {
            let titleMatch = LauncherFuzzyMatcher.match(query: fuzzyQuery, candidate: entry.foldedTitle)
            var bestAliasScore: Int?
            for alias in entry.foldedAliases {
                if let aliasScore = LauncherFuzzyMatcher.scoreOnly(query: fuzzyQuery, candidate: alias) {
                    let adjusted = aliasScore - aliasScorePenalty
                    if bestAliasScore.map({ adjusted > $0 }) ?? true {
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

            let boost = frecencyBoost(entry.item.id, trimmedQuery)
            matched.append(LauncherMatchedItem(
                item: entry.item,
                matchedUTF16Ranges: ranges,
                score: Double(baseScore) + boost
            ))
        }

        guard !matched.isEmpty else { return [] }

        matched.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return tieBreak(lhs.item, rhs.item)
        }

        let capped = Array(matched.prefix(maxVisibleResults))
        if capped.count <= maxTopHits + 1 {
            return [.sectionHeader("Results")] + capped.map(LauncherRow.item)
        }

        var result: [LauncherRow] = [.sectionHeader("Top Hits")]
        result.append(contentsOf: capped.prefix(maxTopHits).map(LauncherRow.item))

        let remainder = capped.dropFirst(maxTopHits)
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

    static func tieBreak(_ lhs: LauncherItem, _ rhs: LauncherItem) -> Bool {
        let lhsPriority = categoryPriority(lhs.category)
        let rhsPriority = categoryPriority(rhs.category)
        if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
        let order = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
        if order != .orderedSame { return order == .orderedAscending }
        return lhs.id < rhs.id
    }

    static func categoryPriority(_ category: LauncherItemCategory) -> Int {
        switch category {
        case .app: 0
        case .mysliAction: 1
        case .systemSetting: 2
        case .meeting: 3
        case .menuItem: 4
        }
    }
}

/// Pure menu-search session state, prefix parsing, status messaging, and row construction.
enum LauncherMenuSessionState: Sendable {
    case idle
    case loading
    case loaded(LauncherMenuBarSnapshot, LauncherMenuBarSearchIndex)
    case accessibilityDenied
    case unavailable

    static let grantAccessibilityItemID = "mysli.menu.grantAccessibility"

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
                return "No menu items found for \(snapshot.frontApp.localizedName)"
            }
            return hasRows ? nil : "No matching menu items"
        }
    }

    func rows(trimmedQuery: String, frontApp: LauncherFrontApp?, appName: String) -> [LauncherRow] {
        switch self {
        case .accessibilityDenied:
            let frontAppName = frontApp?.localizedName ?? "the frontmost app"
            let grantItem = LauncherItem(
                id: Self.grantAccessibilityItemID,
                category: .mysliAction,
                title: "Grant Accessibility for Menu Search",
                subtitle: "Open \(appName) Permissions to search \(frontAppName) menus",
                symbolName: "lock.shield",
                primaryAction: .runMysliAction(.openPermissions),
                allowInEmptySuggestions: false
            )
            return [
                .sectionHeader("Accessibility Required"),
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

    /// Returns the query text after a leading `>` mode prefix (stripping one optional space),
    /// or `nil` when `rawQuery` does not start with `>`.
    static func prefixRemainder(from rawQuery: String) -> String? {
        let strippedLeading = rawQuery.drop { $0 == " " || $0 == "\t" }
        guard strippedLeading.first == ">" else { return nil }
        var remainder = strippedLeading.dropFirst()
        if remainder.first == " " {
            remainder = remainder.dropFirst()
        }
        return String(remainder)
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
            allowInEmptySuggestions: false
        )
    }
}
