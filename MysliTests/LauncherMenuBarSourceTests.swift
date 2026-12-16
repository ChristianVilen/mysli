import Carbon.HIToolbox
import os
import XCTest
@testable import Mysli

final class LauncherMenuBarSourceTests: XCTestCase {
    private let sampleApp = LauncherFrontApp(
        pid: 4242,
        localizedName: "Preview",
        bundleIdentifier: "com.apple.Preview",
        iconPath: "/System/Applications/Preview.app"
    )

    // MARK: - Fake AX Seam

    private final class FakeAXNode: LauncherAXMenuNode {
        private struct State {
            var readCount = 0
            var pressCount = 0
            var lastPressTimeout: Float?
        }

        private let attributes: LauncherAXMenuAttributes?
        private let pressResult: Bool
        private let onRead: (@Sendable () -> Void)?
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(
            role: String?,
            title: String? = nil,
            isEnabled: Bool = true,
            children: [FakeAXNode] = [],
            commandChar: String? = nil,
            commandModifiers: Int? = nil,
            commandVirtualKey: Int? = nil,
            commandGlyph: Int? = nil,
            pressResult: Bool = true,
            onRead: (@Sendable () -> Void)? = nil
        ) {
            self.attributes = LauncherAXMenuAttributes(
                role: role,
                title: title,
                isEnabled: isEnabled,
                children: children,
                commandChar: commandChar,
                commandModifiers: commandModifiers,
                commandVirtualKey: commandVirtualKey,
                commandGlyph: commandGlyph
            )
            self.pressResult = pressResult
            self.onRead = onRead
        }

        var readCount: Int { state.withLock(\.readCount) }
        var pressCount: Int { state.withLock(\.pressCount) }
        var lastPressTimeout: Float? { state.withLock(\.lastPressTimeout) }

        func readAttributes(timeout: Float) -> LauncherAXMenuAttributes? {
            state.withLock { $0.readCount += 1 }
            onRead?()
            return attributes
        }

        func press(timeout: Float) -> Bool {
            state.withLock {
                $0.pressCount += 1
                $0.lastPressTimeout = timeout
            }
            return pressResult
        }
    }

    private final class FakeAccessibility: LauncherMenuBarAccessibility {
        let isTrusted: Bool
        private let root: FakeAXNode?
        private let rootRequestCountLock = OSAllocatedUnfairLock(initialState: 0)

        init(isTrusted: Bool, root: FakeAXNode?) {
            self.isTrusted = isTrusted
            self.root = root
        }

        var rootRequestCount: Int { rootRequestCountLock.withLock { $0 } }

        func menuBarRoot(for pid: pid_t, timeout: Float) -> (any LauncherAXMenuNode)? {
            rootRequestCountLock.withLock { $0 += 1 }
            return root
        }
    }

    // MARK: - Trust & Unavailability

    func testUntrustedReturnsAccessibilityDeniedWithoutTouchingMenuBar() async {
        let root = FakeAXNode(role: "AXMenuBar")
        let ax = FakeAccessibility(isTrusted: false, root: root)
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
        let ax = FakeAccessibility(isTrusted: true, root: nil)
        let source = LauncherMenuBarSource(accessibility: ax)

        let result = await source.loadMenuBar(for: sampleApp)

        guard case .unavailable = result else {
            return XCTFail("Expected .unavailable, got \(result)")
        }
        XCTAssertEqual(ax.rootRequestCount, 1)
    }

    // MARK: - Tree Flattening & Filtering

    func testFlattensNestedMenusSkipsAppleSeparatorsAndDisabledSubtrees() async {
        let hiddenDisabledChild = FakeAXNode(role: "AXMenuItem", title: "Never Reach Me", isEnabled: true)
        let disabledSubmenuMenu = FakeAXNode(role: "AXMenu", isEnabled: true, children: [hiddenDisabledChild])
        let disabledSubmenuItem = FakeAXNode(
            role: "AXMenuItem",
            title: "Disabled Submenu",
            isEnabled: false,
            children: [disabledSubmenuMenu]
        )

        let pdfLeaf = FakeAXNode(
            role: "AXMenuItem",
            title: "PDF…",
            isEnabled: true,
            commandChar: "p",
            commandModifiers: 1
        )
        let exportSubmenu = FakeAXNode(role: "AXMenu", isEnabled: true, children: [pdfLeaf])
        let exportParent = FakeAXNode(role: "AXMenuItem", title: "Export As", isEnabled: true, children: [exportSubmenu])
        let separator = FakeAXNode(role: "AXMenuItem", title: "", isEnabled: true)
        let disabledLeaf = FakeAXNode(role: "AXMenuItem", title: "Revert", isEnabled: false)
        let saveLeaf = FakeAXNode(
            role: "AXMenuItem",
            title: "Save",
            isEnabled: true,
            commandChar: "S",
            commandModifiers: 0
        )

        let fileMenu = FakeAXNode(
            role: "AXMenu",
            isEnabled: true,
            children: [saveLeaf, separator, disabledLeaf, disabledSubmenuItem, exportParent]
        )
        let fileTop = FakeAXNode(role: "AXMenuBarItem", title: "File", isEnabled: true, children: [fileMenu])

        let appleItem = FakeAXNode(role: "AXMenuItem", title: "About This Mac", isEnabled: true)
        let appleMenu = FakeAXNode(role: "AXMenu", isEnabled: true, children: [appleItem])
        let appleTop = FakeAXNode(role: "AXMenuBarItem", title: "Apple", isEnabled: true, children: [appleMenu])

        let copyLeaf = FakeAXNode(role: "AXMenuItem", title: "Copy", isEnabled: true, commandChar: "c", commandModifiers: 0)
        let editMenu = FakeAXNode(role: "AXMenu", isEnabled: true, children: [copyLeaf])
        let editTop = FakeAXNode(role: "AXMenuBarItem", title: "Edit", isEnabled: true, children: [editMenu])

        let root = FakeAXNode(role: "AXMenuBar", isEnabled: true, children: [appleTop, fileTop, editTop])
        let source = LauncherMenuBarSource(accessibility: FakeAccessibility(isTrusted: true, root: root))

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
        XCTAssertEqual(appleItem.readCount, 0, "Apple menu must not be walked")
        XCTAssertEqual(disabledSubmenuMenu.readCount, 0, "Must not descend into disabled submenus")
        XCTAssertEqual(hiddenDisabledChild.readCount, 0, "Must not visit children of disabled submenus")
    }

    func testSkipsEmptyTitleAppleMenuAtIndexZero() async {
        let appleChild = FakeAXNode(role: "AXMenuItem", title: "Sleep", isEnabled: true)
        let appleTop = FakeAXNode(
            role: "AXMenuBarItem",
            title: "",
            isEnabled: true,
            children: [FakeAXNode(role: "AXMenu", children: [appleChild])]
        )
        let openLeaf = FakeAXNode(role: "AXMenuItem", title: "Open…", isEnabled: true)
        let fileTop = FakeAXNode(
            role: "AXMenuBarItem",
            title: "File",
            isEnabled: true,
            children: [FakeAXNode(role: "AXMenu", children: [openLeaf])]
        )
        let root = FakeAXNode(role: "AXMenuBar", children: [appleTop, fileTop])
        let source = LauncherMenuBarSource(accessibility: FakeAccessibility(isTrusted: true, root: root))

        let result = await source.loadMenuBar(for: sampleApp)

        guard case .loaded(let snapshot) = result else {
            return XCTFail("Expected .loaded snapshot")
        }
        XCTAssertEqual(snapshot.items.map(\.title), ["Open…"])
        XCTAssertEqual(appleChild.readCount, 0)
    }

    // MARK: - Limits & Budget

    func testEnforcesMaxDepthAndContinuesSiblingMenus() async {
        let depth3Leaf = FakeAXNode(role: "AXMenuItem", title: "Too Deep")
        let depth2Submenu = FakeAXNode(role: "AXMenu", children: [depth3Leaf])
        let depth2Item = FakeAXNode(role: "AXMenuItem", title: "Level 2", children: [depth2Submenu])
        let depth1Submenu = FakeAXNode(role: "AXMenu", children: [depth2Item])
        let depth1Item = FakeAXNode(role: "AXMenuItem", title: "Level 1", children: [depth1Submenu])
        let fileTop = FakeAXNode(
            role: "AXMenuBarItem",
            title: "File",
            children: [FakeAXNode(role: "AXMenu", children: [depth1Item])]
        )
        let editLeaf = FakeAXNode(role: "AXMenuItem", title: "Paste")
        let editTop = FakeAXNode(
            role: "AXMenuBarItem",
            title: "Edit",
            children: [FakeAXNode(role: "AXMenu", children: [editLeaf])]
        )
        let root = FakeAXNode(role: "AXMenuBar", children: [fileTop, editTop])
        let source = LauncherMenuBarSource(
            accessibility: FakeAccessibility(isTrusted: true, root: root),
            maxDepth: 2
        )

        let result = await source.loadMenuBar(for: sampleApp)

        guard case .loaded(let snapshot) = result else {
            return XCTFail("Expected .loaded snapshot")
        }
        XCTAssertTrue(snapshot.truncated)
        XCTAssertEqual(snapshot.items.map(\.title), ["Paste"])
        XCTAssertEqual(depth3Leaf.readCount, 0)
    }

    func testEnforcesMaxVisitedNodes() async {
        let leaves = (0..<10).map { FakeAXNode(role: "AXMenuItem", title: "Item \($0)") }
        let fileTop = FakeAXNode(
            role: "AXMenuBarItem",
            title: "File",
            children: [FakeAXNode(role: "AXMenu", children: leaves)]
        )
        let root = FakeAXNode(role: "AXMenuBar", children: [fileTop])
        // Visits: root (1), fileTop (2), AXMenu (3), leaves[0] (4), leaves[1] (5) -> stops before leaves[2].
        let source = LauncherMenuBarSource(
            accessibility: FakeAccessibility(isTrusted: true, root: root),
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

    func testEnforcesMaxCollectedItems() async {
        let leaves = (0..<6).map { FakeAXNode(role: "AXMenuItem", title: "Action \($0)") }
        let fileTop = FakeAXNode(
            role: "AXMenuBarItem",
            title: "File",
            children: [FakeAXNode(role: "AXMenu", children: leaves)]
        )
        let root = FakeAXNode(role: "AXMenuBar", children: [fileTop])
        let source = LauncherMenuBarSource(
            accessibility: FakeAccessibility(isTrusted: true, root: root),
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
            FakeAXNode(role: "AXMenuItem", title: "Slow \($0)", onRead: advance)
        }
        let fileTop = FakeAXNode(
            role: "AXMenuBarItem",
            title: "File",
            children: [FakeAXNode(role: "AXMenu", children: leaves)]
        )
        let root = FakeAXNode(role: "AXMenuBar", children: [fileTop])
        let source = LauncherMenuBarSource(
            accessibility: FakeAccessibility(isTrusted: true, root: root),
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
        let saveLeaf = FakeAXNode(role: "AXMenuItem", title: "Save")
        let printLeaf = FakeAXNode(role: "AXMenuItem", title: "Print…")
        let fileTop = FakeAXNode(
            role: "AXMenuBarItem",
            title: "File",
            children: [FakeAXNode(role: "AXMenu", children: [saveLeaf, printLeaf])]
        )
        let root = FakeAXNode(role: "AXMenuBar", children: [fileTop])
        let source = LauncherMenuBarSource(
            accessibility: FakeAccessibility(isTrusted: true, root: root),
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
