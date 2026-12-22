import ApplicationServices
import Carbon.HIToolbox
import os
import XCTest
@testable import Mysli

final class LauncherMenuBarSourceTests: XCTestCase {
    private let sampleApp = LauncherFrontApp(pid: 4242, localizedName: "Preview")

    private func makeAppleMenu(title: String = "Apple", child: FakeAXMenuNode? = nil) -> FakeAXMenuNode {
        let appleItem = child ?? FakeAXMenuNode(role: "AXMenuItem", title: "About This Mac")
        return FakeAXMenuNode(
            role: "AXMenuBarItem",
            title: title,
            children: [FakeAXMenuNode(role: "AXMenu", children: [appleItem])]
        )
    }

    // MARK: - Trust & Unavailability

    func testUntrustedReturnsAccessibilityDeniedWithoutTouchingMenuBar() async {
        let root = FakeAXMenuNode(role: "AXMenuBar")
        let ax = FakeMenuBarAccessibility(isTrusted: false, root: root)
        let source = LauncherMenuBarSource(accessibility: ax)

        let result = await source.loadMenuBar(for: sampleApp)

        guard case .accessibilityDenied = result else {
            return XCTFail("Expected .accessibilityDenied, got \(result)")
        }
        XCTAssertFalse(source.isAccessibilityTrusted)
        XCTAssertEqual(ax.rootRequestCount, 0)
        XCTAssertEqual(root.readCount, 0)
    }

    func testMissingMenuBarRootReturnsUnavailable() async {
        let ax = FakeMenuBarAccessibility(isTrusted: true, root: nil)
        let source = LauncherMenuBarSource(accessibility: ax)

        let result = await source.loadMenuBar(for: sampleApp)

        guard case .unavailable = result else {
            return XCTFail("Expected .unavailable, got \(result)")
        }
        XCTAssertEqual(ax.rootRequestCount, 1)
    }

    // MARK: - Tree Flattening & Filtering

    func testFlattensNestedMenusSkipsAppleSeparatorsAndDisabledSubtrees() async {
        let hiddenDisabledChild = FakeAXMenuNode(role: "AXMenuItem", title: "Never Reach Me", isEnabled: true)
        let disabledSubmenuMenu = FakeAXMenuNode(role: "AXMenu", isEnabled: true, children: [hiddenDisabledChild])
        let disabledSubmenuItem = FakeAXMenuNode(
            role: "AXMenuItem",
            title: "Disabled Submenu",
            isEnabled: false,
            children: [disabledSubmenuMenu]
        )

        let pdfLeaf = FakeAXMenuNode(
            role: "AXMenuItem",
            title: "PDF…",
            isEnabled: true,
            commandChar: "p",
            commandModifiers: 1
        )
        let exportSubmenu = FakeAXMenuNode(role: "AXMenu", isEnabled: true, children: [pdfLeaf])
        let exportParent = FakeAXMenuNode(role: "AXMenuItem", title: "Export As", isEnabled: true, children: [exportSubmenu])
        let separator = FakeAXMenuNode(role: "AXMenuItem", title: "", isEnabled: true)
        let disabledLeaf = FakeAXMenuNode(role: "AXMenuItem", title: "Revert", isEnabled: false)
        let saveLeaf = FakeAXMenuNode(
            role: "AXMenuItem",
            title: "Save",
            isEnabled: true,
            commandChar: "S",
            commandModifiers: 0
        )

        let fileMenu = FakeAXMenuNode(
            role: "AXMenu",
            isEnabled: true,
            children: [saveLeaf, separator, disabledLeaf, disabledSubmenuItem, exportParent]
        )
        let fileTop = FakeAXMenuNode(role: "AXMenuBarItem", title: "File", isEnabled: true, children: [fileMenu])

        let appleItem = FakeAXMenuNode(role: "AXMenuItem", title: "About This Mac", isEnabled: true)
        let appleTop = makeAppleMenu(title: "Apple", child: appleItem)

        let copyLeaf = FakeAXMenuNode(role: "AXMenuItem", title: "Copy", isEnabled: true, commandChar: "c", commandModifiers: 0)
        let editMenu = FakeAXMenuNode(role: "AXMenu", isEnabled: true, children: [copyLeaf])
        let editTop = FakeAXMenuNode(role: "AXMenuBarItem", title: "Edit", isEnabled: true, children: [editMenu])

        let root = FakeAXMenuNode(role: "AXMenuBar", isEnabled: true, children: [appleTop, fileTop, editTop])
        let source = LauncherMenuBarSource(accessibility: FakeMenuBarAccessibility(isTrusted: true, root: root))

        let result = await source.loadMenuBar(for: sampleApp)

        guard case .loaded(let snapshot) = result else {
            return XCTFail("Expected .loaded snapshot")
        }
        XCTAssertFalse(snapshot.truncated)
        XCTAssertEqual(snapshot.frontApp, sampleApp)
        XCTAssertEqual(snapshot.items, [
            LauncherMenuBarItem(id: "menu.0", title: "Save", path: ["File"], shortcutHint: "⌘S"),
            LauncherMenuBarItem(id: "menu.1", title: "PDF…", path: ["File", "Export As"], shortcutHint: "⇧⌘P"),
            LauncherMenuBarItem(id: "menu.2", title: "Copy", path: ["Edit"], shortcutHint: "⌘C"),
        ])
        XCTAssertEqual(snapshot.items[1].topLevelMenu, "File")
        XCTAssertEqual(snapshot.items[1].breadcrumb, "File → Export As")
        XCTAssertEqual(snapshot.items[1].fullPath, "File → Export As → PDF…")
        XCTAssertEqual(appleTop.readCount, 0, "Apple menu at index 0 must not be read")
        XCTAssertEqual(appleItem.readCount, 0, "Apple menu must not be walked")
        XCTAssertEqual(disabledSubmenuMenu.readCount, 0, "Must not descend into disabled submenus")
        XCTAssertEqual(hiddenDisabledChild.readCount, 0, "Must not visit children of disabled submenus")
    }

    func testSkipsLocalizedAppleMenuAtIndexZeroWithoutReadingIt() async {
        let appleChild = FakeAXMenuNode(role: "AXMenuItem", title: "Käynnistä uudelleen…", isEnabled: true)
        let localizedAppleTop = makeAppleMenu(title: "Omena", child: appleChild)
        let openLeaf = FakeAXMenuNode(role: "AXMenuItem", title: "Open…", isEnabled: true)
        let fileTop = FakeAXMenuNode(
            role: "AXMenuBarItem",
            title: "File",
            isEnabled: true,
            children: [FakeAXMenuNode(role: "AXMenu", children: [openLeaf])]
        )
        let root = FakeAXMenuNode(role: "AXMenuBar", children: [localizedAppleTop, fileTop])
        let source = LauncherMenuBarSource(accessibility: FakeMenuBarAccessibility(isTrusted: true, root: root))

        let result = await source.loadMenuBar(for: sampleApp)

        guard case .loaded(let snapshot) = result else {
            return XCTFail("Expected .loaded snapshot")
        }
        XCTAssertEqual(snapshot.items.map(\.title), ["Open…"])
        XCTAssertEqual(localizedAppleTop.readCount, 0)
        XCTAssertEqual(appleChild.readCount, 0)
    }

    func testSkipsNonMenuItemCustomViewsInsideMenu() async {
        let searchField = FakeAXMenuNode(role: "AXTextField", title: "Search")
        let customGroup = FakeAXMenuNode(role: "AXGroup", title: "Spotlight Widget")
        let customButton = FakeAXMenuNode(role: "AXButton", title: "Help Button")
        let helpLeaf = FakeAXMenuNode(role: "AXMenuItem", title: "Preview Help")
        let helpTop = FakeAXMenuNode(
            role: "AXMenuBarItem",
            title: "Help",
            children: [FakeAXMenuNode(role: "AXMenu", children: [searchField, customGroup, customButton, helpLeaf])]
        )
        let root = FakeAXMenuNode(role: "AXMenuBar", children: [makeAppleMenu(), helpTop])
        let source = LauncherMenuBarSource(accessibility: FakeMenuBarAccessibility(isTrusted: true, root: root))

        let result = await source.loadMenuBar(for: sampleApp)

        guard case .loaded(let snapshot) = result else {
            return XCTFail("Expected .loaded snapshot")
        }
        XCTAssertEqual(snapshot.items.map(\.title), ["Preview Help"])
    }

    func testFailedSubmenuChildReadDoesNotTurnParentIntoLeaf() async {
        let failingSubmenu = FakeAXMenuNode.failingRead()
        let servicesItem = FakeAXMenuNode(role: "AXMenuItem", title: "Services", children: [failingSubmenu])
        let saveLeaf = FakeAXMenuNode(role: "AXMenuItem", title: "Save")
        let fileTop = FakeAXMenuNode(
            role: "AXMenuBarItem",
            title: "File",
            children: [FakeAXMenuNode(role: "AXMenu", children: [servicesItem, saveLeaf])]
        )
        let root = FakeAXMenuNode(role: "AXMenuBar", children: [makeAppleMenu(), fileTop])
        let source = LauncherMenuBarSource(accessibility: FakeMenuBarAccessibility(isTrusted: true, root: root))

        let result = await source.loadMenuBar(for: sampleApp)

        guard case .loaded(let snapshot) = result else {
            return XCTFail("Expected .loaded snapshot")
        }
        XCTAssertEqual(snapshot.items.map(\.title), ["Save"])
        XCTAssertEqual(failingSubmenu.readCount, 1)
    }

    // MARK: - Limits & Budget

    func testEnforcesMaxDepthAndContinuesSiblingMenus() async {
        let depth3Leaf = FakeAXMenuNode(role: "AXMenuItem", title: "Too Deep")
        let depth2Submenu = FakeAXMenuNode(role: "AXMenu", children: [depth3Leaf])
        let depth2Item = FakeAXMenuNode(role: "AXMenuItem", title: "Level 2", children: [depth2Submenu])
        let depth1Submenu = FakeAXMenuNode(role: "AXMenu", children: [depth2Item])
        let depth1Item = FakeAXMenuNode(role: "AXMenuItem", title: "Level 1", children: [depth1Submenu])
        let fileTop = FakeAXMenuNode(
            role: "AXMenuBarItem",
            title: "File",
            children: [FakeAXMenuNode(role: "AXMenu", children: [depth1Item])]
        )
        let editLeaf = FakeAXMenuNode(role: "AXMenuItem", title: "Paste")
        let editTop = FakeAXMenuNode(
            role: "AXMenuBarItem",
            title: "Edit",
            children: [FakeAXMenuNode(role: "AXMenu", children: [editLeaf])]
        )
        let root = FakeAXMenuNode(role: "AXMenuBar", children: [makeAppleMenu(), fileTop, editTop])
        let source = LauncherMenuBarSource(
            accessibility: FakeMenuBarAccessibility(isTrusted: true, root: root),
            maxDepth: 2
        )

        let result = await source.loadMenuBar(for: sampleApp)

        guard case .loaded(let snapshot) = result else {
            return XCTFail("Expected .loaded snapshot")
        }
        XCTAssertTrue(snapshot.truncated)
        XCTAssertEqual(snapshot.items.map(\.title), ["Paste"])
        XCTAssertEqual(depth1Submenu.readCount, 0, "Must not read children once depth reaches maxDepth")
        XCTAssertEqual(depth3Leaf.readCount, 0)
    }

    func testEnforcesMaxVisitedNodes() async {
        let leaves = (0..<10).map { FakeAXMenuNode(role: "AXMenuItem", title: "Item \($0)") }
        let fileTop = FakeAXMenuNode(
            role: "AXMenuBarItem",
            title: "File",
            children: [FakeAXMenuNode(role: "AXMenu", children: leaves)]
        )
        let root = FakeAXMenuNode(role: "AXMenuBar", children: [makeAppleMenu(), fileTop])
        // Visits: root (1), fileTop (2), AXMenu (3), leaves[0] (4), leaves[1] (5) -> stops before leaves[2].
        let source = LauncherMenuBarSource(
            accessibility: FakeMenuBarAccessibility(isTrusted: true, root: root),
            maxVisitedNodes: 5
        )

        let result = await source.loadMenuBar(for: sampleApp)

        guard case .loaded(let snapshot) = result else {
            return XCTFail("Expected .loaded snapshot")
        }
        XCTAssertTrue(snapshot.truncated)
        XCTAssertEqual(snapshot.items.map(\.title), ["Item 0", "Item 1"])
        XCTAssertEqual(leaves[2].readCount, 0)
    }

    func testReadsTheTopLevelOfEveryMenuBeforeASubmenuAndKeepsMenuOrder() async {
        func menu(_ title: String, _ items: [FakeAXMenuNode]) -> FakeAXMenuNode {
            FakeAXMenuNode(role: "AXMenuBarItem", title: title, children: [FakeAXMenuNode(role: "AXMenu", children: items)])
        }
        let deepItems = (0..<10).map { FakeAXMenuNode(role: "AXMenuItem", title: "Recent \($0)") }
        let recent = FakeAXMenuNode(
            role: "AXMenuItem", title: "Open Recent", children: [FakeAXMenuNode(role: "AXMenu", children: deepItems)]
        )
        let root = FakeAXMenuNode(role: "AXMenuBar", children: [
            makeAppleMenu(),
            menu("File", [recent, FakeAXMenuNode(role: "AXMenuItem", title: "Save")]),
            menu("Window", [FakeAXMenuNode(role: "AXMenuItem", title: "Zoom")]),
        ])
        // root, 2 menu titles, 2 menus, 3 top items, and the submenu with two of its items.
        let source = LauncherMenuBarSource(
            accessibility: FakeMenuBarAccessibility(isTrusted: true, root: root),
            maxVisitedNodes: 11
        )

        let result = await source.loadMenuBar(for: sampleApp)

        guard case .loaded(let snapshot) = result else {
            return XCTFail("Expected .loaded snapshot")
        }
        XCTAssertTrue(snapshot.truncated)
        XCTAssertEqual(snapshot.items.map(\.fullPath), [
            "File → Open Recent → Recent 0", "File → Open Recent → Recent 1", "File → Save", "Window → Zoom",
        ])
    }

    func testCutMenuListSaysThatNotAllMenusWereRead() {
        func message(items: [LauncherMenuBarItem], truncated: Bool) -> String? {
            let snapshot = LauncherMenuBarSnapshot.preview(frontApp: sampleApp, items: items, truncated: truncated)
            return LauncherMenuSessionState.loaded(snapshot, LauncherMenuBarSearchIndex(snapshot: snapshot))
                .statusMessage(frontApp: sampleApp, hasRows: false)
        }
        let save = LauncherMenuBarItem(id: "menu.0", title: "Save", path: ["File"], shortcutHint: nil)

        XCTAssertNotEqual(message(items: [save], truncated: true), message(items: [save], truncated: false))
        XCTAssertNotEqual(message(items: [], truncated: true), message(items: [], truncated: false))
    }

    func testEnforcesMaxCollectedItems() async {
        let leaves = (0..<6).map { FakeAXMenuNode(role: "AXMenuItem", title: "Action \($0)") }
        let fileTop = FakeAXMenuNode(
            role: "AXMenuBarItem",
            title: "File",
            children: [FakeAXMenuNode(role: "AXMenu", children: leaves)]
        )
        let root = FakeAXMenuNode(role: "AXMenuBar", children: [makeAppleMenu(), fileTop])
        let source = LauncherMenuBarSource(
            accessibility: FakeMenuBarAccessibility(isTrusted: true, root: root),
            maxCollectedItems: 3
        )

        let result = await source.loadMenuBar(for: sampleApp)

        guard case .loaded(let snapshot) = result else {
            return XCTFail("Expected .loaded snapshot")
        }
        XCTAssertTrue(snapshot.truncated)
        XCTAssertEqual(snapshot.items.map(\.title), ["Action 0", "Action 1", "Action 2"])
    }

    func testEnforcesWalkBudgetUsingInjectedClock() async {
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let advance: @Sendable () -> Void = {
            clock.withLock { $0 += .milliseconds(400) }
        }
        let leaves = (0..<6).map {
            FakeAXMenuNode(role: "AXMenuItem", title: "Slow \($0)", onRead: advance)
        }
        let fileTop = FakeAXMenuNode(
            role: "AXMenuBarItem",
            title: "File",
            children: [FakeAXMenuNode(role: "AXMenu", children: leaves)]
        )
        let root = FakeAXMenuNode(role: "AXMenuBar", children: [makeAppleMenu(), fileTop])
        let source = LauncherMenuBarSource(
            accessibility: FakeMenuBarAccessibility(isTrusted: true, root: root),
            walkBudget: .milliseconds(900),
            now: { clock.withLock { $0 } }
        )

        let result = await source.loadMenuBar(for: sampleApp)

        guard case .loaded(let snapshot) = result else {
            return XCTFail("Expected .loaded snapshot")
        }
        XCTAssertTrue(snapshot.truncated)
        XCTAssertLessThan(snapshot.items.count, leaves.count)
        XCTAssertGreaterThanOrEqual(snapshot.items.count, 1)
    }

    func testCancelledWalkReturnsUnavailable() async {
        let leaf = FakeAXMenuNode(role: "AXMenuItem", title: "Save")
        let fileTop = FakeAXMenuNode(
            role: "AXMenuBarItem",
            title: "File",
            children: [FakeAXMenuNode(role: "AXMenu", children: [leaf])]
        )
        let root = FakeAXMenuNode(
            role: "AXMenuBar",
            children: [makeAppleMenu(), fileTop],
            onRead: { withUnsafeCurrentTask { $0?.cancel() } }
        )
        let source = LauncherMenuBarSource(accessibility: FakeMenuBarAccessibility(isTrusted: true, root: root))

        let task = Task { await source.loadMenuBar(for: sampleApp) }
        let result = await task.value

        guard case .unavailable = result else {
            return XCTFail("Expected .unavailable when cancelled, got \(result)")
        }
        XCTAssertEqual(root.readCount, 1)
        XCTAssertEqual(fileTop.readCount, 0)
        XCTAssertEqual(leaf.readCount, 0)
    }

    // MARK: - Shortcut Formatter

    func testShortcutFormatterModifiersAndCommandChars() {
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: "s", modifiers: 0, virtualKey: nil, glyph: nil),
            "⌘S"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: "s", modifiers: nil, virtualKey: nil, glyph: nil),
            "⌘S"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: "p", modifiers: 1, virtualKey: nil, glyph: nil),
            "⇧⌘P"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: "i", modifiers: 2, virtualKey: nil, glyph: nil),
            "⌥⌘I"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: "f", modifiers: 4, virtualKey: nil, glyph: nil),
            "⌃⌘F"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: "k", modifiers: 7, virtualKey: nil, glyph: nil),
            "⌃⌥⇧⌘K"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: "a", modifiers: 4 | 8, virtualKey: nil, glyph: nil),
            "⌃A"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: " ", modifiers: 0, virtualKey: nil, glyph: nil),
            "⌘Space"
        )
    }

    func testShortcutFormatterRejectsPUACommandCharsAndPrefersGlyph() {
        // AppKit sets PUA scalar U+F700 (NSUpArrowFunctionKey) in AXMenuItemCmdChar alongside glyph 104.
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: "\u{F700}", modifiers: 0, virtualKey: nil, glyph: 104),
            "⌘↑"
        )
        // Glyph wins over printable commandChar when both are present.
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: "x", modifiers: 8, virtualKey: nil, glyph: 100),
            "←"
        )
        // PUA commandChar with no glyph falls back to virtualKey rather than rendering a missing-glyph box.
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: "\u{F70F}", modifiers: 1, virtualKey: Int(kVK_F12), glyph: nil),
            "⇧⌘F12"
        )
        // PUA commandChar alone produces nil.
        XCTAssertNil(
            LauncherMenuShortcutFormatter.format(commandChar: "\u{F700}", modifiers: 0, virtualKey: nil, glyph: nil)
        )
    }

    func testShortcutFormatterSpaceAndExtendedCarbonGlyphs() {
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 0, virtualKey: nil, glyph: 9),
            "⌘Space"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 8, virtualKey: nil, glyph: 3),
            "⌤"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 8, virtualKey: nil, glyph: 12),
            "⌤"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 8, virtualKey: nil, glyph: 13),
            "␣"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 8, virtualKey: nil, glyph: 28),
            "⌧"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 8, virtualKey: nil, glyph: 135),
            "F13"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 8, virtualKey: nil, glyph: 137),
            "F15"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 8, virtualKey: nil, glyph: 143),
            "F16"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 8, virtualKey: nil, glyph: 146),
            "F19"
        )
    }

    func testShortcutFormatterGlyphsVirtualKeysAndEmptyCases() {
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: "\0", modifiers: 0, virtualKey: nil, glyph: 11),
            "⌘↵"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 8, virtualKey: nil, glyph: 2),
            "⇥"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 0, virtualKey: nil, glyph: 23),
            "⌘⌫"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 2 | 4 | 8, virtualKey: nil, glyph: 100),
            "⌃⌥←"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 8, virtualKey: nil, glyph: 101),
            "→"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 8, virtualKey: nil, glyph: 104),
            "↑"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 8, virtualKey: nil, glyph: 106),
            "↓"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 8, virtualKey: nil, glyph: 115),
            "F5"
        )
        XCTAssertEqual(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 1, virtualKey: Int(kVK_F12), glyph: nil),
            "⇧⌘F12"
        )
        XCTAssertNil(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: 0, virtualKey: 0, glyph: nil)
        )
        XCTAssertNil(
            LauncherMenuShortcutFormatter.format(commandChar: "\0", modifiers: 0, virtualKey: 999, glyph: 0)
        )
        XCTAssertNil(
            LauncherMenuShortcutFormatter.format(commandChar: nil, modifiers: nil, virtualKey: nil, glyph: nil)
        )
    }

    // MARK: - AXPress Execution

    func testPressInvokesOnlySelectedLeafAndRejectsUnknownID() async {
        let saveLeaf = FakeAXMenuNode(role: "AXMenuItem", title: "Save")
        let printLeaf = FakeAXMenuNode(role: "AXMenuItem", title: "Print…")
        let fileTop = FakeAXMenuNode(
            role: "AXMenuBarItem",
            title: "File",
            children: [FakeAXMenuNode(role: "AXMenu", children: [saveLeaf, printLeaf])]
        )
        let root = FakeAXMenuNode(role: "AXMenuBar", children: [makeAppleMenu(), fileTop])
        let source = LauncherMenuBarSource(
            accessibility: FakeMenuBarAccessibility(isTrusted: true, root: root),
            pressTimeout: 0.35
        )

        let result = await source.loadMenuBar(for: sampleApp)
        guard case .loaded(let snapshot) = result else {
            return XCTFail("Expected .loaded snapshot")
        }

        let pressedKnown = await source.press(itemID: "menu.1", in: snapshot)
        let pressedUnknown = await source.press(itemID: "menu.999", in: snapshot)

        XCTAssertTrue(pressedKnown)
        XCTAssertFalse(pressedUnknown)
        XCTAssertEqual(saveLeaf.pressCount, 0)
        XCTAssertEqual(printLeaf.pressCount, 1)
        XCTAssertEqual(printLeaf.lastPressTimeout, 0.35)
    }

    func testSystemAXMenuNodePressVerifiesEnabledAndFrontmostPIDBeforePerformingAction() {
        let element = AXUIElementCreateApplication(4242)
        let currentFrontPID = OSAllocatedUnfairLock<pid_t?>(initialState: 4242)
        let isEnabled = OSAllocatedUnfairLock(initialState: true)
        let pressCalls = OSAllocatedUnfairLock(initialState: 0)
        let switchFrontDuringEnabledCheck = OSAllocatedUnfairLock(initialState: false)

        let hooks = SystemAXMenuNode.PressHooks(
            frontmostPID: { currentFrontPID.withLock { $0 } },
            elementPID: { el in
                var pid: pid_t = 0
                return AXUIElementGetPid(el, &pid) == .success ? pid : nil
            },
            setTimeout: { _, timeout in timeout > 0 },
            isElementEnabled: { _ in
                if switchFrontDuringEnabledCheck.withLock({ $0 }) {
                    currentFrontPID.withLock { $0 = 9999 }
                }
                return isEnabled.withLock { $0 }
            },
            performPress: { _ in
                pressCalls.withLock { $0 += 1 }
                return true
            }
        )
        let node = SystemAXMenuNode(element: element, capturedPID: 4242, hooks: hooks)

        XCTAssertTrue(node.press(timeout: 0.5))
        XCTAssertEqual(pressCalls.withLock { $0 }, 1)

        // Disabled menu item must never receive AXPress.
        isEnabled.withLock { $0 = false }
        XCTAssertFalse(node.press(timeout: 0.5))
        XCTAssertEqual(pressCalls.withLock { $0 }, 1)

        // Frontmost app changing before press must block AXPress.
        isEnabled.withLock { $0 = true }
        currentFrontPID.withLock { $0 = 7777 }
        XCTAssertFalse(node.press(timeout: 0.5))
        XCTAssertEqual(pressCalls.withLock { $0 }, 1)

        // Frontmost app changing while reading kAXEnabledAttribute must also block AXPress.
        currentFrontPID.withLock { $0 = 4242 }
        switchFrontDuringEnabledCheck.withLock { $0 = true }
        XCTAssertFalse(node.press(timeout: 0.5))
        XCTAssertEqual(pressCalls.withLock { $0 }, 1)
    }

    // MARK: - Search Index

    func testEmptyQueryGroupsByTopLevelMenuInMenuBarOrder() {
        let snapshot = LauncherMenuBarSnapshot.preview(
            frontApp: sampleApp,
            items: [
                LauncherMenuBarItem(id: "menu.0", title: "New", path: ["File"], shortcutHint: "⌘N"),
                LauncherMenuBarItem(id: "menu.1", title: "PDF…", path: ["File", "Export As"], shortcutHint: "⇧⌘P"),
                LauncherMenuBarItem(id: "menu.2", title: "Copy", path: ["Edit"], shortcutHint: "⌘C"),
                LauncherMenuBarItem(id: "menu.3", title: "Zoom In", path: ["View"], shortcutHint: "⌘+"),
            ]
        )
        let index = LauncherMenuBarSearchIndex(snapshot: snapshot)

        let groups = index.emptyQueryGroups()

        XCTAssertEqual(groups.map(\.sectionTitle), ["File", "Edit", "View"])
        XCTAssertEqual(groups[0].items.map(\.title), ["New", "PDF…"])
        XCTAssertEqual(groups[1].items.map(\.title), ["Copy"])
        XCTAssertEqual(groups[2].items.map(\.title), ["Zoom In"])
    }

    func testLeafTitleMatchRanksAboveBreadcrumbOnlyMatchAndHighlightsTitle() {
        let snapshot = LauncherMenuBarSnapshot.preview(
            frontApp: sampleApp,
            items: [
                LauncherMenuBarItem(id: "menu.0", title: "PDF…", path: ["File", "Export As"], shortcutHint: nil),
                LauncherMenuBarItem(id: "menu.1", title: "Export…", path: ["File"], shortcutHint: "⇧⌘E"),
            ]
        )
        let index = LauncherMenuBarSearchIndex(snapshot: snapshot)

        let matches = index.search(query: "export")

        XCTAssertEqual(matches.map(\.item.id), ["menu.1", "menu.0"])
        XCTAssertEqual(matches[0].titleMatchedUTF16Ranges, [NSRange(location: 0, length: 6)])
        XCTAssertEqual(matches[1].titleMatchedUTF16Ranges, [])
        XCTAssertGreaterThan(matches[0].score, matches[1].score)
    }

    func testMultiWordBreadcrumbQueryMatchesNestedItem() {
        let snapshot = LauncherMenuBarSnapshot.preview(
            frontApp: sampleApp,
            items: [
                LauncherMenuBarItem(id: "menu.0", title: "Open…", path: ["File"], shortcutHint: "⌘O"),
                LauncherMenuBarItem(id: "menu.1", title: "PDF…", path: ["File", "Export As"], shortcutHint: "⇧⌘P"),
                LauncherMenuBarItem(id: "menu.2", title: "PNG…", path: ["File", "Export As"], shortcutHint: nil),
            ]
        )
        let index = LauncherMenuBarSearchIndex(snapshot: snapshot)

        let matches = index.search(query: "export pdf")

        XCTAssertEqual(matches.map(\.item.id), ["menu.1"])
        XCTAssertEqual(matches[0].titleMatchedUTF16Ranges, [NSRange(location: 0, length: 3)])
    }

    func testOutOfOrderMultiWordQueryMatchesNestedItemAndHighlightsTitle() {
        let snapshot = LauncherMenuBarSnapshot.preview(
            frontApp: sampleApp,
            items: [
                LauncherMenuBarItem(id: "menu.0", title: "Open…", path: ["File"], shortcutHint: "⌘O"),
                LauncherMenuBarItem(id: "menu.1", title: "PDF…", path: ["File", "Export As"], shortcutHint: "⇧⌘P"),
                LauncherMenuBarItem(id: "menu.2", title: "PNG…", path: ["File", "Export As"], shortcutHint: nil),
            ]
        )
        let index = LauncherMenuBarSearchIndex(snapshot: snapshot)

        let matches = index.search(query: "pdf export")

        XCTAssertEqual(matches.map(\.item.id), ["menu.1"])
        XCTAssertEqual(matches[0].titleMatchedUTF16Ranges, [NSRange(location: 0, length: 3)])
    }

    func testFinnishDiacriticFoldingMatchesBidirectionally() {
        let snapshot = LauncherMenuBarSnapshot.preview(
            frontApp: sampleApp,
            items: [
                LauncherMenuBarItem(id: "menu.0", title: "Näytä sivupalkki", path: ["Näytä"], shortcutHint: nil),
                LauncherMenuBarItem(id: "menu.1", title: "Nayta tyokalurivi", path: ["View"], shortcutHint: nil),
            ]
        )
        let index = LauncherMenuBarSearchIndex(snapshot: snapshot)

        let asciiQuery = index.search(query: "nayta")
        XCTAssertEqual(asciiQuery.map(\.item.id), ["menu.0", "menu.1"])
        XCTAssertEqual(asciiQuery[0].titleMatchedUTF16Ranges, [NSRange(location: 0, length: 5)])
        XCTAssertEqual((asciiQuery[0].item.title as NSString).substring(with: asciiQuery[0].titleMatchedUTF16Ranges[0]), "Näytä")

        let accentedQuery = index.search(query: "näytä")
        XCTAssertEqual(accentedQuery.map(\.item.id), ["menu.0", "menu.1"])
    }
}
