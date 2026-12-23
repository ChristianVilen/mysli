import XCTest
@testable import Mysli

@MainActor
final class ClipboardHistoryControllerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private var pasteboard: FakePasteboard!
    private var keystrokeSender: FakeKeystrokeSender!
    private var pollTimer: FakePollTimer!
    private var controller: ClipboardHistoryController!

    override func setUp() {
        super.setUp()
        pasteboard = FakePasteboard()
        keystrokeSender = FakeKeystrokeSender()
        pollTimer = FakePollTimer()
        controller = ClipboardHistoryController(
            reader: pasteboard,
            writer: pasteboard,
            keystrokes: keystrokeSender,
            delay: { $0() },
            startPollTimer: pollTimer.start
        )
    }

    override func tearDown() {
        controller.disable()
        super.tearDown()
    }

    private func text(_ plain: String, rtf: Data? = nil) -> ClipboardItem {
        .text(plain: plain, rtf: rtf, html: nil, copiedAt: t0)
    }

    /// Scripts the fake pasteboard the way a real copy would: new content,
    /// and a bumped change count for the next poll to notice.
    private func copyToPasteboard(_ item: ClipboardItem) {
        pasteboard.currentItem = item
        pasteboard.changeCount += 1
    }

    // MARK: - Polling

    func testPollWithNewChangeCountAddsItem() {
        controller.enable()
        copyToPasteboard(text("hello"))

        controller.pollNow()

        XCTAssertEqual(controller.visibleItems.map(\.contentHash), [text("hello").contentHash])
    }

    func testPollWithSameChangeCountReadsNothing() {
        controller.enable()

        controller.pollNow() // no copy happened since enable(); change count unchanged

        XCTAssertEqual(pasteboard.readCount, 0)
        XCTAssertTrue(controller.visibleItems.isEmpty)
    }

    func testPollSkipsWhenReaderReturnsNil() {
        controller.enable()
        pasteboard.currentItem = nil
        pasteboard.changeCount += 1 // changed, but marked/oversized — reader returns nil

        controller.pollNow()

        XCTAssertEqual(pasteboard.readCount, 1, "the reader must still be asked, even though it has nothing usable")
        XCTAssertTrue(controller.visibleItems.isEmpty)
    }

    func testMarkedCopyThatLandsDuringTheReadIsNeverRecorded() {
        controller.enable()
        copyToPasteboard(text("before"))
        let secret = text("hunter2")
        let pasteboard = self.pasteboard!
        pasteboard.duringRead = {
            pasteboard.duringRead = nil
            pasteboard.currentItem = secret
            pasteboard.hasOptOutMarker = true
            pasteboard.changeCount += 1
        }

        controller.pollNow()
        controller.pollNow()

        XCTAssertEqual(pasteboard.readCount, 2, "the next poll must look at the content that changed during the read")
        XCTAssertFalse(controller.visibleItems.contains { $0.contentHash == secret.contentHash })
    }

    func testReadIsDroppedWhenAMarkerArrivesDuringItWithoutANewChangeCount() {
        controller.enable()
        copyToPasteboard(text("hunter2"))
        let pasteboard = self.pasteboard!
        pasteboard.duringRead = { pasteboard.hasOptOutMarker = true }

        controller.pollNow()

        XCTAssertTrue(controller.visibleItems.isEmpty)
    }

    func testMarkerThatArrivesAfterThePollRemovesOnlyThatCopy() {
        controller.enable()
        let older = text("older")
        copyToPasteboard(older)
        controller.pollNow()
        copyToPasteboard(text("hunter2"))
        controller.pollNow()

        pasteboard.hasOptOutMarker = true // same change count: the writer added its marker in a later call
        controller.pollNow()

        XCTAssertEqual(controller.visibleItems.map(\.contentHash), [older.contentHash])
    }

    func testMarkedLaterCopyLeavesTheRecordedItem() {
        controller.enable()
        let item = text("hello")
        copyToPasteboard(item)
        controller.pollNow()

        pasteboard.currentItem = nil
        pasteboard.hasOptOutMarker = true
        pasteboard.changeCount += 1
        controller.pollNow()
        controller.pollNow()

        XCTAssertEqual(controller.visibleItems.map(\.contentHash), [item.contentHash])
    }

    func testPasteMovesItemToTopPreservingRichFlavors() {
        controller.enable()
        let rich = text("rich", rtf: Data([0x01]))
        copyToPasteboard(rich)
        controller.pollNow()
        let plain = text("plain")
        copyToPasteboard(plain)
        controller.pollNow()
        // Newest first: [plain, rich]. Select "rich" — row 1, NOT already on
        // top — so a real move is the only way to pass this.
        controller.moveSelectionDown()

        controller.enterPressed() // rich has flavors -> chooser
        controller.enterPressed() // confirms the chooser; index 0 = without formatting

        // Even though the paste itself carried no formatting, the item
        // stored in history must keep the RTF it was copied with — so the
        // chooser still offers it next time this row is pasted.
        XCTAssertEqual(controller.visibleItems.map(\.contentHash), [rich.contentHash, plain.contentHash])
        XCTAssertTrue(controller.visibleItems[0].hasRichFlavors)
    }

    func testOwnPasteWriteIsNotRecordedByNextPoll() {
        controller.enable()
        let item = text("hello")
        copyToPasteboard(item)
        controller.pollNow()
        let readCountBeforePaste = pasteboard.readCount

        controller.enterPressed() // plain text -> pastes immediately, bumping changeCount
        controller.pollNow() // must not treat our own write as new incoming content

        XCTAssertEqual(pasteboard.readCount, readCountBeforePaste, "self-write suppression should skip the read entirely")
        XCTAssertEqual(controller.visibleItems.map(\.contentHash), [item.contentHash])
    }

    func testInitBaselineIgnoresPreExistingPasteboardContent() {
        let preloaded = FakePasteboard()
        preloaded.currentItem = text("already there before launch")
        preloaded.changeCount = 5
        let freshController = ClipboardHistoryController(
            reader: preloaded,
            writer: preloaded,
            keystrokes: keystrokeSender,
            delay: { $0() },
            startPollTimer: { _ in {} }
        )

        freshController.enable()
        freshController.pollNow()

        XCTAssertTrue(freshController.visibleItems.isEmpty)
        freshController.disable()
    }

    // MARK: - Texts that Mysli keeps

    func testKeepMakesTheTextTheNewestItemOnceAndLeavesTheWaitingCopyToThePoll() {
        controller.enable()
        var listChanges = 0
        controller.onListChanged = { listChanges += 1 }
        copyToPasteboard(text("copied"))

        XCTAssertTrue(controller.keep("dictated"))
        XCTAssertEqual(controller.visibleItems.map(\.previewLabel), ["dictated"])
        XCTAssertEqual(listChanges, 1)

        controller.pollNow()
        XCTAssertEqual(controller.visibleItems.map(\.previewLabel), ["copied", "dictated"])

        XCTAssertTrue(controller.keep("dictated"))
        XCTAssertEqual(controller.visibleItems.map(\.previewLabel), ["dictated", "copied"])
        XCTAssertTrue(pasteboard.writes.isEmpty)
    }

    func testKeepRefusesATextThatTheHistoryDoesNotTakeAndEveryTextWhileOff() {
        XCTAssertFalse(controller.keep("dictated"))
        controller.enable()
        XCTAssertFalse(controller.hasHistory)

        XCTAssertFalse(controller.keep("\n"))
        XCTAssertFalse(controller.hasHistory)
    }

    func testAKeptTextThatTheUserRemovesDoesNotComeBack() {
        controller.enable()
        _ = controller.keep("dictated")
        XCTAssertTrue(controller.hasHistory)

        controller.removeItem(hash: text("dictated").contentHash)
        controller.pollNow()

        XCTAssertFalse(controller.hasHistory)
    }

    // MARK: - Enable / disable

    func testEnableStartsInjectedPollTimerAndDisableCancelsIt() {
        XCTAssertFalse(pollTimer.isRunning)

        controller.enable()
        XCTAssertTrue(pollTimer.isRunning)
        XCTAssertEqual(pollTimer.startCount, 1)

        copyToPasteboard(text("ticked"))
        pollTimer.fire()
        XCTAssertEqual(controller.visibleItems.map(\.previewLabel), ["ticked"])

        controller.disable()
        XCTAssertFalse(pollTimer.isRunning)
        XCTAssertEqual(pollTimer.cancelCount, 1)
    }

    func testDisableStopsPollingAndClearsHistory() {
        controller.enable()
        copyToPasteboard(text("hello"))
        controller.pollNow()
        XCTAssertEqual(controller.visibleItems.count, 1)

        controller.disable()
        XCTAssertTrue(controller.visibleItems.isEmpty)

        // A poll tick that fires after disable (e.g. the real timer racing
        // with the toggle) must not resurrect anything.
        copyToPasteboard(text("late"))
        controller.pollNow()
        XCTAssertTrue(controller.visibleItems.isEmpty)
    }

    func testEnableResumesPolling() {
        controller.enable()
        controller.disable()

        controller.enable()
        copyToPasteboard(text("hello"))
        controller.pollNow()

        XCTAssertEqual(controller.visibleItems.count, 1)
    }

    func testEnableRebaselinesSoChangesWhileDisabledAreNotRecorded() {
        controller.enable()
        controller.disable()

        // A copy happens while the feature is off — enable() must adopt
        // this as the new baseline rather than treating it as "new since
        // the old baseline."
        copyToPasteboard(text("copied while disabled"))

        controller.enable()
        controller.pollNow()

        XCTAssertTrue(controller.visibleItems.isEmpty)
    }

    // MARK: - Paste hand-off

    func testEnterOnPlainTextPastesImmediately() {
        controller.enable()
        let item = text("hello")
        copyToPasteboard(item)
        controller.pollNow()

        controller.enterPressed()

        XCTAssertEqual(pasteboard.writes.count, 1)
        XCTAssertEqual(pasteboard.writes[0].item.contentHash, item.contentHash)
        XCTAssertFalse(pasteboard.writes[0].withFormatting)
    }

    func testEnterOnRichTextEntersChooserMode() {
        controller.enable()
        let item = text("rich", rtf: Data([0x01]))
        copyToPasteboard(item)
        controller.pollNow()

        controller.enterPressed()

        XCTAssertEqual(controller.mode, .chooser(item: item))
        XCTAssertEqual(controller.selectionIndex, 0, "without formatting is pre-selected")
        XCTAssertTrue(pasteboard.writes.isEmpty)
        XCTAssertEqual(keystrokeSender.sendCount, 0)
    }

    func testChooserFirstOptionPastesWithoutFormatting() {
        controller.enable()
        let item = text("rich", rtf: Data([0x01]))
        copyToPasteboard(item)
        controller.pollNow()
        controller.enterPressed() // enters chooser, index 0 pre-selected

        controller.enterPressed()

        XCTAssertEqual(pasteboard.writes.count, 1)
        XCTAssertFalse(pasteboard.writes[0].withFormatting)
        XCTAssertEqual(keystrokeSender.sendCount, 1)
        XCTAssertEqual(controller.mode, .list)
    }

    func testAPasteWithoutThePermissionIsReportedAndLeavesTheItemOnTheClipboard() {
        keystrokeSender.failure = CGEventKeystrokeSender.Failure.notAllowed
        var reports = 0
        controller.onPasteNotAllowed = { reports += 1 }
        controller.enable()
        copyToPasteboard(text("hello"))
        controller.pollNow()

        controller.enterPressed()

        XCTAssertEqual(reports, 1)
        XCTAssertEqual(pasteboard.writes.count, 1)
    }

    func testEnterInChooserConfirmsSelection() {
        controller.enable()
        let item = text("rich", rtf: Data([0x01]))
        copyToPasteboard(item)
        controller.pollNow()
        controller.enterPressed() // enters chooser, index 0 pre-selected
        controller.moveSelectionDown() // index -> 1 ("with formatting")

        controller.enterPressed() // panel forwards Enter blindly — must confirm, not re-open

        XCTAssertEqual(pasteboard.writes.count, 1)
        XCTAssertTrue(pasteboard.writes[0].withFormatting)
        XCTAssertEqual(keystrokeSender.sendCount, 1)
        XCTAssertEqual(controller.mode, .list)
    }

    func testEscInChooserReturnsToList() {
        controller.enable()
        let item = text("rich", rtf: Data([0x01]))
        copyToPasteboard(item)
        controller.pollNow()
        controller.enterPressed()

        controller.escPressed()

        XCTAssertEqual(controller.mode, .list)
        XCTAssertTrue(pasteboard.writes.isEmpty, "esc must not paste")
    }

    func testEscInChooserClampsRestoredSelectionAfterItemsWereRemoved() {
        controller.enable()
        let rich = text("rich", rtf: Data([0x01]))
        copyToPasteboard(rich)
        controller.pollNow()
        let b = text("b")
        copyToPasteboard(b)
        controller.pollNow()
        let a = text("a")
        copyToPasteboard(a)
        controller.pollNow()
        // Newest first: [a, b, rich]. Select "rich" (index 2) and open the chooser.
        controller.moveSelectionDown()
        controller.moveSelectionDown()
        controller.enterPressed()
        XCTAssertTrue(controller.mode.isChooser)

        // While the chooser is open, the other two rows disappear (e.g.
        // their screenshots got deleted), leaving only the chooser's item.
        controller.removeItem(hash: a.contentHash)
        controller.removeItem(hash: b.contentHash)
        XCTAssertEqual(controller.visibleItems.count, 1)

        controller.escPressed()

        XCTAssertEqual(controller.mode, .list)
        XCTAssertEqual(controller.selectionIndex, 0, "the stale saved index (2) must clamp to the last valid row")
    }

    func testDelayedMarkerWhileChooserIsOpenExitsChooserAndBlocksRepaste() {
        controller.enable()
        let secret = text("hunter2", rtf: Data([0x01]))
        copyToPasteboard(secret)
        controller.pollNow()
        controller.enterPressed()
        XCTAssertEqual(controller.mode, .chooser(item: secret))

        var listChanges = 0
        controller.onListChanged = { listChanges += 1 }

        // Writer adds its concealed marker right after the content under the same changeCount.
        pasteboard.hasOptOutMarker = true
        controller.pollNow()

        XCTAssertEqual(controller.mode, .list)
        XCTAssertTrue(controller.visibleItems.isEmpty)
        XCTAssertNil(controller.selectedItem)
        XCTAssertEqual(listChanges, 1)

        // Pressing Return after removal must neither write nor re-add the concealed item.
        controller.enterPressed()
        XCTAssertTrue(pasteboard.writes.isEmpty)
        XCTAssertFalse(controller.hasHistory)
    }

    func testRemovingChosenItemRestoresClampedListSelection() {
        controller.enable()
        let chosen = text("chosen", rtf: Data([0x01]))
        copyToPasteboard(chosen)
        controller.pollNow()
        let middle = text("middle")
        copyToPasteboard(middle)
        controller.pollNow()
        let newest = text("newest")
        copyToPasteboard(newest)
        controller.pollNow()
        // Newest first: [newest, middle, chosen]. Select index 2 ("chosen") and open chooser.
        controller.selectRow(2)
        controller.enterPressed()
        XCTAssertEqual(controller.mode, .chooser(item: chosen))

        controller.removeItem(hash: chosen.contentHash)

        XCTAssertEqual(controller.mode, .list)
        XCTAssertEqual(controller.visibleItems.map(\.previewLabel), ["newest", "middle"])
        XCTAssertEqual(controller.selectionIndex, 1)
        XCTAssertEqual(controller.selectedItem?.contentHash, middle.contentHash)
    }

    func testEscInListFiresPanelShouldClose() {
        var closed = false
        var willPaste = false
        controller.onPanelShouldClose = { closed = true }
        controller.onWillPaste = { willPaste = true }

        controller.escPressed()

        XCTAssertTrue(closed)
        XCTAssertFalse(willPaste)
    }

    func testPasteClosesThenWritesThenSendsKeystrokeAfterDelay() {
        var events: [String] = []
        pasteboard.onWrite = { events.append("write") }
        var capturedWork: (() -> Void)?
        let localController = ClipboardHistoryController(
            reader: pasteboard,
            writer: pasteboard,
            keystrokes: keystrokeSender,
            delay: { work in
                events.append("delay")
                capturedWork = work
            },
            startPollTimer: { _ in {} }
        )
        localController.onWillPaste = { events.append("willPaste") }
        localController.onPanelShouldClose = { events.append("close") }
        localController.enable()
        let item = text("hello")
        copyToPasteboard(item)
        localController.pollNow()

        localController.enterPressed()

        XCTAssertEqual(events, ["willPaste", "close", "write", "delay"])
        XCTAssertEqual(keystrokeSender.sendCount, 0, "the keystroke must wait for the captured work to run")

        capturedWork?()

        XCTAssertEqual(keystrokeSender.sendCount, 1)
        localController.disable()
    }

    // MARK: - onListChanged

    func testOnListChangedFiresAfterPollAddsItem() {
        controller.enable()
        copyToPasteboard(text("hello"))
        var fired = false
        controller.onListChanged = { fired = true }

        controller.pollNow()

        XCTAssertTrue(fired)
    }

    func testMoveSelectionDownFiresOnlySelectionChanged() {
        controller.enable()
        copyToPasteboard(text("a"))
        controller.pollNow()
        copyToPasteboard(text("b"))
        controller.pollNow()
        var selectionFired = false
        var listFired = false
        controller.onSelectionChanged = { selectionFired = true }
        controller.onListChanged = { listFired = true }

        controller.moveSelectionDown()

        XCTAssertTrue(selectionFired)
        XCTAssertFalse(listFired, "a selection move must not reload the whole list")
    }

    func testOnListChangedFiresOnChooserEnterAndExit() {
        controller.enable()
        let item = text("rich", rtf: Data([0x01]))
        copyToPasteboard(item)
        controller.pollNow()
        var fireCount = 0
        controller.onListChanged = { fireCount += 1 }

        controller.enterPressed() // rich item -> enters chooser mode
        XCTAssertTrue(controller.mode.isChooser)
        XCTAssertEqual(fireCount, 1, "onListChanged must fire when entering chooser mode")

        controller.escPressed() // chooser -> list
        XCTAssertEqual(controller.mode, .list)
        XCTAssertEqual(fireCount, 2, "onListChanged must fire when leaving chooser mode via Esc")
    }

    // MARK: - Selection / filtering (pinning)

    func testMoveSelectionDownClampsAtListEnd() {
        controller.enable()
        copyToPasteboard(text("only"))
        controller.pollNow()

        controller.moveSelectionDown()
        controller.moveSelectionDown()

        XCTAssertEqual(controller.selectionIndex, 0)
    }

    func testMoveSelectionUpClampsAtZero() {
        controller.enable()
        copyToPasteboard(text("only"))
        controller.pollNow()

        controller.moveSelectionUp()

        XCTAssertEqual(controller.selectionIndex, 0)
    }

    func testSelectRowClampsAndFiresOnceInBothModes() {
        controller.enable()
        copyToPasteboard(text("a"))
        controller.pollNow()
        copyToPasteboard(text("rich", rtf: Data([0x01])))
        controller.pollNow()
        // Newest first: [rich, a].
        var fireCount = 0
        controller.onSelectionChanged = { fireCount += 1 }

        controller.selectRow(1)
        XCTAssertEqual(controller.selectionIndex, 1)
        XCTAssertEqual(fireCount, 1, "one callback per jump, not one per row crossed")

        // Past the end clamps to the last row.
        controller.selectRow(9)
        XCTAssertEqual(controller.selectionIndex, 1)
        XCTAssertEqual(fireCount, 2)

        // Below zero clamps to the top row.
        controller.selectRow(-3)
        XCTAssertEqual(controller.selectionIndex, 0)
        XCTAssertEqual(fireCount, 3)

        // A click lands on the chooser's rows the same way, clamped to the
        // two it has rather than to the history list's length.
        controller.enterPressed() // the rich item opens the chooser
        XCTAssertTrue(controller.mode.isChooser)

        controller.selectRow(1)
        XCTAssertEqual(controller.selectionIndex, 1)
        XCTAssertEqual(fireCount, 4)

        controller.selectRow(5)
        XCTAssertEqual(controller.selectionIndex, 1, "clamped to the chooser's last row")
        XCTAssertEqual(fireCount, 5)
    }

    func testSetSearchQueryIsIgnoredInChooserMode() {
        controller.enable()
        copyToPasteboard(text("rich", rtf: Data([0x01])))
        controller.pollNow()
        controller.enterPressed() // opens the chooser
        var fireCount = 0
        controller.onListChanged = { fireCount += 1 }

        controller.setSearchQuery("zzz")

        XCTAssertEqual(controller.searchQuery, "", "the chooser has nothing to filter")
        XCTAssertEqual(controller.selectionIndex, 0, "chooser selection stays where the chooser put it")
        XCTAssertEqual(fireCount, 0, "a no-op must not fire the change callback")
    }

    func testSetSearchQueryFiltersAndResetsSelection() {
        controller.enable()
        copyToPasteboard(text("apple pie"))
        controller.pollNow()
        copyToPasteboard(text("apple tart"))
        controller.pollNow()
        copyToPasteboard(text("banana"))
        controller.pollNow()
        // Newest first: [banana, apple tart, apple pie]. Select the third
        // row (below the top) before filtering.
        controller.moveSelectionDown()
        controller.moveSelectionDown()
        XCTAssertEqual(controller.selectionIndex, 2)

        controller.setSearchQuery("apple")

        // Two matches remain, so a plain clamp (max index 1) would only
        // pull the old index 2 down to 1 — proving the reset is an
        // explicit "back to the top," not just a side effect of clamping.
        XCTAssertEqual(controller.visibleItems.map(\.previewLabel), ["apple tart", "apple pie"])
        XCTAssertEqual(controller.selectionIndex, 0)
    }

    func testSelectedItemTracksListSelectionChooserAndEmptyState() {
        controller.enable()
        XCTAssertNil(controller.selectedItem)

        let older = text("older")
        let rich = text("rich", rtf: Data([0x01]))
        copyToPasteboard(older)
        controller.pollNow()
        copyToPasteboard(rich)
        controller.pollNow()

        XCTAssertEqual(controller.selectedItem?.contentHash, rich.contentHash)

        controller.moveSelectionDown()
        XCTAssertEqual(controller.selectedItem?.contentHash, older.contentHash)

        controller.moveSelectionUp()
        controller.enterPressed() // enters chooser for `rich`
        controller.moveSelectionDown() // chooser option 1 ("with formatting")
        XCTAssertEqual(controller.selectedItem?.contentHash, rich.contentHash)

        controller.escPressed()
        controller.setSearchQuery("no-match")
        XCTAssertNil(controller.selectedItem)
    }

    // MARK: - Presentation

    func testPrepareForPresentationResetsQuerySelectionAndMode() {
        controller.enable()
        copyToPasteboard(text("apple"))
        controller.pollNow()
        let richApple = text("apple rich", rtf: Data([0x01]))
        copyToPasteboard(richApple)
        controller.pollNow()
        copyToPasteboard(text("banana"))
        controller.pollNow()
        // Newest first: [banana, apple rich, apple].

        controller.setSearchQuery("apple") // -> [apple rich, apple], selection reset to 0
        controller.enterPressed() // "apple rich" has flavors -> chooser mode
        controller.moveSelectionDown() // chooser selection -> 1 ("with formatting")

        XCTAssertTrue(controller.mode.isChooser)
        XCTAssertEqual(controller.searchQuery, "apple")
        XCTAssertEqual(controller.selectionIndex, 1)

        controller.prepareForPresentation()

        XCTAssertEqual(controller.mode, .list)
        XCTAssertEqual(controller.searchQuery, "")
        XCTAssertEqual(controller.selectionIndex, 0)
        XCTAssertEqual(controller.visibleItems.map(\.previewLabel), ["banana", "apple rich", "apple"])
    }

    func testOpeningBeforeTheNextPollPastesTheNewestCopy() {
        controller.enable()
        copyToPasteboard(text("older"))
        controller.pollNow()
        let newest = text("newest")
        copyToPasteboard(newest)

        controller.prepareForPresentation()
        controller.enterPressed()

        XCTAssertEqual(pasteboard.writes.map(\.item.contentHash), [newest.contentHash])
    }

    #if DEBUG
    /// Writes one PNG per panel state, in light and dark, when MYSLI_CLIPBOARD_SNAPSHOTS names a folder:
    ///
    ///     TEST_RUNNER_MYSLI_CLIPBOARD_SNAPSHOTS="$HOME/clipboard-snapshots" xcodebuild -project Mysli.xcodeproj \
    ///         -scheme Mysli test -only-testing:MysliTests/ClipboardHistoryControllerTests/testWritesAPictureOfEachPanelState
    func testWritesAPictureOfEachPanelState() throws {
        let folder = try pictureFolder("MYSLI_CLIPBOARD_SNAPSHOTS",
                                       skipMessage: "Set MYSLI_CLIPBOARD_SNAPSHOTS to a folder to write pictures of the clipboard panel.")
        let decodes = HeldThumbnailDecodes()
        let panel = ClipboardPanel(controller: controller, screens: FakeScreens(),
                                   runThumbnailDecode: decodes.run, runPreviewDecode: decodes.run)
        defer { panel.close() }
        panel.bindController()
        let content = try XCTUnwrap(panel.contentView)
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        let field = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        func search(_ query: String) {
            field.stringValue = query
            panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
        func snap(_ name: String) throws { try writePictures(of: content, named: name, in: folder) }
        let sample = try XCTUnwrap(CapturePreview.sampleImage().cgImage(forProposedRect: nil, context: nil, hints: nil))
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: sample).representation(using: .png, properties: [:]))

        panel.reload()
        try snap("01-empty")
        controller.seedPreviewItems([
            .text(plain: "Weekly overview", html: Data("<strong>Weekly overview</strong>".utf8), copiedAt: t0),
            .image(png: png, pixelSize: CGSize(width: sample.width, height: sample.height), copiedAt: t0),
            text("Send the revised agenda on Thursday."),
            text("Notes from the planning call: ship the release on Monday after QA signs off, send the checklist "
                 + "to the pilot group, confirm the rollback steps with the on-call team, and move the retro to Friday."),
            text("Mira Lindqvist\nRelease manager"),
            text("https://example.com/agenda"),
        ])
        content.layoutSubtreeIfNeeded()
        for index in 0..<decodes.startedCount { decodes.finish(index) }
        try snap("02-history")
        search("invoice")
        try snap("03-search-no-result")
        search("")
        controller.enterPressed()
        try snap("04-paste-formatting")
    }
    #endif
}

/// Most chooser tests only care *that* the chooser is up, not which item it
/// holds — `mode` carries the item, so an equality check would have to name
/// it every time.
private extension ClipboardPanelMode {
    var isChooser: Bool {
        if case .chooser = self { return true }
        return false
    }
}

@MainActor
private final class FakePollTimer {
    private(set) var startCount = 0
    private(set) var cancelCount = 0
    private var activeTick: (id: Int, work: @MainActor () -> Void)?

    var isRunning: Bool { activeTick != nil }

    func start(_ tick: @escaping @MainActor () -> Void) -> () -> Void {
        startCount += 1
        let id = startCount
        activeTick = (id, tick)
        return { [weak self] in
            guard let self, self.activeTick?.id == id else { return }
            self.activeTick = nil
            self.cancelCount += 1
        }
    }

    func fire() {
        activeTick?.work()
    }
}
