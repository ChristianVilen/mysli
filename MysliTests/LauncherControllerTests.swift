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

    private final class FakeUnicodeSender: UnicodeKeystrokeSending {
        var sent: [String] = []
        func sendUnicode(_ text: String) throws { sent.append(text) }
    }

    @MainActor
    private final class FakeEmojiPasteboard: DictationPasting {
        var isBusy = false
        var pasted: [String] = []
        var onPaste: (() -> Void)?

        func paste(_ text: PasteText) async throws {
            pasted.append(text.value)
            onPaste?()
        }

        func whenIdle() async {}
    }

    private var openedApps: [(URL, String?)] = []
    private var openedURLs: [URL] = []
    private var revealedURLs: [URL] = []
    private var copiedTexts: [String] = []
    private var runActions: [LauncherMysliActionID] = []
    private var openedMeetings: [URL] = []
    private var panelCloseCount = 0

    private var unicodeSender: FakeUnicodeSender!
    private var emojiPasteboard: FakeEmojiPasteboard!
    private var emojiCopiedTexts: [String] = []
    private var emojiCanInsertDirectly = true
    private var emojiSkinTone: LauncherEmojiSkinTone = .default
    private var sampleEmojiEntries: [LauncherEmojiEntry]!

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

        unicodeSender = FakeUnicodeSender()
        emojiPasteboard = FakeEmojiPasteboard()
        emojiCopiedTexts = []
        emojiCanInsertDirectly = true
        emojiSkinTone = .default
        sampleEmojiEntries = Self.makeSampleEmojiEntries()
    }

    override func tearDown() {
        appIndex?.stop()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    private func makeController(
        apps: [LauncherAppRecord]? = nil,
        refreshMeetings: LauncherController.MeetingsRefresh? = nil,
        emojiIndex: LauncherEmojiIndex? = nil
    ) -> LauncherController {
        let records = apps ?? [
            LauncherAppRecord(url: URL(fileURLWithPath: "/Applications/Safari.app"), bundleID: "com.apple.Safari", displayName: "Safari"),
            LauncherAppRecord(url: URL(fileURLWithPath: "/Applications/Slack.app"), bundleID: "com.tinyspeck.slackmacgap", displayName: "Slack"),
            LauncherAppRecord(url: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"), bundleID: "com.apple.Terminal", displayName: "Terminal", alternateNames: ["Shell"]),
            LauncherAppRecord(url: URL(fileURLWithPath: "/Applications/Xcode.app"), bundleID: "com.apple.dt.Xcode", displayName: "Xcode"),
        ]
        discoverer.fallbackRecords = records
        appIndex.refreshFromFallback()

        let inserter = LauncherEmojiInserter(
            isAccessibilityTrusted: { [unowned self] in self.emojiCanInsertDirectly },
            unicodeSender: unicodeSender,
            pasteboard: emojiPasteboard,
            copyToPasteboard: { [unowned self] in self.emojiCopiedTexts.append($0) },
            delay: { work in work() }
        )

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
            emojiIndex: emojiIndex ?? LauncherEmojiIndex(entries: sampleEmojiEntries),
            emojiInserter: inserter,
            emojiSkinTone: { [unowned self] in self.emojiSkinTone }
        )
        controller.onPanelShouldClose = { [unowned self] in self.panelCloseCount += 1 }
        return controller
    }

    private static func makeSampleEmojiEntries() -> [LauncherEmojiEntry] {
        var entries: [LauncherEmojiEntry] = []
        // 13 Smileys (row 0: 0...9, row 1: 10...12) to test multi-row + short-row 2D navigation.
        let smileys: [(String, String, [String])] = [
            ("😀", "Grinning Face", ["smile", "happy"]),
            ("😃", "Grinning Face with Big Eyes", ["smile", "happy"]),
            ("😄", "Grinning Face with Smiling Eyes", ["laugh"]),
            ("😁", "Beaming Face", ["grin"]),
            ("😆", "Grinning Squinting Face", ["haha"]),
            ("😅", "Grinning Face with Sweat", ["phew"]),
            ("🤣", "Rolling on the Floor Laughing", ["rofl"]),
            ("😂", "Face with Tears of Joy", ["lol"]),
            ("🙂", "Slightly Smiling Face", ["smile"]),
            ("🙃", "Upside-Down Face", ["silly"]),
            ("😉", "Winking Face", ["wink"]),
            ("😊", "Smiling Face with Smiling Eyes", ["blush"]),
            ("😇", "Smiling Face with Halo", ["angel"]),
        ]
        for (glyph, name, keywords) in smileys {
            entries.append(LauncherEmojiEntry(baseGlyph: glyph, name: name, keywords: keywords, category: .smileys))
        }
        entries.append(LauncherEmojiEntry(
            baseGlyph: "👍",
            name: "Thumbs Up",
            keywords: ["yes", "approve", "ok"],
            category: .people,
            skinToneVariants: ["👍🏻", "👍🏼", "👍🏽", "👍🏾", "👍🏿"]
        ))
        entries.append(LauncherEmojiEntry(
            baseGlyph: "👋",
            name: "Waving Hand",
            keywords: ["hello", "wave"],
            category: .people,
            skinToneVariants: ["👋🏻", "👋🏼", "👋🏽", "👋🏾", "👋🏿"]
        ))
        entries.append(LauncherEmojiEntry(
            baseGlyph: "🔥",
            name: "Fire",
            keywords: ["flame", "hot", "lit"],
            category: .nature
        ))
        entries.append(LauncherEmojiEntry(
            baseGlyph: "⌘",
            name: "Command Key",
            keywords: ["cmd", "mac", "shortcut"],
            category: .symbols,
            isSymbol: true
        ))
        entries.append(LauncherEmojiEntry(
            baseGlyph: "→",
            name: "Rightwards Arrow",
            keywords: ["arrow", "right"],
            category: .symbols,
            isSymbol: true
        ))
        return entries
    }

    // MARK: - Opt-in tool, permissions & settings

    func testLauncherIsOptInAndRequiresZeroPermissions() {
        let suite = "LauncherSettingsTest-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = Settings(defaults: defaults)
        XCTAssertFalse(settings.launcherEnabled)
        XCTAssertFalse(MysliTool.defaultSelection.contains(.launcher))
        XCTAssertFalse(settings.enabledTools.contains(.launcher))
        XCTAssertTrue(RequiredPermissions(tools: [.launcher], calendarReminders: false).permissions.isEmpty)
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
        discoverer.emit([
            LauncherAppRecord(url: URL(fileURLWithPath: "/Applications/Safari.app"), bundleID: "com.apple.Safari", displayName: "Safari"),
        ])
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

    func testColonPrefixEntersEmojiModeAndPreservesNonPrefixColons() {
        let controller = makeController()
        controller.prepareForPresentation()

        // Bare ":" enters Emoji mode with empty query.
        controller.setQuery(":")
        XCTAssertEqual(controller.mode, .emoji)
        XCTAssertEqual(controller.query, "")
        XCTAssertFalse(controller.emojiSections.isEmpty)

        // ":fire" enters Emoji mode with "fire" query.
        controller.setMode(.all)
        controller.setQuery(":fire")
        XCTAssertEqual(controller.mode, .emoji)
        XCTAssertEqual(controller.query, "fire")
        XCTAssertEqual(controller.selectedEmojiEntry?.baseGlyph, "🔥")

        // ": fire" trims the single leading space after ":".
        controller.setMode(.all)
        controller.setQuery(": fire")
        XCTAssertEqual(controller.mode, .emoji)
        XCTAssertEqual(controller.query, "fire")
        XCTAssertEqual(controller.selectedEmojiEntry?.baseGlyph, "🔥")

        // Time expression like "10:30" stays in All mode.
        controller.setMode(.all)
        controller.setQuery("10:30")
        XCTAssertEqual(controller.mode, .all)
    }

    func testModeCyclingBackspaceAndEscapeHierarchy() {
        let controller = makeController()
        controller.prepareForPresentation()
        XCTAssertEqual(controller.mode, .all)
        XCTAssertFalse(controller.handleBackspaceOnEmptyQuery())

        // Tab / Shift+Tab cycle between All and Emoji, clearing stale queries.
        controller.setQuery("safari")
        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .emoji)
        XCTAssertEqual(controller.query, "")

        controller.setQuery("fire")
        XCTAssertFalse(controller.handleBackspaceOnEmptyQuery(), "Backspace on non-empty query edits text instead of popping mode")

        controller.setQuery("")
        XCTAssertTrue(controller.handleBackspaceOnEmptyQuery())
        XCTAssertEqual(controller.mode, .all)

        // Shift+Tab wraps back to Emoji.
        controller.cycleMode(forward: false)
        XCTAssertEqual(controller.mode, .emoji)

        // Escape hierarchy: action menu -> All mode -> dismiss panel.
        controller.toggleActionMenu()
        XCTAssertTrue(controller.isActionMenuOpen)
        controller.escapePressed()
        XCTAssertFalse(controller.isActionMenuOpen)
        XCTAssertEqual(controller.mode, .emoji)
        XCTAssertEqual(panelCloseCount, 0)

        controller.escapePressed()
        XCTAssertEqual(controller.mode, .all)
        XCTAssertEqual(panelCloseCount, 0)

        controller.escapePressed()
        XCTAssertEqual(panelCloseCount, 1)
    }

    func testEscapeDismissesDirectlyWhenOpenedInEmojiMode() {
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .emoji)

        // Action menu still closes first before dismissing the panel.
        controller.toggleActionMenu()
        XCTAssertTrue(controller.isActionMenuOpen)
        controller.escapePressed()
        XCTAssertFalse(controller.isActionMenuOpen)
        XCTAssertEqual(controller.mode, .emoji)
        XCTAssertEqual(panelCloseCount, 0)

        // Next Escape dismisses immediately instead of returning to All.
        controller.escapePressed()
        XCTAssertEqual(panelCloseCount, 1)

        // Visiting All and switching back to Emoji restores pop-to-All on Escape.
        controller.prepareForPresentation(initialMode: .emoji)
        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .all)
        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .emoji)

        controller.escapePressed()
        XCTAssertEqual(controller.mode, .all)
        XCTAssertEqual(panelCloseCount, 1)

        controller.escapePressed()
        XCTAssertEqual(panelCloseCount, 2)
    }

    func testPickingEmojiModeEntryFromRootEntersEmojiWithoutDismissing() {
        let controller = makeController()
        controller.prepareForPresentation()

        // Appears in empty-query suggestions.
        XCTAssertTrue(controller.visibleItems.contains { $0.id == LauncherItem.emojiModeEntry.id })

        // Searching "emoji" ranks it and Return switches to Emoji mode without closing the panel.
        controller.setQuery("emoji")
        XCTAssertEqual(controller.selectedItem?.id, LauncherItem.emojiModeEntry.id)
        controller.enterPressed()

        XCTAssertEqual(controller.mode, .emoji)
        XCTAssertEqual(controller.query, "")
        XCTAssertEqual(panelCloseCount, 0)
        XCTAssertNotNil(controller.selectedEmojiEntry)
    }

    func testPrepareForPresentationEmojiModeAndPerModeQueryMemory() {
        let controller = makeController()

        // Direct Emoji presentation always sets shouldSelectAllOnPresent = true.
        controller.prepareForPresentation(initialMode: .emoji)
        XCTAssertEqual(controller.mode, .emoji)
        XCTAssertEqual(controller.query, "")
        XCTAssertTrue(controller.shouldSelectAllOnPresent)
        XCTAssertTrue(controller.consumeSelectAllFlag())

        // Dismiss with an emoji query and reopen within 10 s in Emoji mode -> restores query.
        controller.setQuery("arrow")
        controller.noteDismissed()

        currentTime = currentTime.addingTimeInterval(5)
        controller.prepareForPresentation(initialMode: .emoji)
        XCTAssertEqual(controller.mode, .emoji)
        XCTAssertEqual(controller.query, "arrow")
        XCTAssertTrue(controller.shouldSelectAllOnPresent)
        controller.noteDismissed()

        // Reopen within 10 s in All mode -> does NOT leak the Emoji query into All mode.
        currentTime = currentTime.addingTimeInterval(2)
        controller.prepareForPresentation(initialMode: .all)
        XCTAssertEqual(controller.mode, .all)
        XCTAssertEqual(controller.query, "")
        XCTAssertFalse(controller.shouldSelectAllOnPresent)
        controller.setQuery("safari")
        controller.noteDismissed()

        // Reopen within 10 s in Emoji mode -> does NOT leak the All query into Emoji mode.
        currentTime = currentTime.addingTimeInterval(2)
        controller.prepareForPresentation(initialMode: .emoji)
        XCTAssertEqual(controller.mode, .emoji)
        XCTAssertEqual(controller.query, "")
        XCTAssertTrue(controller.shouldSelectAllOnPresent)
        controller.setQuery("fire")
        controller.noteDismissed()

        // After 10 s, Emoji query memory expires.
        currentTime = currentTime.addingTimeInterval(11)
        controller.prepareForPresentation(initialMode: .emoji)
        XCTAssertEqual(controller.query, "")
        XCTAssertTrue(controller.shouldSelectAllOnPresent)
    }

    func testEmojiGridTwoDimensionalNavigationAcrossSections() {
        // Seed 2 frequent items so section 0 is "Frequent & Recent" (2 items),
        // section 1 is "Smileys & Emotion" (13 items: row 0 = 0...9, row 1 = 10...12),
        // section 2 is "People & Body" (2 items).
        frecencyStore.recordPick(itemID: LauncherEmojiEntry.makeID(for: "🔥"), kind: .emoji, rawQuery: "")
        frecencyStore.recordPick(itemID: LauncherEmojiEntry.makeID(for: "⌘"), kind: .emoji, rawQuery: "")

        let controller = makeController()
        controller.prepareForPresentation(initialMode: .emoji)

        XCTAssertEqual(controller.emojiSections.first?.id, "frequent")
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 0, section: 0))

        // Left at start clamps.
        controller.moveEmojiLeft()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 0, section: 0))

        // Right moves across section 0 into section 1.
        controller.moveEmojiRight()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 1, section: 0))
        controller.moveEmojiRight()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 0, section: 1))

        // Left crosses back from section 1 item 0 to section 0 last item.
        controller.moveEmojiLeft()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 1, section: 0))

        // Down from Frequent col 1 lands on Smileys row 0 col 1.
        controller.moveEmojiDown()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 1, section: 1))

        // Move to col 7 of Smileys row 0, then Down -> clamps to last item of row 1 (item 12, col 2).
        controller.selectEmoji(at: IndexPath(item: 7, section: 1))
        controller.moveEmojiDown()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 12, section: 1))

        // Down from Smileys last row (col 2) into People (2 items) clamps to item 1.
        controller.moveEmojiDown()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 1, section: 2))

        // Up from People (col 1) lands on Smileys last row col 1 (item 11).
        controller.moveEmojiUp()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 11, section: 1))

        // Up within Smileys moves to row 0 col 1 (item 1).
        controller.moveEmojiUp()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 1, section: 1))

        // Up from Smileys row 0 col 1 returns to Frequent col 1.
        controller.moveEmojiUp()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 1, section: 0))

        // Category filter switches cleanly and resets selection to (0, 0).
        controller.setEmojiCategory(.symbols)
        XCTAssertEqual(controller.emojiSections.count, 1)
        XCTAssertEqual(controller.selectedEmojiEntry?.baseGlyph, "⌘")
    }

    func testEmojiReturnInsertsWithSkinToneRecordsFrecencyAndCommandReturnCopies() async {
        emojiSkinTone = .medium
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .emoji)

        // Pick a BMP symbol (⌘) -> single UTF-16 unit inserts synchronously via Unicode sender.
        controller.setQuery("cmd")
        XCTAssertEqual(controller.selectedEmojiEntry?.baseGlyph, "⌘")
        controller.enterPressed()
        XCTAssertEqual(unicodeSender.sent, ["⌘"])
        XCTAssertTrue(emojiCopiedTexts.isEmpty)
        XCTAssertEqual(panelCloseCount, 1)

        // Pick a skin-tone emoji (👍) -> inserts 👍🏽 via pasteboard and records short-prefix learning.
        controller.prepareForPresentation(initialMode: .emoji)
        controller.setQuery("ok")
        XCTAssertEqual(controller.selectedEmojiEntry?.baseGlyph, "👍")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            emojiPasteboard.onPaste = { continuation.resume() }
            controller.enterPressed()
        }
        XCTAssertEqual(emojiPasteboard.pasted, ["👍🏽"])
        XCTAssertTrue(emojiCopiedTexts.isEmpty)
        XCTAssertEqual(panelCloseCount, 2)

        // Reopen Emoji mode: Top 10 "Frequent & Recent" now contains 👍 and ⌘.
        controller.prepareForPresentation(initialMode: .emoji)
        XCTAssertEqual(controller.emojiSections.first?.id, "frequent")
        let frequentGlyphs = controller.emojiSections.first?.entries.map(\.baseGlyph) ?? []
        XCTAssertTrue(frequentGlyphs.contains("👍"))
        XCTAssertTrue(frequentGlyphs.contains("⌘"))

        // ⌘Return copies glyph directly without calling unicodeSender or pasteboard.
        controller.setQuery("thumbs")
        controller.runPrimarySecondaryAction()
        XCTAssertEqual(emojiCopiedTexts, ["👍🏽"])
        XCTAssertEqual(emojiPasteboard.pasted.count, 1)
        XCTAssertEqual(panelCloseCount, 3)
    }

    func testEmojiActionMenuIncludesCopyNameUnicodeAndSkinToneOverrides() async {
        emojiSkinTone = .default
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .emoji)
        controller.setQuery("thumbs")
        XCTAssertEqual(controller.selectedEmojiEntry?.baseGlyph, "👍")

        controller.toggleActionMenu()
        XCTAssertTrue(controller.isActionMenuOpen)
        let titles = controller.actionMenuItems.map(\.title)
        XCTAssertEqual(Array(titles.prefix(4)), ["Insert 👍", "Copy 👍", "Copy Name", "Copy Unicode"])
        XCTAssertTrue(titles.contains("Insert 👍🏻 Light"))
        XCTAssertTrue(titles.contains("Insert 👍🏿 Dark"))
        XCTAssertFalse(titles.contains { $0.contains("Default") }, "Current skin tone should not be duplicated as override")

        // Execute Copy Name (index 2).
        controller.executeActionMenuItem(at: 2)
        XCTAssertEqual(copiedTexts, ["Thumbs Up"])

        // Reopen and execute Copy Unicode (index 3).
        controller.prepareForPresentation(initialMode: .emoji)
        controller.setQuery("thumbs")
        controller.toggleActionMenu()
        controller.executeActionMenuItem(at: 3)
        XCTAssertEqual(copiedTexts.last, "U+1F44D")

        // Reopen and execute Dark skin-tone override.
        controller.prepareForPresentation(initialMode: .emoji)
        controller.setQuery("thumbs")
        controller.toggleActionMenu()
        guard let darkIndex = controller.actionMenuItems.firstIndex(where: { $0.title == "Insert 👍🏿 Dark" }) else {
            return XCTFail("Expected Dark skin-tone override action")
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            emojiPasteboard.onPaste = { continuation.resume() }
            controller.executeActionMenuItem(at: darkIndex)
        }
        XCTAssertEqual(emojiPasteboard.pasted, ["👍🏿"])
    }

    func testEmojiModeFallsBackToCopyWhenAccessibilityIsOff() {
        emojiCanInsertDirectly = false
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .emoji)
        controller.setQuery("cmd")

        XCTAssertFalse(controller.canInsertEmojiDirectly)
        controller.toggleActionMenu()
        let titles = controller.actionMenuItems.map(\.title)
        XCTAssertEqual(titles, ["Copy ⌘", "Copy Name", "Copy Unicode"])
        XCTAssertEqual(controller.actionMenuItems.first?.shortcutHint, "↵")

        controller.escapePressed()
        controller.enterPressed()
        XCTAssertTrue(unicodeSender.sent.isEmpty)
        XCTAssertEqual(emojiCopiedTexts, ["⌘"])
        XCTAssertEqual(panelCloseCount, 1)
    }

    // MARK: - Opt-in Light/Dark UI Snapshots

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

        let content = try XCTUnwrap(panel.contentView)
        func snap(_ name: String) throws {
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
    }
    #endif
}
