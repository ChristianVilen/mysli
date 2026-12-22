import AppKit
import ApplicationServices
import Foundation

/// Lightweight metadata for the frontmost app captured synchronously without touching Accessibility APIs.
struct LauncherFrontApp: Sendable, Equatable {
    let pid: pid_t
    let localizedName: String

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
            localizedName: name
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
    var isTrusted: Bool { AccessibilityTrust.current() == .wholeMac }

    func menuBarRoot(for pid: pid_t, timeout: Float) -> (any LauncherAXMenuNode)? {
        guard timeout > 0 else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(app, timeout) == .success else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return SystemAXMenuNode(element: unsafeBitCast(value, to: AXUIElement.self), capturedPID: pid)
    }
}

/// Thin Sendable wrapper around an `AXUIElement` captured for one ephemeral menu bar snapshot.
// AXUIElement is a thread-safe Mach-IPC CFTypeRef without Sendable conformance in ApplicationServices.
struct SystemAXMenuNode: LauncherAXMenuNode, @unchecked Sendable {
    struct PressHooks: Sendable {
        var frontmostPID: @Sendable () -> pid_t?
        var elementPID: @Sendable (AXUIElement) -> pid_t?
        var setTimeout: @Sendable (AXUIElement, Float) -> Bool
        var isElementEnabled: @Sendable (AXUIElement) -> Bool
        var performPress: @Sendable (AXUIElement) -> Bool

        static let live = PressHooks(
            frontmostPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
            elementPID: { element in
                var pid: pid_t = 0
                return AXUIElementGetPid(element, &pid) == .success ? pid : nil
            },
            setTimeout: { AXUIElementSetMessagingTimeout($0, $1) == .success },
            isElementEnabled: { element in
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &value) == .success,
                      let value,
                      CFGetTypeID(value) == CFBooleanGetTypeID() else {
                    return false
                }
                return CFBooleanGetValue(unsafeBitCast(value, to: CFBoolean.self))
            },
            performPress: { AXUIElementPerformAction($0, kAXPressAction as CFString) == .success }
        )
    }

    private static let attributeNames: [String] = [
        kAXRoleAttribute,
        kAXTitleAttribute,
        kAXEnabledAttribute,
        kAXChildrenAttribute,
        kAXMenuItemCmdCharAttribute,
        kAXMenuItemCmdModifiersAttribute,
        kAXMenuItemCmdVirtualKeyAttribute,
        kAXMenuItemCmdGlyphAttribute,
    ]

    let element: AXUIElement
    let capturedPID: pid_t
    let hooks: PressHooks

    init(element: AXUIElement, capturedPID: pid_t, hooks: PressHooks = .live) {
        self.element = element
        self.capturedPID = capturedPID
        self.hooks = hooks
    }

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
        let enabledValue = Self.presentValue(values[2]).flatMap { obj -> Bool? in
            guard CFGetTypeID(obj) == CFBooleanGetTypeID() else { return nil }
            return obj as? Bool
        }
        let isEnabled = enabledValue
            ?? (role == kAXMenuBarRole || role == kAXMenuRole || role == kAXMenuBarItemRole)
        let children: [any LauncherAXMenuNode] = (Self.presentValue(values[3]) as? [AnyObject])?.compactMap { obj in
            guard CFGetTypeID(obj) == AXUIElementGetTypeID() else { return nil }
            return SystemAXMenuNode(
                element: unsafeBitCast(obj, to: AXUIElement.self),
                capturedPID: capturedPID,
                hooks: hooks
            )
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
        guard timeout > 0,
              hooks.elementPID(element) == capturedPID,
              hooks.frontmostPID() == capturedPID,
              hooks.setTimeout(element, timeout),
              hooks.isElementEnabled(element),
              hooks.frontmostPID() == capturedPID else {
            return false
        }
        return hooks.performPress(element)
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
        guard let key = keySymbol(fromGlyph: glyph)
            ?? keySymbol(fromCommandChar: commandChar)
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
        // AppKit stores function/navigation keys as Unicode Private Use Area scalars in AXMenuItemCmdChar;
        // reject them so callers fall back cleanly to glyph/virtualKey.
        if raw.unicodeScalars.contains(where: { (0xE000...0xF8FF).contains($0.value) }) {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.map { ($0.isASCII && $0.isLetter) ? Character($0.uppercased()) : $0 })
    }

    private static func keySymbol(fromGlyph raw: Int?) -> String? {
        guard let raw else { return nil }
        switch raw {
        case 2: return "⇥"
        case 3, 12: return "⌤"
        case 4, 11: return "↵"
        case 9: return "Space"
        case 10: return "⌦"
        case 13: return "␣"
        case 23: return "⌫"
        case 27: return "⎋"
        case 28: return "⌧"
        case 98: return "⇞"
        case 100: return "←"
        case 101: return "→"
        case 102: return "↖"
        case 104: return "↑"
        case 105: return "↘"
        case 106: return "↓"
        case 107: return "⇟"
        case 111...122: return "F\(raw - 110)"
        case 135...137: return "F\(raw - 122)"
        case 143...146: return "F\(raw - 127)"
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

    #if DEBUG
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
    #endif
}

#if DEBUG
private struct PreviewAXMenuNode: LauncherAXMenuNode {
    let itemID: String
    let onPress: (@Sendable (String) -> Bool)?

    func readAttributes(timeout: Float) -> LauncherAXMenuAttributes? { nil }
    func press(timeout: Float) -> Bool { onPress?(itemID) ?? true }
}
#endif

enum LauncherMenuBarLoadResult: Sendable {
    case loaded(LauncherMenuBarSnapshot)
    case accessibilityDenied
    case unavailable
}

/// Walks the frontmost app's `AXMenuBar` on demand with bounded depth, node count, item count, and time budget.
struct LauncherMenuBarSource: Sendable {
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
        guard !Task.isCancelled else { return .unavailable }
        let start = now()
        let deadline = start + walkBudget
        let initialRemaining = start.duration(to: deadline)
        let rootTimeout = min(perMessageTimeout, Float(initialRemaining / .seconds(1)))
        guard rootTimeout > 0 else {
            return .loaded(LauncherMenuBarSnapshot(frontApp: frontApp, items: [], truncated: true))
        }
        guard let root = accessibility.menuBarRoot(for: frontApp.pid, timeout: rootTimeout) else {
            return .unavailable
        }

        var state = WalkState()
        walkMenuBar(root: root, deadline: deadline, state: &state)
        guard !Task.isCancelled else { return .unavailable }

        var items: [LauncherMenuBarItem] = []
        var nodesByID: [String: any LauncherAXMenuNode] = [:]
        for leaf in state.leaves.sorted(by: { $0.order.lexicographicallyPrecedes($1.order) }) {
            let id = "menu.\(items.count)"
            items.append(LauncherMenuBarItem(id: id, title: leaf.title, path: leaf.path, shortcutHint: leaf.shortcutHint))
            nodesByID[id] = leaf.node
        }
        return .loaded(LauncherMenuBarSnapshot(
            frontApp: frontApp, items: items, truncated: state.truncated, nodesByID: nodesByID
        ))
    }

    @concurrent
    func press(itemID: String, in snapshot: LauncherMenuBarSnapshot) async -> Bool {
        snapshot.press(itemID: itemID, timeout: pressTimeout)
    }

    // MARK: - Private Tree Walk

    /// `order` holds the child index at each level, because the walk does not find the items in menu order.
    private struct Leaf {
        let node: any LauncherAXMenuNode
        let title: String
        let path: [String]
        let shortcutHint: String?
        let order: [Int]
    }

    /// Children that the walk still has to read. `owner` is the menu item that they belong to.
    /// It is itself a leaf when none of its children is a menu or a menu item.
    private struct PendingChildren {
        let nodes: [any LauncherAXMenuNode]
        let path: [String]
        let depth: Int
        let order: [Int]
        var owner: Leaf?
    }

    private struct WalkState {
        var leaves: [Leaf] = []
        var pending: [PendingChildren] = []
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
        let timeout = min(perMessageTimeout, Float(remaining / .seconds(1)))
        guard timeout > 0 else {
            state.truncated = true
            state.stopWalk = true
            return nil
        }
        state.visitedNodes += 1
        return node.readAttributes(timeout: timeout)
    }

    private func walkMenuBar(root: any LauncherAXMenuNode, deadline: ContinuousClock.Instant, state: inout WalkState) {
        guard let barAttrs = readNode(root, deadline: deadline, state: &state) else { return }
        for (index, topNode) in barAttrs.children.enumerated() {
            if state.stopWalk { return }
            // WindowServer always places the Apple menu at child index 0 regardless of locale.
            if index == 0 { continue }
            guard let topAttrs = readNode(topNode, deadline: deadline, state: &state) else { continue }
            let topTitle = (topAttrs.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard topAttrs.isEnabled, !topTitle.isEmpty else { continue }
            state.pending.append(PendingChildren(nodes: topAttrs.children, path: [topTitle], depth: 1, order: [index]))
        }
        // First in, first out: a large submenu, such as a font list, must not use up the limits
        // before the other menus are read.
        var next = 0
        while next < state.pending.count, !state.stopWalk {
            walkChildren(state.pending[next], deadline: deadline, state: &state)
            next += 1
        }
    }

    private func walkChildren(_ batch: PendingChildren, deadline: ContinuousClock.Instant, state: inout WalkState) {
        if batch.depth > maxDepth {
            state.truncated = true
            return
        }
        var foundSubmenu = false
        var childReadFailed = false
        for (index, node) in batch.nodes.enumerated() {
            let attrs = readNode(node, deadline: deadline, state: &state)
            if state.stopWalk { return }
            guard let attrs else {
                childReadFailed = true
                continue
            }
            let order = batch.order + [index]
            if attrs.role == kAXMenuRole {
                foundSubmenu = true
                guard attrs.isEnabled else { continue }
                state.pending.append(PendingChildren(
                    nodes: attrs.children,
                    path: batch.path,
                    depth: batch.owner == nil ? batch.depth + 1 : batch.depth,
                    order: order
                ))
            } else if attrs.role == kAXMenuItemRole {
                foundSubmenu = true
                addItem(node, attrs: attrs, path: batch.path, depth: batch.depth, order: order, state: &state)
                if state.stopWalk { return }
            }
        }
        if let owner = batch.owner, !foundSubmenu, !childReadFailed {
            appendLeaf(owner, state: &state)
        }
    }

    private func addItem(
        _ node: any LauncherAXMenuNode, attrs: LauncherAXMenuAttributes, path: [String], depth: Int,
        order: [Int], state: inout WalkState
    ) {
        let title = (attrs.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard attrs.isEnabled, !title.isEmpty else { return }
        let shortcut = LauncherMenuShortcutFormatter.format(
            commandChar: attrs.commandChar,
            modifiers: attrs.commandModifiers,
            virtualKey: attrs.commandVirtualKey,
            glyph: attrs.commandGlyph
        )
        let item = Leaf(node: node, title: title, path: path, shortcutHint: shortcut, order: order)
        if attrs.children.isEmpty {
            appendLeaf(item, state: &state)
        } else if depth < maxDepth {
            state.pending.append(PendingChildren(
                nodes: attrs.children, path: path + [title], depth: depth + 1, order: order, owner: item
            ))
        } else {
            state.truncated = true
        }
    }

    private func appendLeaf(_ leaf: Leaf, state: inout WalkState) {
        if state.leaves.count >= maxCollectedItems {
            state.truncated = true
            state.stopWalk = true
            return
        }
        state.leaves.append(leaf)
    }
}
