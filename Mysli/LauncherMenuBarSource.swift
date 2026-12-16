import AppKit
import ApplicationServices
import Foundation

/// Lightweight metadata for the frontmost app captured synchronously without touching Accessibility APIs.
struct LauncherFrontApp: Sendable, Equatable {
    let pid: pid_t
    let localizedName: String
    let bundleIdentifier: String?
    let iconPath: String?

    @MainActor
    static func currentFrontmost(excludingPID: pid_t = ProcessInfo.processInfo.processIdentifier) -> LauncherFrontApp? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != excludingPID else { return nil }
        let rawName = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleName = app.bundleURL?.deletingPathExtension().lastPathComponent
        let name = (rawName?.isEmpty == false ? rawName : nil)
            ?? (bundleName?.isEmpty == false ? bundleName : nil)
            ?? "Current App"
        return LauncherFrontApp(
            pid: app.processIdentifier,
            localizedName: name,
            bundleIdentifier: app.bundleIdentifier,
            iconPath: app.bundleURL?.path
        )
    }
}

/// Ephemeral in-memory representation of one enabled leaf menu bar item. Never persisted or logged.
struct LauncherMenuBarItem: Sendable, Equatable, Identifiable {
    let id: String
    let title: String
    let path: [String]
    let shortcutHint: String?

    var topLevelMenu: String { path.first ?? "" }
    var breadcrumb: String { path.joined(separator: " → ") }
    var fullPath: String { (path + [title]).joined(separator: " → ") }
}

/// Batched Accessibility attribute values read from one menu bar node.
struct LauncherAXMenuAttributes: Sendable {
    let role: String?
    let title: String?
    let isEnabled: Bool
    let children: [any LauncherAXMenuNode]
    let commandChar: String?
    let commandModifiers: Int?
    let commandVirtualKey: Int?
    let commandGlyph: Int?
}

protocol LauncherAXMenuNode: Sendable {
    func readAttributes(timeout: Float) -> LauncherAXMenuAttributes?
    func press(timeout: Float) -> Bool
}

protocol LauncherMenuBarAccessibility: Sendable {
    var isTrusted: Bool { get }
    func menuBarRoot(for pid: pid_t, timeout: Float) -> (any LauncherAXMenuNode)?
}

/// Production macOS Accessibility bridge. Reads menu bars with per-message timeouts and never prompts.
struct SystemMenuBarAccessibility: LauncherMenuBarAccessibility {
    var isTrusted: Bool { AXIsProcessTrusted() }

    func menuBarRoot(for pid: pid_t, timeout: Float) -> (any LauncherAXMenuNode)? {
        guard timeout > 0 else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(app, timeout) == .success else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return SystemAXMenuNode(element: unsafeBitCast(value, to: AXUIElement.self))
    }
}

/// Thin Sendable wrapper around an `AXUIElement` captured for one ephemeral menu bar snapshot.
private struct SystemAXMenuNode: LauncherAXMenuNode, @unchecked Sendable {
    private static let attributeNames: [String] = [
        kAXRoleAttribute, kAXTitleAttribute, kAXEnabledAttribute, kAXChildrenAttribute,
        "AXMenuItemCmdChar", "AXMenuItemCmdModifiers", "AXMenuItemCmdVirtualKey", "AXMenuItemCmdGlyph",
    ]

    let element: AXUIElement

    func readAttributes(timeout: Float) -> LauncherAXMenuAttributes? {
        guard timeout > 0, AXUIElementSetMessagingTimeout(element, timeout) == .success else { return nil }

        // Omit `.stopOnError`: absent optional attributes (like `AXMenuItemCmdChar`) return
        // `AXValue` `.axError` sentinels that we treat as nil per slot.
        var rawValues: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(
            element, Self.attributeNames as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &rawValues
        )
        guard status == .success, let values = rawValues as? [AnyObject],
              values.count == Self.attributeNames.count else { return nil }

        let role = Self.presentValue(values[0]) as? String
        let title = Self.presentValue(values[1]) as? String
        let isEnabled = (Self.presentValue(values[2]) as? NSNumber)?.boolValue
            ?? (role == kAXMenuBarRole || role == kAXMenuRole)
        let children: [any LauncherAXMenuNode] = (Self.presentValue(values[3]) as? [AnyObject])?.compactMap { obj in
            guard CFGetTypeID(obj) == AXUIElementGetTypeID() else { return nil }
            return SystemAXMenuNode(element: unsafeBitCast(obj, to: AXUIElement.self))
        } ?? []

        return LauncherAXMenuAttributes(
            role: role,
            title: title,
            isEnabled: isEnabled,
            children: children,
            commandChar: Self.presentValue(values[4]) as? String,
            commandModifiers: (Self.presentValue(values[5]) as? NSNumber)?.intValue,
            commandVirtualKey: (Self.presentValue(values[6]) as? NSNumber)?.intValue,
            commandGlyph: (Self.presentValue(values[7]) as? NSNumber)?.intValue
        )
    }

    func press(timeout: Float) -> Bool {
        guard timeout > 0, AXUIElementSetMessagingTimeout(element, timeout) == .success else { return false }
        return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    private static func presentValue(_ object: AnyObject) -> AnyObject? {
        if object is NSNull { return nil }
        if CFGetTypeID(object) == AXValueGetTypeID(),
           AXValueGetType(unsafeBitCast(object, to: AXValue.self)) == .axError {
            return nil
        }
        return object
    }
}

/// Formats macOS Accessibility menu item shortcut attributes into compact menu glyph strings (e.g. "⇧⌘P").
enum LauncherMenuShortcutFormatter {
    private static let shiftMask = 1 << 0       // kMenuShiftModifier
    private static let optionMask = 1 << 1      // kMenuOptionModifier
    private static let controlMask = 1 << 2     // kMenuControlModifier
    private static let noCommandMask = 1 << 3   // kMenuNoCommandModifier

    static func format(commandChar: String?, modifiers: Int?, virtualKey: Int?, glyph: Int?) -> String? {
        guard let key = keySymbol(fromCommandChar: commandChar)
            ?? keySymbol(fromGlyph: glyph)
            ?? keySymbol(fromVirtualKey: virtualKey) else { return nil }

        let mods = modifiers ?? 0
        var prefix = ""
        if (mods & controlMask) != 0 { prefix += "⌃" }
        if (mods & optionMask) != 0 { prefix += "⌥" }
        if (mods & shiftMask) != 0 { prefix += "⇧" }
        if (mods & noCommandMask) == 0 { prefix += "⌘" }
        return prefix + key
    }

    private static func keySymbol(fromCommandChar raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if raw == " " { return "Space" }
        let trimmed = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.map { ($0.isASCII && $0.isLetter) ? Character($0.uppercased()) : $0 })
    }

    private static func keySymbol(fromGlyph raw: Int?) -> String? {
        guard let raw else { return nil }
        switch raw {
        case 2: return "⇥"
        case 4, 11: return "↵"
        case 10: return "⌦"
        case 23: return "⌫"
        case 27: return "⎋"
        case 98: return "⇞"
        case 100: return "←"
        case 101: return "→"
        case 102: return "↖"
        case 104: return "↑"
        case 105: return "↘"
        case 106: return "↓"
        case 107: return "⇟"
        case 111...122: return "F\(raw - 110)"
        default: return nil
        }
    }

    private static func keySymbol(fromVirtualKey raw: Int?) -> String? {
        guard let raw, raw > 0, let keyCode = UInt32(exactly: raw) else { return nil }
        let symbol = KeyCombination(keyCode: keyCode, modifiers: 0).keycap.symbol
        return symbol.hasPrefix("Key ") ? nil : symbol
    }
}

/// Ephemeral in-memory menu bar snapshot bound to one captured frontmost app session.
struct LauncherMenuBarSnapshot: Sendable {
    let frontApp: LauncherFrontApp
    let items: [LauncherMenuBarItem]
    let truncated: Bool
    private let nodesByID: [String: any LauncherAXMenuNode]

    init(
        frontApp: LauncherFrontApp,
        items: [LauncherMenuBarItem],
        truncated: Bool,
        nodesByID: [String: any LauncherAXMenuNode] = [:]
    ) {
        self.frontApp = frontApp
        self.items = items
        self.truncated = truncated
        self.nodesByID = nodesByID
    }

    func press(itemID: String, timeout: Float = LauncherMenuBarSource.defaultPressTimeout) -> Bool {
        nodesByID[itemID]?.press(timeout: timeout) ?? false
    }

    static func preview(
        frontApp: LauncherFrontApp,
        items: [LauncherMenuBarItem],
        truncated: Bool = false,
        onPress: (@Sendable (String) -> Bool)? = nil
    ) -> LauncherMenuBarSnapshot {
        let nodes: [String: any LauncherAXMenuNode] = Dictionary(
            uniqueKeysWithValues: items.map { ($0.id, PreviewAXMenuNode(itemID: $0.id, onPress: onPress)) }
        )
        return LauncherMenuBarSnapshot(frontApp: frontApp, items: items, truncated: truncated, nodesByID: nodes)
    }
}

private struct PreviewAXMenuNode: LauncherAXMenuNode {
    let itemID: String
    let onPress: (@Sendable (String) -> Bool)?

    func readAttributes(timeout: Float) -> LauncherAXMenuAttributes? { nil }
    func press(timeout: Float) -> Bool { onPress?(itemID) ?? true }
}

enum LauncherMenuBarLoadResult: Sendable {
    case loaded(LauncherMenuBarSnapshot)
    case accessibilityDenied
    case unavailable
}

/// Walks the frontmost app's `AXMenuBar` on demand with bounded depth, node count, item count, and time budget.
final class LauncherMenuBarSource: Sendable {
    static let defaultMaxDepth = 6
    static let defaultMaxVisitedNodes = 2_000
    static let defaultMaxCollectedItems = 500
    static let defaultPerMessageTimeout: Float = 0.2
    static let defaultWalkBudget: Duration = .milliseconds(1500)
    static let defaultPressTimeout: Float = 0.5

    private let accessibility: any LauncherMenuBarAccessibility
    private let maxDepth: Int
    private let maxVisitedNodes: Int
    private let maxCollectedItems: Int
    private let perMessageTimeout: Float
    private let walkBudget: Duration
    private let pressTimeout: Float
    private let now: @Sendable () -> ContinuousClock.Instant

    init(
        accessibility: any LauncherMenuBarAccessibility = SystemMenuBarAccessibility(),
        maxDepth: Int = defaultMaxDepth,
        maxVisitedNodes: Int = defaultMaxVisitedNodes,
        maxCollectedItems: Int = defaultMaxCollectedItems,
        perMessageTimeout: Float = defaultPerMessageTimeout,
        walkBudget: Duration = defaultWalkBudget,
        pressTimeout: Float = defaultPressTimeout,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.accessibility = accessibility
        self.maxDepth = maxDepth
        self.maxVisitedNodes = maxVisitedNodes
        self.maxCollectedItems = maxCollectedItems
        self.perMessageTimeout = perMessageTimeout
        self.walkBudget = walkBudget
        self.pressTimeout = pressTimeout
        self.now = now
    }

    var isAccessibilityTrusted: Bool { accessibility.isTrusted }

    @concurrent
    func loadMenuBar(for frontApp: LauncherFrontApp) async -> LauncherMenuBarLoadResult {
        guard accessibility.isTrusted else { return .accessibilityDenied }
        let start = now()
        let deadline = start + walkBudget
        let initialRemaining = start.duration(to: deadline)
        guard initialRemaining > .zero else {
            return .loaded(LauncherMenuBarSnapshot(frontApp: frontApp, items: [], truncated: true))
        }
        let rootTimeout = min(perMessageTimeout, Float(initialRemaining / .seconds(1)))
        guard let root = accessibility.menuBarRoot(for: frontApp.pid, timeout: rootTimeout) else {
            return .unavailable
        }

        var state = WalkState()
        walkMenuBar(root: root, deadline: deadline, state: &state)
        return .loaded(LauncherMenuBarSnapshot(
            frontApp: frontApp, items: state.items, truncated: state.truncated, nodesByID: state.nodesByID
        ))
    }

    @concurrent
    func press(itemID: String, in snapshot: LauncherMenuBarSnapshot) async -> Bool {
        snapshot.press(itemID: itemID, timeout: pressTimeout)
    }

    // MARK: - Private Tree Walk

    private struct WalkState {
        var items: [LauncherMenuBarItem] = []
        var nodesByID: [String: any LauncherAXMenuNode] = [:]
        var visitedNodes = 0
        var truncated = false
        var stopWalk = false
    }

    private func readNode(
        _ node: any LauncherAXMenuNode, deadline: ContinuousClock.Instant, state: inout WalkState
    ) -> LauncherAXMenuAttributes? {
        if Task.isCancelled {
            state.stopWalk = true
            return nil
        }
        if state.visitedNodes >= maxVisitedNodes {
            state.truncated = true
            state.stopWalk = true
            return nil
        }
        let remaining = now().duration(to: deadline)
        guard remaining > .zero else {
            state.truncated = true
            state.stopWalk = true
            return nil
        }
        state.visitedNodes += 1
        return node.readAttributes(timeout: min(perMessageTimeout, Float(remaining / .seconds(1))))
    }

    private func walkMenuBar(root: any LauncherAXMenuNode, deadline: ContinuousClock.Instant, state: inout WalkState) {
        guard let barAttrs = readNode(root, deadline: deadline, state: &state) else { return }
        for (index, topNode) in barAttrs.children.enumerated() {
            if state.stopWalk { return }
            guard let topAttrs = readNode(topNode, deadline: deadline, state: &state) else { continue }
            let topTitle = (topAttrs.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if index == 0 && (topTitle.isEmpty || topTitle == "Apple" || topTitle == "\u{F8FF}") { continue }
            guard topAttrs.isEnabled, !topTitle.isEmpty else { continue }

            for menuChild in topAttrs.children {
                if state.stopWalk { return }
                guard let menuAttrs = readNode(menuChild, deadline: deadline, state: &state),
                      menuAttrs.isEnabled,
                      menuAttrs.role == kAXMenuRole || !menuAttrs.children.isEmpty else { continue }
                walkMenuChildren(menuAttrs.children, path: [topTitle], depth: 1, deadline: deadline, state: &state)
            }
        }
    }

    private func walkMenuChildren(
        _ children: [any LauncherAXMenuNode], path: [String], depth: Int,
        deadline: ContinuousClock.Instant, state: inout WalkState
    ) {
        if depth > maxDepth {
            state.truncated = true
            return
        }
        for child in children {
            if state.stopWalk { return }
            guard let attrs = readNode(child, deadline: deadline, state: &state) else { continue }
            processMenuNode(child, attrs: attrs, path: path, depth: depth, deadline: deadline, state: &state)
        }
    }

    private func processMenuNode(
        _ node: any LauncherAXMenuNode, attrs: LauncherAXMenuAttributes, path: [String], depth: Int,
        deadline: ContinuousClock.Instant, state: inout WalkState
    ) {
        guard attrs.isEnabled else { return }
        if attrs.role == kAXMenuRole {
            walkMenuChildren(attrs.children, path: path, depth: depth, deadline: deadline, state: &state)
            return
        }

        let title = (attrs.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        if attrs.children.isEmpty {
            appendLeaf(node: node, title: title, path: path, attrs: attrs, state: &state)
            return
        }

        var nestedMenus: [[any LauncherAXMenuNode]] = []
        var directItems: [(any LauncherAXMenuNode, LauncherAXMenuAttributes)] = []
        var foundSubmenu = false
        for subNode in attrs.children {
            if state.stopWalk { return }
            guard let subAttrs = readNode(subNode, deadline: deadline, state: &state) else { continue }
            if subAttrs.role == kAXMenuRole {
                foundSubmenu = true
                if subAttrs.isEnabled { nestedMenus.append(subAttrs.children) }
            } else if subAttrs.role == kAXMenuItemRole {
                foundSubmenu = true
                directItems.append((subNode, subAttrs))
            }
        }

        if foundSubmenu {
            guard depth < maxDepth else {
                state.truncated = true
                return
            }
            let nextPath = path + [title]
            for submenuItems in nestedMenus {
                if state.stopWalk { return }
                walkMenuChildren(submenuItems, path: nextPath, depth: depth + 1, deadline: deadline, state: &state)
            }
            for (directNode, directAttrs) in directItems {
                if state.stopWalk { return }
                processMenuNode(
                    directNode, attrs: directAttrs, path: nextPath, depth: depth + 1, deadline: deadline, state: &state
                )
            }
        } else {
            appendLeaf(node: node, title: title, path: path, attrs: attrs, state: &state)
        }
    }

    private func appendLeaf(
        node: any LauncherAXMenuNode, title: String, path: [String],
        attrs: LauncherAXMenuAttributes, state: inout WalkState
    ) {
        if state.items.count >= maxCollectedItems {
            state.truncated = true
            state.stopWalk = true
            return
        }
        let id = "menu.\(state.items.count)"
        let shortcut = LauncherMenuShortcutFormatter.format(
            commandChar: attrs.commandChar,
            modifiers: attrs.commandModifiers,
            virtualKey: attrs.commandVirtualKey,
            glyph: attrs.commandGlyph
        )
        state.items.append(LauncherMenuBarItem(id: id, title: title, path: path, shortcutHint: shortcut))
        state.nodesByID[id] = node
    }
}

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

        let rawTokens = trimmed.split(whereSeparator: \.isWhitespace)
        let fullQuery = LauncherFuzzyQuery(rawTokens.joined(separator: " "))
        guard !fullQuery.isEmpty else { return [] }

        let tokenQueries: [LauncherFuzzyQuery] = if rawTokens.count >= 2 && rawTokens.count <= Self.maxQueryTokens {
            rawTokens.map { LauncherFuzzyQuery(String($0)) }.filter { !$0.isEmpty }
        } else {
            []
        }
        let requiredMask = tokenQueries.count >= 2
            ? tokenQueries.reduce(UInt64(0)) { $0 | $1.bitmask }
            : fullQuery.bitmask

        var results: [(matched: MatchedMenuItem, order: Int)] = []
        results.reserveCapacity(min(entries.count, limit))

        for entry in entries {
            guard (entry.foldedFullPath.bitmask & requiredMask) == requiredMask else { continue }
            if let matched = matchEntry(entry, fullQuery: fullQuery, tokenQueries: tokenQueries) {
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
                guard let pathScore = LauncherFuzzyMatcher.scoreOnly(query: token, candidate: entry.foldedFullPath) else {
                    return nil
                }
                tokenTotal += pathScore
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
        guard rawRanges.count > 1 else { return rawRanges }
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
