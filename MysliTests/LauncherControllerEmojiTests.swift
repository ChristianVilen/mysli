import os
import XCTest
@testable import Mysli

@MainActor
final class LauncherControllerEmojiTests: XCTestCase {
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
    private var unicodeSender: FakeUnicodeSender!
    private var emojiPasteboard: FakeEmojiPasteboard!
    private var copiedTexts: [String] = []
    private var emojiCopiedTexts: [String] = []
    private var emojiCanInsertDirectly = true
    private var emojiSkinTone: LauncherEmojiSkinTone = .default
    private var panelCloseCount = 0

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LauncherControllerEmojiTests-\(UUID().uuidString)", isDirectory: true)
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
        unicodeSender = FakeUnicodeSender()
        emojiPasteboard = FakeEmojiPasteboard()
        copiedTexts = []
        emojiCopiedTexts = []
        emojiCanInsertDirectly = true
        emojiSkinTone = .default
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
        refreshMeetings: LauncherController.MeetingsRefresh? = nil
    ) -> LauncherController {
        discoverer.fallbackRecords = [
            LauncherAppRecord(url: URL(fileURLWithPath: "/Applications/Safari.app"), bundleID: "com.apple.Safari", displayName: "Safari"),
            LauncherAppRecord(url: URL(fileURLWithPath: "/Applications/Slack.app"), bundleID: "com.tinyspeck.slackmacgap", displayName: "Slack"),
        ]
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
            refreshMeetings: refreshMeetings ?? { _, done in done([]) },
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
                runMysliAction: { _ in },
                openMeeting: { _ in }
            ),
            emojiIndex: LauncherEmojiIndex(entries: LauncherEmojiFixtures.sampleEntries()),
            emojiInserter: inserter,
            emojiSkinTone: { [unowned self] in self.emojiSkinTone }
        )
        controller.onPanelShouldClose = { [unowned self] in self.panelCloseCount += 1 }
        return controller
    }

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

        // Tab / Shift+Tab cycle All -> Menu -> Emoji -> All, clearing stale queries.
        controller.setQuery("safari")
        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .menu)
        XCTAssertEqual(controller.query, "")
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
        controller.cycleMode(forward: false)
        XCTAssertEqual(controller.mode, .emoji)

        controller.escapePressed()
        XCTAssertEqual(controller.mode, .all)
        XCTAssertEqual(panelCloseCount, 1)

        controller.escapePressed()
        XCTAssertEqual(panelCloseCount, 2)
    }

    func testDirectEmojiPresentationDefersRootSourceRefreshUntilEnteringAll() {
        var meetingRefreshCount = 0
        let controller = makeController(refreshMeetings: { _, done in
            meetingRefreshCount += 1
            done([])
        })

        controller.prepareForPresentation(initialMode: .emoji)
        XCTAssertEqual(meetingRefreshCount, 0)

        // Switching to All during the same session refreshes root sources once.
        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .all)
        XCTAssertEqual(meetingRefreshCount, 1)

        controller.cycleMode(forward: true)
        controller.cycleMode(forward: true)
        XCTAssertEqual(meetingRefreshCount, 1)
    }

    func testPickingEmojiModeEntryFromRootEntersEmojiWithoutDismissing() {
        let controller = makeController()
        controller.prepareForPresentation()

        XCTAssertTrue(controller.visibleItems.contains { $0.id == LauncherItem.emojiModeEntry.id })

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

        controller.prepareForPresentation(initialMode: .emoji)
        XCTAssertEqual(controller.mode, .emoji)
        XCTAssertEqual(controller.query, "")
        XCTAssertTrue(controller.shouldSelectAllOnPresent)
        XCTAssertTrue(controller.consumeSelectAllFlag())

        controller.setQuery("arrow")
        controller.noteDismissed()

        currentTime = currentTime.addingTimeInterval(5)
        controller.prepareForPresentation(initialMode: .emoji)
        XCTAssertEqual(controller.mode, .emoji)
        XCTAssertEqual(controller.query, "arrow")
        XCTAssertTrue(controller.shouldSelectAllOnPresent)
        controller.noteDismissed()

        currentTime = currentTime.addingTimeInterval(2)
        controller.prepareForPresentation(initialMode: .all)
        XCTAssertEqual(controller.mode, .all)
        XCTAssertEqual(controller.query, "")
        XCTAssertFalse(controller.shouldSelectAllOnPresent)
        controller.setQuery("safari")
        controller.noteDismissed()

        currentTime = currentTime.addingTimeInterval(2)
        controller.prepareForPresentation(initialMode: .emoji)
        XCTAssertEqual(controller.mode, .emoji)
        XCTAssertEqual(controller.query, "")
        XCTAssertTrue(controller.shouldSelectAllOnPresent)
        controller.setQuery("fire")
        controller.noteDismissed()

        currentTime = currentTime.addingTimeInterval(11)
        controller.prepareForPresentation(initialMode: .emoji)
        XCTAssertEqual(controller.query, "")
        XCTAssertTrue(controller.shouldSelectAllOnPresent)
    }

    func testEmojiGridTwoDimensionalNavigationAcrossSections() {
        frecencyStore.recordPick(itemID: LauncherEmojiEntry.makeID(for: "🔥"), kind: .emoji, rawQuery: "")
        frecencyStore.recordPick(itemID: LauncherEmojiEntry.makeID(for: "⌘"), kind: .emoji, rawQuery: "")

        let controller = makeController()
        controller.prepareForPresentation(initialMode: .emoji)

        XCTAssertEqual(controller.emojiSections.first?.id, "frequent")
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 0, section: 0))

        controller.moveEmojiLeft()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 0, section: 0))

        controller.moveEmojiRight()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 1, section: 0))
        controller.moveEmojiRight()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 0, section: 1))

        controller.moveEmojiLeft()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 1, section: 0))

        controller.moveEmojiDown()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 1, section: 1))

        controller.selectEmoji(at: IndexPath(item: 7, section: 1))
        controller.moveEmojiDown()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 12, section: 1))

        controller.moveEmojiDown()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 1, section: 2))

        controller.moveEmojiUp()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 11, section: 1))

        controller.moveEmojiUp()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 1, section: 1))

        controller.moveEmojiUp()
        XCTAssertEqual(controller.selectedEmojiIndexPath, IndexPath(item: 1, section: 0))

        controller.setEmojiCategory(.symbols)
        XCTAssertEqual(controller.emojiSections.count, 1)
        XCTAssertEqual(controller.selectedEmojiEntry?.baseGlyph, "⌘")
    }

    func testEmojiReturnInsertsWithSkinToneRecordsFrecencyAndCommandReturnCopies() async {
        emojiSkinTone = .medium
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .emoji)

        controller.setQuery("cmd")
        XCTAssertEqual(controller.selectedEmojiEntry?.baseGlyph, "⌘")
        controller.enterPressed()
        XCTAssertEqual(unicodeSender.sent, ["⌘"])
        XCTAssertTrue(emojiCopiedTexts.isEmpty)
        XCTAssertEqual(panelCloseCount, 1)

        controller.prepareForPresentation(initialMode: .emoji)
        controller.setQuery("ok")
        XCTAssertEqual(controller.selectedEmojiEntry?.baseGlyph, "👍")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            emojiPasteboard.onPaste = { continuation.resume() }
            controller.enterPressed()
        }
        XCTAssertEqual(emojiPasteboard.pasted.map(\.value), ["👍🏽"])
        XCTAssertTrue(emojiCopiedTexts.isEmpty)
        XCTAssertEqual(panelCloseCount, 2)

        controller.prepareForPresentation(initialMode: .emoji)
        XCTAssertEqual(controller.emojiSections.first?.id, "frequent")
        let frequentGlyphs = controller.emojiSections.first?.entries.map(\.baseGlyph) ?? []
        XCTAssertTrue(frequentGlyphs.contains("👍"))
        XCTAssertTrue(frequentGlyphs.contains("⌘"))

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

        controller.executeActionMenuItem(at: 2)
        XCTAssertEqual(copiedTexts, ["Thumbs Up"])

        controller.prepareForPresentation(initialMode: .emoji)
        controller.setQuery("thumbs")
        controller.toggleActionMenu()
        controller.executeActionMenuItem(at: 3)
        XCTAssertEqual(copiedTexts.last, "U+1F44D")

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
        XCTAssertEqual(emojiPasteboard.pasted.map(\.value), ["👍🏿"])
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
}
