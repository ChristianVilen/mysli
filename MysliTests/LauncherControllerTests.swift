import os
import XCTest
@testable import Mysli

@MainActor
final class LauncherControllerTests: XCTestCase {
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
    private var meetings: [LauncherItem]!

    private var openedApps: [(URL, String?)] = []
    private var openedURLs: [URL] = []
    private var revealedURLs: [URL] = []
    private var copiedTexts: [String] = []
    private var runActions: [LauncherMysliActionID] = []
    private var openedMeetings: [URL] = []
    private var panelCloseCount = 0

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LauncherControllerTests-\(UUID().uuidString)", isDirectory: true)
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
        mysliState = LauncherMysliState(
            enabledTools: Set(MysliTool.allCases),
            meetingState: .idle,
            keepAwakeActive: false,
            hasLastDictation: true
        )
        meetings = [
            LauncherItem(
                id: "/tmp/meetings/2026-12-15_09-00",
                category: .meeting,
                title: "Confidential Board Sync",
                subtitle: "Meeting · Today, 09:00",
                searchAliases: ["2026-12-15_09-00", "meeting"],
                symbolName: MysliTool.meetings.symbolName,
                primaryAction: .openMeeting(folderURL: URL(fileURLWithPath: "/tmp/meetings/2026-12-15_09-00")),
                secondaryActions: [.revealInFinder, .copyPath],
                allowInEmptySuggestions: false
            )
        ]

        openedApps = []
        openedURLs = []
        revealedURLs = []
        copiedTexts = []
        runActions = []
        openedMeetings = []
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
        apps: [LauncherAppRecord]? = nil,
        refreshMeetings: LauncherController.MeetingsRefresh? = nil,
        emojiIndex: LauncherEmojiIndex? = nil,
        canInsertEmoji: Bool = true,
        protectedFoldersAccess: @escaping () -> ProtectedFolderAccess = { .granted },
        requestProtectedFolders: @escaping () -> Void = {}
    ) -> LauncherController {
        let records = apps ?? [
            LauncherAppRecord(url: URL(fileURLWithPath: "/Applications/Safari.app"), bundleID: "com.apple.Safari", displayName: "Safari"),
            LauncherAppRecord(url: URL(fileURLWithPath: "/Applications/Slack.app"), bundleID: "com.tinyspeck.slackmacgap", displayName: "Slack"),
            LauncherAppRecord(url: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"), bundleID: "com.apple.Terminal", displayName: "Terminal", alternateNames: ["Shell"]),
            LauncherAppRecord(url: URL(fileURLWithPath: "/Applications/Xcode.app"), bundleID: "com.apple.dt.Xcode", displayName: "Xcode"),
        ]
        discoverer.fallbackRecords = records
        appIndex.refreshFromFallback()

        let clockBox = clock!
        let controller = LauncherController(
            appIndex: appIndex,
            runningApps: runningApps,
            mysliState: { [unowned self] in self.mysliState },
            appName: "Mysli",
            meetingsFolder: { [unowned self] in self.tempDir },
            refreshMeetings: refreshMeetings ?? { [unowned self] _, done in done(self.meetings) },
            calculator: LauncherCalculator(
                now: { clockBox.withLock { $0 } },
                localTimeZone: TimeZone(identifier: "Europe/Helsinki")!
            ),
            frecencyStore: frecencyStore,
            now: { clockBox.withLock { $0 } },
            actions: LauncherActionExecutor(
                openApp: { [unowned self] in self.openedApps.append(($0, $1)) },
                openURL: { [unowned self] in self.openedURLs.append($0) },
                revealInFinder: { [unowned self] in self.revealedURLs.append($0) },
                copyToPasteboard: { [unowned self] in self.copiedTexts.append($0) },
                runMysliAction: { [unowned self] in self.runActions.append($0) },
                openMeeting: { [unowned self] in self.openedMeetings.append($0) }
            ),
            emojiIndex: emojiIndex ?? LauncherEmojiIndex(entries: LauncherEmojiFixtures.sampleEntries()),
            emojiInserter: .inert(canInsert: canInsertEmoji),
            protectedFoldersAccess: protectedFoldersAccess,
            requestProtectedFolders: requestProtectedFolders
        )
        controller.onPanelShouldClose = { [unowned self] in self.panelCloseCount += 1 }
        return controller
    }

    // MARK: - Opt-in tool, permissions & settings

    func testLauncherIsOptInAndRequiresLauncherPermissions() {
        let suite = "LauncherSettingsTest-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = Settings(defaults: defaults)
        XCTAssertFalse(settings.launcherEnabled)
        XCTAssertFalse(MysliTool.defaultSelection.contains(.launcher))
        XCTAssertFalse(settings.enabledTools.contains(.launcher))
        XCTAssertEqual(RequiredPermissions(tools: [.launcher], calendarReminders: false).permissions,
                       [.accessibility, .filesAndFolders])
        XCTAssertEqual(HotkeyShortcut.openLauncher.defaultCombination, KeyCombination(keyCode: 49, modifiers: 256))
    }

    // MARK: - Empty query & screen-sharing safety

    func testEmptyQueryNeverIncludesMeetingTitlesEvenAfterFrecency() {
        frecencyStore.recordPick(itemID: meetings[0].id, kind: .meeting, rawQuery: "board")
        frecencyStore.recordPick(itemID: "com.apple.Terminal", kind: .app, rawQuery: "term")

        let controller = makeController()
        controller.prepareForPresentation()

        XCTAssertEqual(controller.rows.first, .sectionHeader("Suggestions"))
        XCTAssertEqual(controller.visibleItems.first?.id, "com.apple.Terminal", "top frecency app should lead suggestions")
        XCTAssertFalse(controller.visibleItems.contains { $0.category == .meeting }, "meeting titles must never appear on empty query")
    }

    // MARK: - Non-empty search, aliases, meetings & synchronous Return

    func testSynchronousQueryRanksAppsAliasesSettingsActionsAndMeetings() {
        let controller = makeController()
        controller.prepareForPresentation()

        controller.setQuery("saf")
        XCTAssertEqual(controller.selectedItem?.id, "com.apple.Safari")
        XCTAssertFalse(controller.selectedMatchedItem?.matchedUTF16Ranges.isEmpty ?? true)
        controller.enterPressed()

        XCTAssertEqual(openedApps.map(\.1), ["com.apple.Safari"])
        XCTAssertEqual(panelCloseCount, 1)

        // Alias match: "shell" -> Terminal
        controller.prepareForPresentation()
        controller.setQuery("shell")
        XCTAssertEqual(controller.selectedItem?.id, "com.apple.Terminal")

        // Meeting match only when typing
        controller.setQuery("board sync")
        XCTAssertEqual(controller.selectedItem?.category, .meeting)
        controller.enterPressed()
        XCTAssertEqual(openedMeetings.map(\.path), ["/tmp/meetings/2026-12-15_09-00"])

        // System Settings pane match
        controller.prepareForPresentation()
        controller.setQuery("bluetooth")
        XCTAssertEqual(controller.selectedItem?.category, .systemSetting)
        controller.enterPressed()
        XCTAssertEqual(openedURLs.count, 1)

        // Dynamic Mysli action match
        controller.prepareForPresentation()
        controller.setQuery("tile window left")
        XCTAssertEqual(controller.selectedItem?.primaryAction, .runMysliAction(.tileLeft))
        controller.enterPressed()
        XCTAssertEqual(runActions, [.tileLeft])
    }

    func testFrecencyBoostsPreviouslyPickedAppForShortPrefix() {
        let controller = makeController()
        controller.prepareForPresentation()
        controller.setQuery("s")

        // Pick Slack three times for "s" so short-prefix learning promotes it above Safari.
        for _ in 0..<3 {
            frecencyStore.recordPick(itemID: "com.tinyspeck.slackmacgap", kind: .app, rawQuery: "s")
        }

        controller.setQuery("")
        controller.setQuery("s")
        XCTAssertEqual(controller.selectedItem?.id, "com.tinyspeck.slackmacgap")
    }

    // MARK: - Calculator & Copy

    func testCalculationCopiesOnReturnAndAllowsArrowDownToResults() {
        let controller = makeController()
        controller.prepareForPresentation()

        controller.setQuery("15% of 240")
        XCTAssertEqual(controller.calculation?.formattedValue, "36")
        XCTAssertTrue(controller.isCalculationSelected)
        controller.enterPressed()

        XCTAssertEqual(copiedTexts, ["36"])
        XCTAssertEqual(panelCloseCount, 1)

        // When both calc and a list match exist, Down selects the list row and Return executes it.
        let numericApp = [
            LauncherAppRecord(url: URL(fileURLWithPath: "/Applications/1+1.app"), bundleID: "com.example.oneplusone", displayName: "1+1"),
        ]
        let c2 = makeController(apps: numericApp)
        c2.prepareForPresentation()
        c2.setQuery("1+1")
        XCTAssertEqual(c2.calculation?.copyValue, "2")
        XCTAssertTrue(c2.isCalculationSelected)

        c2.moveSelectionDown()
        XCTAssertFalse(c2.isCalculationSelected)
        XCTAssertEqual(c2.selectedItem?.id, "com.example.oneplusone")

        c2.moveSelectionUp()
        XCTAssertTrue(c2.isCalculationSelected)
    }

    // MARK: - 10-second Query Memory

    func testReopeningWithinTenSecondsRestoresAndSelectsQueryAndClearsAfterTenSeconds() {
        let controller = makeController()
        controller.prepareForPresentation()
        controller.setQuery("safari")
        controller.noteDismissed()

        currentTime = currentTime.addingTimeInterval(9.5)
        controller.prepareForPresentation()
        XCTAssertEqual(controller.query, "safari")
        XCTAssertTrue(controller.shouldSelectAllOnPresent)
        XCTAssertTrue(controller.consumeSelectAllFlag())
        XCTAssertFalse(controller.shouldSelectAllOnPresent)

        controller.noteDismissed()
        currentTime = currentTime.addingTimeInterval(10.5)
        controller.prepareForPresentation()
        XCTAssertEqual(controller.query, "")
        XCTAssertFalse(controller.shouldSelectAllOnPresent)
    }

    // MARK: - Command+K Action Menu & Command+Return Secondary Action

    func testActionMenuShowsRunningAppControlsAndExecutesSelectedAction() {
        runningApps.apps = [
            LauncherRunningApp(
                bundleID: "com.apple.Safari",
                bundleURL: URL(fileURLWithPath: "/Applications/Safari.app")
            )
        ]

        let controller = makeController()
        controller.prepareForPresentation()
        controller.setQuery("safari")

        controller.toggleActionMenu()
        XCTAssertTrue(controller.isActionMenuOpen)
        let titles = controller.actionMenuItems.map(\.title)
        XCTAssertEqual(titles, ["Open Safari", "Reveal in Finder", "Hide", "Quit", "Force Quit", "Copy Path"])

        // Escape closes only the action menu, not the panel.
        controller.escapePressed()
        XCTAssertFalse(controller.isActionMenuOpen)
        XCTAssertEqual(panelCloseCount, 0)

        // Reopen, navigate to Quit (index 3), press Return.
        controller.toggleActionMenu()
        controller.moveSelectionDown() // Reveal in Finder
        controller.moveSelectionDown() // Hide
        controller.moveSelectionDown() // Quit
        controller.enterPressed()

        XCTAssertEqual(runningApps.quitCalls, ["com.apple.Safari"])
        XCTAssertEqual(panelCloseCount, 1)
    }

    func testCommandReturnExecutesPrimarySecondaryAction() {
        let controller = makeController()
        controller.prepareForPresentation()
        controller.setQuery("safari")

        controller.runPrimarySecondaryAction()
        XCTAssertEqual(revealedURLs.map(\.path), ["/Applications/Safari.app"])
        XCTAssertEqual(panelCloseCount, 1)
    }

    func testActionMenuForCalculationOffersCopyResult() {
        let controller = makeController()
        controller.prepareForPresentation()
        controller.setQuery("15% of 240")

        controller.toggleActionMenu()
        XCTAssertTrue(controller.isActionMenuOpen)
        XCTAssertEqual(controller.actionMenuItems.first?.title, "Copy Result")

        controller.enterPressed()
        XCTAssertEqual(copiedTexts, ["36"])
    }

    // MARK: - Meetings-off Gate, 10 s Screen-Sharing Safety & Async Selection Stability

    func testDisabledMeetingsSkipsRefreshAndClearsPreviouslyLoadedMeetings() {
        var refreshCalls = 0
        let controller = makeController(refreshMeetings: { [unowned self] _, done in
            refreshCalls += 1
            done(self.meetings)
        })

        controller.prepareForPresentation()
        XCTAssertEqual(refreshCalls, 1)
        controller.setQuery("board sync")
        XCTAssertEqual(controller.selectedItem?.category, .meeting)
        controller.noteDismissed()

        // Turn Meetings off: reopening skips refreshMeetings and never shows old meetings.
        mysliState = LauncherMysliState(enabledTools: Set(MysliTool.allCases).subtracting([.meetings]))
        controller.prepareForPresentation()
        XCTAssertEqual(refreshCalls, 1)
        controller.setQuery("board sync")
        XCTAssertFalse(controller.visibleItems.contains { $0.category == .meeting })
    }

    func testDismissingWithMeetingResultOrExecutingActionClearsTenSecondQueryMemory() {
        let controller = makeController()

        // 1. Dismissing while a meeting is in results clears 10 s memory for screen-sharing safety.
        controller.prepareForPresentation()
        controller.setQuery("board")
        XCTAssertTrue(controller.visibleItems.contains { $0.category == .meeting })
        controller.noteDismissed()

        currentTime = currentTime.addingTimeInterval(2)
        controller.prepareForPresentation()
        XCTAssertEqual(controller.query, "")
        XCTAssertFalse(controller.shouldSelectAllOnPresent)

        // 2. Completing a launch clears 10 s memory so reopening starts fresh.
        controller.setQuery("safari")
        controller.enterPressed()

        currentTime = currentTime.addingTimeInterval(2)
        controller.prepareForPresentation()
        XCTAssertEqual(controller.query, "")
        XCTAssertFalse(controller.shouldSelectAllOnPresent)
    }

    func testRestoredQueryNeverLeaksMeetingsBeforeUserTypes() {
        var deliverMeetings: (@MainActor ([LauncherItem]) -> Void)?
        let controller = makeController(refreshMeetings: { _, done in
            deliverMeetings = done
        })

        // User types "board" before meetings finish loading, then dismisses.
        controller.prepareForPresentation()
        controller.setQuery("board")
        XCTAssertFalse(controller.visibleItems.contains { $0.category == .meeting })
        controller.noteDismissed()

        // Reopen within 10 s: query is restored, meetings load, but meetings stay hidden until user types.
        currentTime = currentTime.addingTimeInterval(3)
        controller.prepareForPresentation()
        XCTAssertEqual(controller.query, "board")
        deliverMeetings?(meetings)
        XCTAssertFalse(controller.visibleItems.contains { $0.category == .meeting })

        // Once the user actively types, matching meetings appear.
        controller.setQuery("board ")
        XCTAssertTrue(controller.visibleItems.contains { $0.category == .meeting })
    }

    func testAsyncUpdatesPreserveSelectionAndReconcileOpenActionMenu() {
        var deliverMeetings: (@MainActor ([LauncherItem]) -> Void)?
        runningApps.apps = [
            LauncherRunningApp(bundleID: "com.apple.Safari", bundleURL: URL(fileURLWithPath: "/Applications/Safari.app")),
        ]
        let controller = makeController(refreshMeetings: { _, done in
            deliverMeetings = done
        })
        appIndex.start()
        controller.prepareForPresentation()
        controller.setQuery("s")

        // Move selection to Slack (second result) and open its ⌘K menu on Copy Path.
        guard let slackRow = controller.rows.firstIndex(where: { $0.matchedItem?.item.id == "com.tinyspeck.slackmacgap" }) else {
            return XCTFail("Expected Slack row")
        }
        controller.selectRow(slackRow)
        controller.toggleActionMenu()
        controller.moveSelectionDown() // Reveal in Finder
        controller.moveSelectionDown() // Copy Path
        XCTAssertEqual(controller.actionMenuItems[controller.actionMenuSelectionIndex].title, "Copy Path")

        // Late-arriving meeting matching "s" must NOT steal selection or close Slack's action menu.
        let sMeeting = LauncherItem(
            id: "/tmp/meetings/2026-12-15_11-00",
            category: .meeting,
            title: "S",
            subtitle: "Meeting · Today, 11:00",
            primaryAction: .openMeeting(folderURL: URL(fileURLWithPath: "/tmp/meetings/2026-12-15_11-00")),
            allowInEmptySuggestions: false
        )
        deliverMeetings?([sMeeting])
        XCTAssertEqual(controller.selectedItem?.id, "com.tinyspeck.slackmacgap")
        XCTAssertTrue(controller.isActionMenuOpen)
        XCTAssertEqual(controller.actionMenuItems[controller.actionMenuSelectionIndex].title, "Copy Path")

        // If Slack disappears from the app index while its ⌘K menu is open, the menu closes cleanly
        // and selection falls back to the top remaining match (`sMeeting`).
        let remaining = [
            LauncherAppRecord(url: URL(fileURLWithPath: "/Applications/Safari.app"), bundleID: "com.apple.Safari", displayName: "Safari"),
        ]
        discoverer.fallbackRecords = remaining
        discoverer.emit(remaining)
        XCTAssertFalse(controller.isActionMenuOpen)
        XCTAssertEqual(controller.selectedItem?.id, sMeeting.id)
    }

    // MARK: - StatusMenu Key Equivalent Routing & Conflict Guide

    func testStatusMenuApplicationMenuRoutesCommandKAndCommandReturn() throws {
        let menu = StatusMenu(sections: []).applicationMenu()
        let items = menu.items.compactMap(\.submenu).flatMap(\.items)

        let cmdK = try XCTUnwrap(items.first { $0.keyEquivalent == "k" && $0.keyEquivalentModifierMask == .command })
        XCTAssertEqual(cmdK.action, #selector(LauncherCommandHandling.toggleLauncherActions(_:)))

        let cmdReturn = try XCTUnwrap(items.first { $0.keyEquivalent == "\r" && $0.keyEquivalentModifierMask == .command })
        XCTAssertEqual(cmdReturn.action, #selector(LauncherCommandHandling.runLauncherSecondaryAction(_:)))

        let cmdC = try XCTUnwrap(items.first { $0.keyEquivalent == "c" && $0.keyEquivalentModifierMask == .command })
        XCTAssertEqual(cmdC.action, #selector(NSText.copy(_:)))
    }

    func testLauncherShortcutSectionTracksConflictLifecycleWithoutBlamingApps() {
        var openedKeyboardSettings = 0
        let section = SystemShortcutConflictSection(spec: .spotlight, openKeyboardSettings: { openedKeyboardSettings += 1 })
        XCTAssertTrue(section.isHidden)

        XCTAssertTrue(section.update(conflicts: [.openLauncher], toolOn: true, pageSelected: true))
        XCTAssertFalse(section.isHidden)
        XCTAssertEqual(section.guide.rows.first?.status.stringValue, "macOS uses this")

        // Conflict clears while Launcher page stays selected -> stays visible showing "Ready".
        XCTAssertFalse(section.update(conflicts: [], toolOn: true, pageSelected: true))
        XCTAssertFalse(section.isHidden)
        XCTAssertEqual(section.guide.rows.first?.status.stringValue, "Ready")

        // Leaving page hides the resolved section.
        XCTAssertTrue(section.update(conflicts: nil, toolOn: true, pageSelected: false))
        XCTAssertTrue(section.isHidden)

        section.guide.keyboardSettings.performClick(nil)
        XCTAssertEqual(openedKeyboardSettings, 1)

        // Verify copy never blames Raycast or any third-party app.
        func allText(in view: NSView) -> String {
            var parts: [String] = []
            if let field = view as? NSTextField { parts.append(field.stringValue) }
            for child in view.subviews { parts.append(allText(in: child)) }
            return parts.joined(separator: " ")
        }
        let text = allText(in: section).lowercased()
        XCTAssertFalse(text.contains("raycast"))
        XCTAssertFalse(text.contains("alfred"))
    }

    // MARK: - Emoji & Symbols Mode

    // MARK: - Opt-in Light/Dark UI Snapshots

    func testProtectedFoldersBannerTracksAccessStateAndActionMenuClosesOnQuickLook() {
        var access: ProtectedFolderAccess = .notDetermined
        var requests = 0
        let controller = makeController(
            protectedFoldersAccess: { access },
            requestProtectedFolders: { requests += 1 }
        )
        controller.prepareForPresentation(initialMode: .files)

        XCTAssertEqual(controller.protectedFoldersBanner?.buttonTitle, "Allow")
        controller.requestProtectedFoldersAccess()
        XCTAssertEqual(requests, 1)

        access = .denied
        XCTAssertEqual(controller.protectedFoldersBanner?.buttonTitle, "Open Settings")

        access = .granted
        XCTAssertNil(controller.protectedFoldersBanner)

        controller.prepareForPresentation(initialMode: .all)
        controller.setQuery("saf")
        controller.toggleActionMenu()
        XCTAssertNotNil(controller.actionMenu)
        controller.toggleQuickLook()
        XCTAssertNil(controller.actionMenu)
    }

    #if DEBUG
    /// Writes light and dark PNGs of each Direction B Launcher panel state when MYSLI_LAUNCHER_SNAPSHOTS is set:
    ///
    ///     TEST_RUNNER_MYSLI_LAUNCHER_SNAPSHOTS="$HOME/launcher-snapshots" xcodebuild -project Mysli.xcodeproj \
    ///         -scheme Mysli test -only-testing:MysliTests/LauncherControllerTests/testWritesAPictureOfEachPanelState
    func testWritesAPictureOfEachPanelState() throws {
        let folder = try pictureFolder(
            "MYSLI_LAUNCHER_SNAPSHOTS",
            skipMessage: "Set MYSLI_LAUNCHER_SNAPSHOTS to a folder to write pictures of the Launcher panel."
        )

        runningApps.apps = [
            LauncherRunningApp(
                bundleID: "com.apple.Safari",
                bundleURL: URL(fileURLWithPath: "/Applications/Safari.app")
            ),
            LauncherRunningApp(
                bundleID: "com.apple.Terminal",
                bundleURL: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
            ),
        ]

        let controller = makeController(emojiIndex: LauncherEmojiIndex())
        let iconCache = LauncherIconCache(loader: { _ in nil })
        let panel = LauncherPanel(
            controller: controller,
            screens: FakeScreens(),
            iconCache: iconCache,
            reduceMotion: { true },
            reduceTransparency: { true },
            increaseContrast: { false }
        )
        defer { panel.close() }
        panel.bindController()

        func snap(_ name: String, of otherPanel: LauncherPanel? = nil) throws {
            let panel = otherPanel ?? panel
            let content = try XCTUnwrap(panel.contentView)
            content.layoutSubtreeIfNeeded()
            let size = panel.frame.size
            content.frame = NSRect(origin: .zero, size: size)
            try writePictures(
                of: [(content, NSPoint(x: 24, y: 24))],
                size: NSSize(width: size.width + 48, height: size.height + 48),
                backdrop: pictureDesktop,
                named: name,
                in: folder
            )
        }

        controller.prepareForPresentation()
        panel.reload()
        try snap("01-suggestions")

        controller.setQuery("saf")
        panel.reload()
        try snap("02-search")

        controller.setQuery("15% of 3720")
        panel.reload()
        try snap("03-calc-inline")

        controller.setQuery("saf")
        controller.toggleActionMenu()
        panel.reload()
        try snap("04-action-menu")

        controller.setQuery("15% of 3720")
        controller.toggleActionMenu()
        panel.reload()
        try snap("05-calc-action-menu")

        for glyph in ["🔥", "👍", "😂", "🎉", "🚀", "✨", "❤️", "⌘", "→", "✓"] {
            frecencyStore.recordPick(itemID: LauncherEmojiEntry.makeID(for: glyph), kind: .emoji, rawQuery: "")
        }
        controller.prepareForPresentation(initialMode: .emoji)
        panel.reload()
        try snap("06-emoji-grid")

        controller.setQuery("fire")
        panel.reload()
        try snap("07-emoji-search")

        controller.setQuery("thumbs up")
        controller.toggleActionMenu()
        panel.reload()
        try snap("08-emoji-action-menu")

        let copyOnly = makeController(emojiIndex: LauncherEmojiIndex(), canInsertEmoji: false)
        let copyOnlyPanel = LauncherPanel(controller: copyOnly, screens: FakeScreens(), iconCache: iconCache,
                                          reduceMotion: { true }, reduceTransparency: { true }, increaseContrast: { false })
        defer { copyOnlyPanel.close() }
        copyOnlyPanel.bindController()
        copyOnly.prepareForPresentation(initialMode: .emoji)
        copyOnly.setQuery("smiling face with sunglasses")
        copyOnlyPanel.reload()
        try snap("08b-emoji-copy-only", of: copyOnlyPanel)

        controller.seedPreviewState(
            apps: [],
            query: "export",
            mode: .menu,
            frontApp: LauncherMenuFixtures.xcodeApp,
            menuSnapshot: LauncherMenuFixtures.sampleSnapshot()
        )
        panel.reload()
        try snap("09-menu-search")

        for (query, name) in [("export", "09b-menu-cut"), ("zzz", "09c-menu-cut-no-match")] {
            controller.seedPreviewState(
                apps: [],
                query: query,
                mode: .menu,
                frontApp: LauncherMenuFixtures.xcodeApp,
                menuSnapshot: .preview(
                    frontApp: LauncherMenuFixtures.xcodeApp,
                    items: LauncherMenuFixtures.sampleSnapshot().items,
                    truncated: true
                )
            )
            panel.reload()
            try snap(name)
        }

        controller.seedPreviewState(apps: [], query: "zzz", mode: .files)
        panel.reload()
        try snap("11b-files-no-match")

        controller.seedPreviewState(
            apps: [],
            query: "",
            mode: .menu,
            frontApp: LauncherMenuFixtures.xcodeApp,
            menuAccessibilityDenied: true
        )
        panel.reload()
        try snap("10-menu-accessibility")

        let sampleMarkdown = """
        # Launcher

        Direction B floating capsule + morphing Liquid Glass drawer.

        ## Modes
        - `All` — apps, files, settings, calculator
        - `Files` — local file index with live content preview
        - `Menu` — frontmost app menu bar search
        """
        controller.seedPreviewState(
            apps: [],
            query: "launcher",
            mode: .files,
            fileMatches: LauncherFileFixtures.sampleMatches(),
            filePreviewVisual: .text(sampleMarkdown, language: .markdown, truncated: true)
        )
        panel.reload()
        try snap("11-files-split")

        controller.seedPreviewState(
            apps: [],
            query: "docs",
            mode: .files,
            fileMatches: [LauncherFileMatch(file: LauncherFileFixtures.docsFolder, score: 160, matchedUTF16Ranges: [])],
            filePreviewVisual: .folder(
                entries: [
                    LauncherFolderPreviewEntry(name: "architecture", isDirectory: true, size: nil, modifiedAt: LauncherFileFixtures.modifiedDate),
                    LauncherFolderPreviewEntry(name: "launcher.md", isDirectory: false, size: 18_420, modifiedAt: LauncherFileFixtures.modifiedDate),
                    LauncherFolderPreviewEntry(name: "dictation.md", isDirectory: false, size: 12_800, modifiedAt: LauncherFileFixtures.modifiedDate),
                    LauncherFolderPreviewEntry(name: "teams-speaker-names.md", isDirectory: false, size: 9_450, modifiedAt: LauncherFileFixtures.modifiedDate),
                ],
                totalCount: 11
            )
        )
        panel.reload()
        try snap("14-files-folder-split")

        let sampleSwift = """
        import Cocoa

        @MainActor
        final class LauncherPanel: FloatingPanel {
            // Unified Liquid Glass drawer expands in place on ⌘Y.
            func reload() {
                let isExpanded = controller.isExpandedFilePreviewOpen
                expandedFilePreviewView.isHidden = !isExpanded
                updatePanelFrameForCurrentHeight()
            }
        }
        """
        controller.seedPreviewState(
            apps: [],
            query: "launcher",
            mode: .files,
            fileMatches: [LauncherFileFixtures.sampleMatches()[1]],
            expandedFilePreviewVisual: .text(sampleSwift, language: .code(.swift), truncated: false)
        )
        panel.reload()
        try snap("15-files-expanded-code")

        controller.seedPreviewState(
            apps: [],
            query: "docs",
            mode: .files,
            fileMatches: [LauncherFileMatch(file: LauncherFileFixtures.docsFolder, score: 160, matchedUTF16Ranges: [])],
            expandedFilePreviewVisual: .folder(
                entries: [
                    LauncherFolderPreviewEntry(name: "architecture", isDirectory: true, size: nil, modifiedAt: LauncherFileFixtures.modifiedDate),
                    LauncherFolderPreviewEntry(name: "launcher.md", isDirectory: false, size: 18_420, modifiedAt: LauncherFileFixtures.modifiedDate),
                    LauncherFolderPreviewEntry(name: "dictation.md", isDirectory: false, size: 12_800, modifiedAt: LauncherFileFixtures.modifiedDate),
                    LauncherFolderPreviewEntry(name: "teams-speaker-names.md", isDirectory: false, size: 9_450, modifiedAt: LauncherFileFixtures.modifiedDate),
                ],
                totalCount: 11
            )
        )
        panel.reload()
        try snap("16-files-expanded-folder")

        controller.seedPreviewState(
            apps: [],
            query: "archive",
            mode: .files,
            fileMatches: [LauncherFileMatch(file: LauncherFileFixtures.iCloudArchive, score: 200, matchedUTF16Ranges: [NSRange(location: 3, length: 7)])]
        )
        panel.reload()
        try snap("12-files-icloud")

        controller.seedPreviewState(
            apps: [
                LauncherItem(
                    id: "com.apple.Safari",
                    category: .app,
                    title: "Safari",
                    subtitle: "Application",
                    symbolName: "safari",
                    isRunning: true,
                    primaryAction: .openApp(url: URL(fileURLWithPath: "/Applications/Safari.app"), bundleID: "com.apple.Safari"),
                    secondaryActions: [.revealInFinder, .copyPath]
                )
            ],
            query: "saf",
            mode: .all,
            fileMatches: [
                LauncherFileMatch(
                    file: LauncherFileMetadata(
                        url: URL(fileURLWithPath: "/Users/test/Documents/Safari-Notes.md"),
                        name: "Safari-Notes.md",
                        parentPath: "~/Documents",
                        isDirectory: false,
                        isDataless: false,
                        size: 4_200,
                        modifiedAt: LauncherFileFixtures.modifiedDate
                    ),
                    score: 180,
                    matchedUTF16Ranges: [NSRange(location: 0, length: 3)]
                )
            ]
        )
        panel.reload()
        try snap("13-all-with-files")
    }
    #endif
}
