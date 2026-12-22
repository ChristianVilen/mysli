import os
import XCTest
@testable import Mysli

@MainActor
final class LauncherControllerMenuTests: XCTestCase {
    private var tempDir: URL!
    private var clock: OSAllocatedUnfairLock<Date>!
    private var currentTime: Date {
        get { clock.withLock { $0 } }
        set { clock.withLock { $0 = newValue } }
    }
    private var discoverer: FakeAppDiscoverer!
    private var appIndex: LauncherAppIndex!
    private var runningApps: FakeRunningAppController!
    private var frecencyStore: LauncherFrecencyStore!
    private var mysliState: LauncherMysliState!
    private var frontApp: LauncherFrontApp?
    private var copiedTexts: [String] = []
    private var runActions: [LauncherMysliActionID] = []
    private var panelCloseCount = 0

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LauncherControllerMenuTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_765_800_000))

        discoverer = FakeAppDiscoverer()
        appIndex = LauncherAppIndex(
            discoverer: discoverer,
            excludedBundleIDs: [],
            canonicalURL: { $0 },
            runWork: LauncherAppIndex.runSynchronously
        )
        runningApps = FakeRunningAppController()
        let clockBox = clock!
        frecencyStore = LauncherFrecencyStore(
            fileURL: tempDir.appendingPathComponent("launcher-history.json"),
            now: { clockBox.withLock { $0 } }
        )
        mysliState = LauncherMysliState(enabledTools: Set(MysliTool.allCases))
        frontApp = LauncherMenuFixtures.xcodeApp
        copiedTexts = []
        runActions = []
        panelCloseCount = 0
    }

    override func tearDown() {
        frecencyStore?.flush()
        appIndex?.stop()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    private func makeController(
        accessibility: FakeMenuBarAccessibility
    ) -> LauncherController {
        discoverer.fallbackRecords = [
            LauncherAppRecord(url: URL(fileURLWithPath: "/Applications/Safari.app"), bundleID: "com.apple.Safari", displayName: "Safari"),
            LauncherAppRecord(url: URL(fileURLWithPath: "/Applications/Xcode.app"), bundleID: "com.apple.dt.Xcode", displayName: "Xcode"),
        ]
        appIndex.refreshFromFallback()

        let clockBox = clock!
        let controller = LauncherController(
            appIndex: appIndex,
            runningApps: runningApps,
            mysliState: { [unowned self] in self.mysliState },
            appName: "Mysli",
            meetingsFolder: { [unowned self] in self.tempDir },
            refreshMeetings: { _, done in done([]) },
            calculator: LauncherCalculator(
                now: { clockBox.withLock { $0 } },
                localTimeZone: TimeZone(identifier: "Europe/Helsinki")!
            ),
            frecencyStore: frecencyStore,
            now: { clockBox.withLock { $0 } },
            actions: LauncherActionExecutor(
                openApp: { _, _ in },
                openURL: { _ in },
                revealInFinder: { _ in },
                copyToPasteboard: { [unowned self] in self.copiedTexts.append($0) },
                runMysliAction: { [unowned self] in self.runActions.append($0) },
                openMeeting: { _ in }
            ),
            emojiIndex: LauncherEmojiIndex(entries: LauncherEmojiFixtures.sampleEntries()),
            emojiInserter: .inert(canInsert: true),
            frontmostApp: { [unowned self] in self.frontApp },
            menuBarSource: LauncherMenuBarSource(accessibility: accessibility)
        )
        controller.onPanelShouldClose = { [unowned self] in self.panelCloseCount += 1 }
        return controller
    }

    private func waitForMenuLoad(on controller: LauncherController) async {
        guard controller.isMenuLoading else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let previous = controller.onStateChanged
            var resumed = false
            controller.onStateChanged = { [weak controller] in
                previous?()
                guard !resumed, let controller, !controller.isMenuLoading else { return }
                resumed = true
                controller.onStateChanged = previous
                continuation.resume()
            }
            if !controller.isMenuLoading, !resumed {
                resumed = true
                controller.onStateChanged = previous
                continuation.resume()
            }
        }
    }

    // MARK: - Privacy & On-Demand AX

    func testOpeningInAllCapturesFrontAppWithoutTouchingAccessibility() {
        let tree = LauncherMenuFixtures.makeSampleTree()
        let ax = FakeMenuBarAccessibility(isTrusted: true, root: tree.root)
        let controller = makeController(accessibility: ax)

        controller.prepareForPresentation(initialMode: .all)

        XCTAssertEqual(controller.capturedFrontApp, LauncherMenuFixtures.xcodeApp)
        XCTAssertEqual(ax.trustCheckCount, 0, "Root mode must never touch Accessibility")
        XCTAssertEqual(ax.rootRequestCount, 0)
        XCTAssertEqual(tree.root.readCount, 0)

        controller.setQuery("saf")
        controller.setMode(.emoji, query: "fire")
        XCTAssertEqual(controller.mode, .emoji)
        XCTAssertEqual(ax.trustCheckCount, 0, "Emoji mode must never touch menu bar Accessibility")
        XCTAssertEqual(ax.rootRequestCount, 0)
    }

    // MARK: - Entry Triggers & Mode Cycling

    func testEnteringMenuViaTabCycleAndRootModeEntry() async {
        let tree = LauncherMenuFixtures.makeSampleTree()
        let ax = FakeMenuBarAccessibility(isTrusted: true, root: tree.root)
        let controller = makeController(accessibility: ax)

        controller.prepareForPresentation(initialMode: .all)

        // Tab cycles All -> Files -> Menu -> Emoji -> All, Shift+Tab reverses.
        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .files)
        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .menu)
        XCTAssertEqual(controller.query, "")
        await waitForMenuLoad(on: controller)
        let sectionHeaders = controller.rows.compactMap { row -> String? in
            if case .sectionHeader(let title) = row { return title }
            return nil
        }
        XCTAssertEqual(sectionHeaders, ["File", "Product", "Editor"])

        // Switching away to All and back to Menu in the same session reuses the snapshot without re-walking.
        controller.setMode(.all)
        controller.setMode(.menu, query: "export")
        XCTAssertEqual(controller.mode, .menu)
        XCTAssertEqual(controller.query, "export")
        XCTAssertEqual(ax.rootRequestCount, 1, "Same-session return to Menu must reuse loaded snapshot")
        XCTAssertEqual(controller.selectedItem?.title, "Export…")

        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .emoji)
        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .all)
        controller.cycleMode(forward: false)
        XCTAssertEqual(controller.mode, .emoji)
        controller.cycleMode(forward: false)
        XCTAssertEqual(controller.mode, .menu)
        controller.cycleMode(forward: false)
        XCTAssertEqual(controller.mode, .files)
        controller.cycleMode(forward: false)
        XCTAssertEqual(controller.mode, .all)
        XCTAssertEqual(controller.query, "export")

        // Picking "Search Menu Items" from root enters Menu without dismissing and clears the mode query.
        controller.setQuery("")
        XCTAssertTrue(controller.visibleItems.contains { $0.id == LauncherItem.menuModeEntry.id })
        controller.setQuery("search menu")
        XCTAssertEqual(controller.selectedItem?.id, LauncherItem.menuModeEntry.id)
        controller.enterPressed()
        XCTAssertEqual(controller.mode, .menu)
        XCTAssertEqual(controller.query, "")
        XCTAssertEqual(panelCloseCount, 0)
    }

    // MARK: - Async Walk & In-Flight Typing

    func testTypingWhileAsyncMenuWalkIsInFlightPreservesQueryAndRanksOnArrival() async {
        struct GateState {
            var entered = false
            var onEnter: (@Sendable () -> Void)?
        }

        let tree = LauncherMenuFixtures.makeSampleTree()
        let gate = OSAllocatedUnfairLock(initialState: GateState())
        let releaseWalk = DispatchSemaphore(value: 0)
        defer { releaseWalk.signal() }

        let ax = FakeMenuBarAccessibility(isTrusted: true) { _, _ in
            let onEnter = gate.withLock { state -> (@Sendable () -> Void)? in
                state.entered = true
                let cb = state.onEnter
                state.onEnter = nil
                return cb
            }
            onEnter?()
            releaseWalk.wait()
            return tree.root
        }
        let controller = makeController(accessibility: ax)

        controller.prepareForPresentation(initialMode: .menu)
        XCTAssertTrue(controller.isMenuLoading)
        XCTAssertEqual(controller.emptyStateMessage, "Reading Xcode menus…")
        XCTAssertTrue(controller.rows.isEmpty)

        // Yield until the @concurrent walk has entered rootProvider, then type while it is in flight.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyEntered = gate.withLock { state -> Bool in
                if state.entered { return true }
                state.onEnter = { continuation.resume() }
                return false
            }
            if alreadyEntered {
                continuation.resume()
            }
        }

        controller.setQuery("export")
        XCTAssertEqual(controller.query, "export")
        XCTAssertTrue(controller.isMenuLoading)

        releaseWalk.signal()
        await waitForMenuLoad(on: controller)

        XCTAssertFalse(controller.isMenuLoading)
        XCTAssertEqual(controller.query, "export")
        XCTAssertEqual(controller.rows.first, .sectionHeader("Xcode Menus"))
        XCTAssertEqual(controller.visibleItems.map(\.title), ["Export…", "PDF…"])
        XCTAssertEqual(controller.selectedItem?.title, "Export…")
        XCTAssertFalse(controller.selectedMatchedItem?.matchedUTF16Ranges.isEmpty ?? true)
        XCTAssertEqual(controller.visibleItems[1].subtitle, "File → Export As")
        XCTAssertEqual(controller.visibleItems[1].shortcutHint, "⇧⌘P")
    }

    // MARK: - AXPress Execution, Snapshot Discard & Frecency Exclusion

    func testReturnDismissesClearsSnapshotExecutesAXPressAndNeverWritesFrecency() async {
        let pressBox = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let tree = LauncherMenuFixtures.makeSampleTree(
            onPressPDF: {
                pressBox.withLock { $0 }?()
            }
        )
        let ax = FakeMenuBarAccessibility(isTrusted: true, root: tree.root)
        let controller = makeController(accessibility: ax)

        controller.prepareForPresentation(initialMode: .menu)
        await waitForMenuLoad(on: controller)

        controller.setQuery("export pdf")
        XCTAssertEqual(controller.selectedItem?.title, "PDF…")
        let pickedID = try! XCTUnwrap(controller.selectedItem?.id)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            pressBox.withLock { $0 = { continuation.resume() } }
            controller.enterPressed()
        }

        XCTAssertEqual(panelCloseCount, 1)
        XCTAssertFalse(controller.isPresented)
        XCTAssertNil(controller.capturedFrontApp, "noteDismissed must clear capturedFrontApp")
        XCTAssertEqual(tree.pdfLeaf.pressCount, 1)
        XCTAssertEqual(tree.exportLeaf.pressCount, 0)
        XCTAssertEqual(tree.buildLeaf.pressCount, 0)
        XCTAssertEqual(frecencyStore.frecencyBoost(for: pickedID, query: "export pdf"), 0)
        XCTAssertEqual(frecencyStore.frecencyBoost(for: pickedID, query: ""), 0)

        // Reopening in Menu triggers a fresh walk because noteDismissed() discarded the old snapshot.
        controller.prepareForPresentation(initialMode: .menu)
        await waitForMenuLoad(on: controller)
        XCTAssertEqual(ax.rootRequestCount, 2)
    }

    // MARK: - Command+K & Command+Return

    func testCommandKActionMenuAndCommandReturnCopyMenuPath() async {
        let tree = LauncherMenuFixtures.makeSampleTree()
        let ax = FakeMenuBarAccessibility(isTrusted: true, root: tree.root)
        let controller = makeController(accessibility: ax)

        controller.prepareForPresentation(initialMode: .menu)
        await waitForMenuLoad(on: controller)
        controller.setQuery("export pdf")

        controller.toggleActionMenu()
        XCTAssertTrue(controller.isActionMenuOpen)
        XCTAssertEqual(controller.actionMenuItems.map(\.title), ["Run PDF…", "Copy Menu Path"])
        XCTAssertEqual(controller.actionMenuItems.map(\.shortcutHint), ["↵", "⌘↵"])

        controller.escapePressed()
        XCTAssertFalse(controller.isActionMenuOpen)
        XCTAssertEqual(panelCloseCount, 0)

        controller.runPrimarySecondaryAction()
        XCTAssertEqual(copiedTexts, ["File → Export As → PDF…"])
        XCTAssertEqual(panelCloseCount, 1)
        XCTAssertEqual(tree.pdfLeaf.pressCount, 0)
    }

    // MARK: - Accessibility Denied Inline Row

    func testMissingAccessibilityShowsInlineRowAndOpensPermissionsWithoutPrompting() throws {
        let tree = LauncherMenuFixtures.makeSampleTree()
        let ax = FakeMenuBarAccessibility(isTrusted: false, root: tree.root)
        let controller = makeController(accessibility: ax)

        controller.prepareForPresentation(initialMode: .menu)

        XCTAssertFalse(controller.isMenuLoading)
        XCTAssertEqual(ax.rootRequestCount, 0)
        XCTAssertEqual(tree.root.readCount, 0)
        XCTAssertEqual(controller.rows.first, .sectionHeader("\(MysliPermission.accessibility.title) Required"))
        let grantItem = try XCTUnwrap(controller.selectedItem)
        XCTAssertEqual(grantItem.title, "Grant \(MysliPermission.accessibility.title) for Menu Search")
        XCTAssertEqual(grantItem.subtitle, "Open Mysli Permissions to search Xcode menus")
        XCTAssertEqual(grantItem.primaryAction, .runMysliAction(.openPermissions))
        XCTAssertFalse(grantItem.recordsFrecency)

        controller.toggleActionMenu()
        XCTAssertEqual(controller.actionMenuItems.first?.title, "Open Permissions")
        controller.escapePressed()

        controller.enterPressed()

        XCTAssertEqual(runActions, [.openPermissions])
        XCTAssertEqual(panelCloseCount, 1)
        XCTAssertEqual(ax.rootRequestCount, 0)
        XCTAssertEqual(frecencyStore.frecencyBoost(for: grantItem.id, query: ""), 0)
    }

    func testMissingAccessibilityWithNoFrontAppStillShowsPermissionsCTA() {
        frontApp = nil
        let tree = LauncherMenuFixtures.makeSampleTree()
        let ax = FakeMenuBarAccessibility(isTrusted: false, root: tree.root)
        let controller = makeController(accessibility: ax)

        controller.prepareForPresentation(initialMode: .menu)

        XCTAssertFalse(controller.isMenuLoading)
        XCTAssertEqual(ax.rootRequestCount, 0)
        XCTAssertEqual(controller.rows.first, .sectionHeader("\(MysliPermission.accessibility.title) Required"))
        XCTAssertEqual(controller.selectedItem?.title, "Grant \(MysliPermission.accessibility.title) for Menu Search")
        XCTAssertEqual(controller.selectedItem?.subtitle, "Open Mysli Permissions to search the frontmost app menus")

        controller.enterPressed()

        XCTAssertEqual(runActions, [.openPermissions])
        XCTAssertEqual(panelCloseCount, 1)
    }

    func testSwitchingToDirectMenuModeWhileVisibleSkipsStaleQueryAndReusesSnapshot() async {
        let tree = LauncherMenuFixtures.makeSampleTree()
        let ax = FakeMenuBarAccessibility(isTrusted: true, root: tree.root)
        let controller = makeController(accessibility: ax)

        // Dismiss a menu session with a typed query so 10-second query memory is primed for .menu.
        controller.prepareForPresentation(initialMode: .menu)
        await waitForMenuLoad(on: controller)
        controller.setQuery("stale")
        controller.noteDismissed()

        // Reopen in All within the 10-second window, load Menu once, return to All, then invoke
        // the direct Menu shortcut (switchToDirectMode) while already visible.
        currentTime = currentTime.addingTimeInterval(3)
        controller.prepareForPresentation(initialMode: .all)
        controller.setMode(.menu)
        await waitForMenuLoad(on: controller)
        XCTAssertEqual(ax.rootRequestCount, 2)
        controller.setMode(.all, query: "saf")

        controller.switchToDirectMode(.menu)

        XCTAssertEqual(controller.mode, .menu)
        XCTAssertEqual(controller.query, "", "Direct switch while visible must not resurrect stale dismissed query")
        XCTAssertEqual(controller.capturedFrontApp, LauncherMenuFixtures.xcodeApp)
        XCTAssertTrue(controller.shouldSelectAllOnPresent)
        XCTAssertEqual(ax.rootRequestCount, 2, "Must reuse already-loaded menu snapshot without re-walking")

        // Escape dismisses directly because presentationMode was updated to .menu.
        controller.escapePressed()
        XCTAssertEqual(panelCloseCount, 1)
    }

    // MARK: - Backspace & Escape Hierarchy

    func testBackspaceAndEscapeHierarchyInMenuMode() async {
        let tree = LauncherMenuFixtures.makeSampleTree()
        let ax = FakeMenuBarAccessibility(isTrusted: true, root: tree.root)
        let controller = makeController(accessibility: ax)

        // Entered from All: Backspace on empty pops to All; Escape closes action menu -> All -> dismiss.
        controller.prepareForPresentation(initialMode: .all)
        controller.setMode(.menu, query: "build")
        await waitForMenuLoad(on: controller)
        XCTAssertEqual(controller.mode, .menu)
        XCTAssertFalse(controller.handleBackspaceOnEmptyQuery())

        controller.setQuery("")
        XCTAssertTrue(controller.handleBackspaceOnEmptyQuery())
        XCTAssertEqual(controller.mode, .all)

        controller.setMode(.menu)
        controller.toggleActionMenu()
        XCTAssertTrue(controller.isActionMenuOpen)

        controller.escapePressed()
        XCTAssertFalse(controller.isActionMenuOpen)
        XCTAssertEqual(controller.mode, .menu)
        XCTAssertEqual(panelCloseCount, 0)

        controller.escapePressed()
        XCTAssertEqual(controller.mode, .all)
        XCTAssertEqual(panelCloseCount, 0)

        controller.escapePressed()
        XCTAssertEqual(panelCloseCount, 1)

        // Opened directly via initialMode: .menu -> Escape dismisses directly (after closing action menu).
        controller.prepareForPresentation(initialMode: .menu)
        await waitForMenuLoad(on: controller)
        controller.toggleActionMenu()
        XCTAssertTrue(controller.isActionMenuOpen)

        controller.escapePressed()
        XCTAssertFalse(controller.isActionMenuOpen)
        XCTAssertEqual(panelCloseCount, 1)

        controller.escapePressed()
        XCTAssertEqual(panelCloseCount, 2)
    }

    // MARK: - Status Messages & Per-Mode Query Memory

    func testUnavailableStatusMessagesAndMenuQueryMemory() async {
        let tree = LauncherMenuFixtures.makeSampleTree()
        let ax = FakeMenuBarAccessibility(isTrusted: true, root: tree.root)
        let controller = makeController(accessibility: ax)

        frontApp = nil
        controller.prepareForPresentation(initialMode: .menu)
        XCTAssertEqual(controller.emptyStateMessage, "No menu items found")
        XCTAssertTrue(controller.rows.isEmpty)

        frontApp = LauncherMenuFixtures.xcodeApp
        let unavailableAX = FakeMenuBarAccessibility(isTrusted: true, root: nil)
        let unavailableController = makeController(accessibility: unavailableAX)
        unavailableController.prepareForPresentation(initialMode: .menu)
        await waitForMenuLoad(on: unavailableController)
        XCTAssertEqual(unavailableController.emptyStateMessage, "No menu items found for Xcode")

        // Loaded snapshot: 0 hits shows "No matching menu items", and 10 s memory restores menu query.
        controller.prepareForPresentation(initialMode: .menu)
        await waitForMenuLoad(on: controller)
        controller.setQuery("zzzzz")
        XCTAssertTrue(controller.rows.isEmpty)
        XCTAssertEqual(controller.emptyStateMessage, "No matching menu items")
        controller.noteDismissed()

        currentTime = currentTime.addingTimeInterval(4)
        controller.prepareForPresentation(initialMode: .menu)
        XCTAssertEqual(controller.query, "zzzzz")
        XCTAssertTrue(controller.shouldSelectAllOnPresent)

        // Executing an action clears query memory.
        await waitForMenuLoad(on: controller)
        controller.setQuery("pdf")
        controller.runPrimarySecondaryAction()
        currentTime = currentTime.addingTimeInterval(2)
        controller.prepareForPresentation(initialMode: .menu)
        XCTAssertEqual(controller.query, "")
    }
}
