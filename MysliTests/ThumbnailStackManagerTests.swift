import XCTest
@testable import Mysli

@MainActor
final class ThumbnailStackManagerTests: XCTestCase {
    var fakeStore: FakeImageStore!
    var sut: ThumbnailStackManager!
    private var shownDeleteFailures: [String] = []

    override func setUp() {
        super.setUp()
        fakeStore = FakeImageStore()
        shownDeleteFailures = []
        sut = ThumbnailStackManager(store: fakeStore,
                                    alertDeleteFailure: { [unowned self] in shownDeleteFailures.append($0.localizedDescription) },
                                    reduceMotion: { true })
    }

    override func tearDown() {
        sut?.closeAll()
        sut = nil
        super.tearDown()
    }

    private func makeResult(name: String = "a.png") -> CaptureResult {
        let cg = MockScreenCapture.makeImage(width: 8, height: 6)
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        return CaptureResult(image: image, fileURL: URL(fileURLWithPath: "/tmp/mysli-test/\(name)"))
    }

    private func add(_ result: CaptureResult) {
        let screen = ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                    visibleFrame: CGRect(x: 0, y: 25, width: 1440, height: 875))
        sut.add(image: result.image, result: result, screen: screen, duration: 0)
    }

    // MARK: - add()

    func testAddInsertsNewestFirst() {
        let first = makeResult(name: "first.png")
        let second = makeResult(name: "second.png")

        add(first)
        add(second)

        XCTAssertEqual(sut.entries.map { $0.result.fileURL }, [second.fileURL, first.fileURL])
    }

    func testStackCapsAtFiveAndDropsOldest() {
        let results = (0..<6).map { makeResult(name: "\($0).png") }
        results.forEach(add)

        XCTAssertEqual(sut.entries.count, 5)
        XCTAssertFalse(sut.entries.contains { $0.result.fileURL == results[0].fileURL })
        XCTAssertEqual(sut.entries.first?.result.fileURL, results[5].fileURL)
    }

    func testTallCaptureStaysInsideVisibleFrameAndRightAligned() {
        let cg = MockScreenCapture.makeImage(width: 4, height: 1000)
        let tall = CaptureResult(image: NSImage(cgImage: cg, size: NSSize(width: 4, height: 1000)),
                                 fileURL: URL(fileURLWithPath: "/tmp/mysli-test/tall.png"))
        let visible = CGRect(x: 0, y: 25, width: 1440, height: 875)

        add(makeResult(name: "wide.png"))
        add(tall)

        let padding = ThumbnailPanel.padding
        for entry in sut.entries {
            let frame = entry.panel.frame
            XCTAssertTrue(visible.insetBy(dx: padding, dy: padding).contains(frame), "\(frame)")
            XCTAssertEqual(frame.maxX, visible.maxX - padding)
        }
    }

    func testStackOfTallCapturesFitsTheVisibleFrameAndGrowsBackWhenThereIsRoom() {
        let cg = MockScreenCapture.makeImage(width: 20, height: 100)
        let visible = CGRect(x: 0, y: 25, width: 1440, height: 875)
        for index in 0..<5 {
            add(CaptureResult(image: NSImage(cgImage: cg, size: NSSize(width: 200, height: 1000)),
                              fileURL: URL(fileURLWithPath: "/tmp/mysli-test/tall-\(index).png")))
        }

        let padding = ThumbnailPanel.padding
        for entry in sut.entries {
            XCTAssertTrue(visible.insetBy(dx: padding, dy: padding).contains(entry.panel.frame), "\(entry.panel.frame)")
        }
        for (upper, lower) in zip(sut.entries, sut.entries.dropFirst()) {
            XCTAssertEqual(upper.panel.frame.minY - lower.panel.frame.maxY, ThumbnailPanel.gap, accuracy: 0.5)
        }

        while sut.entries.count > 1 { sut.remove(panel: sut.entries[0].panel) }
        XCTAssertEqual(sut.entries[0].panel.frame.height, ThumbnailPanel.maxImageHeight)
    }

    func testFittingATallCaptureKeepsAWideOneAtFullSize() {
        let tall = MockScreenCapture.makeImage(width: 200, height: 1000)
        let wide = MockScreenCapture.makeImage(width: 200, height: 100)
        add(CaptureResult(image: NSImage(cgImage: wide, size: NSSize(width: 200, height: 100)),
                          fileURL: URL(fileURLWithPath: "/tmp/mysli-test/wide.png")))
        for index in 0..<4 {
            add(CaptureResult(image: NSImage(cgImage: tall, size: NSSize(width: 200, height: 1000)),
                              fileURL: URL(fileURLWithPath: "/tmp/mysli-test/tall-\(index).png")))
        }

        XCTAssertEqual(sut.entries.last?.panel.frame.size, NSSize(width: 200, height: 100))
        // (875 - 2 * 16 - 4 * 36 - 100) / 4
        XCTAssertEqual(sut.entries[0].panel.frame.height, 149, accuracy: 1)
    }

    // MARK: - remove()

    func testRemovePanelRemovesItsEntry() {
        add(makeResult(name: "keep.png"))
        add(makeResult(name: "drop.png"))

        sut.remove(panel: sut.entries[0].panel)

        XCTAssertEqual(sut.entries.count, 1)
        XCTAssertEqual(sut.entries[0].result.fileURL.lastPathComponent, "keep.png")
    }

    // MARK: - combine()

    func testCombinePassesOlderImageAsTopAndReplacesBothEntries() {
        let older = makeResult(name: "older.png")
        let newer = makeResult(name: "newer.png")
        add(older)
        add(newer)

        let combinedResult = makeResult(name: "combined.png")
        fakeStore.combinedResultToReturn = combinedResult

        sut.combine(upperIndex: 0, lowerIndex: 1)

        XCTAssertEqual(fakeStore.combinedCalls.count, 1)
        XCTAssertTrue(fakeStore.combinedCalls[0].top === older.image, "chronologically older capture goes on top")
        XCTAssertTrue(fakeStore.combinedCalls[0].bottom === newer.image)
        XCTAssertEqual(sut.entries.count, 1)
        XCTAssertEqual(sut.entries[0].result.fileURL, combinedResult.fileURL)
    }

    func testCombineKeepsEntriesWhenStoreFails() {
        add(makeResult(name: "a.png"))
        add(makeResult(name: "b.png"))
        fakeStore.combinedResultToReturn = nil

        sut.combine(upperIndex: 0, lowerIndex: 1)

        XCTAssertEqual(sut.entries.count, 2)
    }

    func testCombineIgnoresOutOfRangeIndices() {
        add(makeResult(name: "only.png"))

        sut.combine(upperIndex: 0, lowerIndex: 1)

        XCTAssertTrue(fakeStore.combinedCalls.isEmpty)
        XCTAssertEqual(sut.entries.count, 1)
    }

    // MARK: - Panel callbacks

    func testDismissCallbackRemovesPanel() {
        add(makeResult())

        sut.entries[0].panel.onDismiss?()

        XCTAssertTrue(sut.entries.isEmpty)
    }

    func testDeleteCallbackDeletesStoredFileAndRemovesPanel() {
        let result = makeResult(name: "deleted.png")
        add(result)

        sut.entries[0].panel.onDelete?()

        XCTAssertEqual(fakeStore.deletedURLs, [result.fileURL])
        XCTAssertTrue(sut.entries.isEmpty)
    }

    func testFailedDeleteKeepsTheThumbnailAndShowsTheReason() {
        add(makeResult())
        fakeStore.deleteError = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "The volume has no Trash."])

        sut.entries[0].panel.onDelete?()

        XCTAssertEqual(shownDeleteFailures, ["The volume has no Trash."])
        XCTAssertEqual(sut.entries.count, 1)
    }

    func testEditCallbackNotifiesOwnerAndRemovesPanel() {
        let result = makeResult(name: "edited.png")
        add(result)
        let expectedFrame = sut.entries[0].panel.frame
        var edited: CaptureResult?
        var editedFrame: NSRect?
        sut.onEdit = { capture, frame in
            edited = capture
            editedFrame = frame
        }

        sut.entries[0].panel.onEdit?()

        XCTAssertEqual(edited?.fileURL, result.fileURL)
        XCTAssertEqual(editedFrame, expectedFrame)
        XCTAssertTrue(sut.entries.isEmpty)
    }

    func testAttachToMeetingButtonFollowsRecordingState() {
        add(makeResult(name: "first.png"))
        XCTAssertTrue(sut.entries[0].panel.attachButton.isHidden)

        sut.setCanAttachToMeeting(true)
        XCTAssertFalse(sut.entries[0].panel.attachButton.isHidden)

        add(makeResult(name: "second.png"))
        XCTAssertFalse(sut.entries[0].panel.attachButton.isHidden)

        let combined = makeResult(name: "combined.png")
        fakeStore.combinedResultToReturn = combined
        sut.combine(upperIndex: 0, lowerIndex: 1)
        XCTAssertFalse(sut.entries[0].panel.attachButton.isHidden)

        sut.setCanAttachToMeeting(false)
        XCTAssertTrue(sut.entries[0].panel.attachButton.isHidden)
    }

    func testAttachToMeetingCallbackRemovesPanelOnlyWhenAccepted() {
        let result = makeResult(name: "slide.png")
        sut.setCanAttachToMeeting(true)
        add(result)

        let thumbnailFrame = sut.entries[0].panel.frame
        var attached: [URL] = []
        var sourceFrames: [NSRect] = []
        sut.onAttachToMeeting = { capture, sourceFrame in
            attached.append(capture.fileURL)
            sourceFrames.append(sourceFrame)
            return false
        }
        sut.entries[0].panel.attachToMeeting()
        XCTAssertEqual(attached, [result.fileURL])
        XCTAssertEqual(sut.entries.count, 1, "failed attach keeps the thumbnail visible")

        sut.onAttachToMeeting = { capture, sourceFrame in
            attached.append(capture.fileURL)
            sourceFrames.append(sourceFrame)
            return true
        }
        sut.entries[0].panel.attachToMeeting()
        XCTAssertEqual(attached, [result.fileURL, result.fileURL])
        XCTAssertEqual(sourceFrames, [thumbnailFrame, thumbnailFrame])
        XCTAssertTrue(sut.entries.isEmpty)
    }

    // MARK: - activeWindowIDs

    func testActiveWindowIDsTracksPanelsAndCombineButtons() {
        XCTAssertTrue(sut.activeWindowIDs.isEmpty)

        add(makeResult(name: "first.png"))
        let firstPanelID = CGWindowID(sut.entries[0].panel.windowNumber)
        XCTAssertEqual(sut.activeWindowIDs, [firstPanelID])

        add(makeResult(name: "second.png"))
        let secondPanelID = CGWindowID(sut.entries[0].panel.windowNumber)
        let twoEntryIDs = sut.activeWindowIDs
        XCTAssertEqual(twoEntryIDs.count, 3, "two thumbnail panels plus one Combine button")
        XCTAssertTrue(twoEntryIDs.isSuperset(of: [firstPanelID, secondPanelID]))

        sut.remove(panel: sut.entries[0].panel)
        XCTAssertEqual(sut.activeWindowIDs, [firstPanelID])

        sut.remove(panel: sut.entries[0].panel)
        XCTAssertTrue(sut.activeWindowIDs.isEmpty)
    }

    #if DEBUG
    /// Writes PNGs of one thumbnail and of a stack, in light and dark, when MYSLI_THUMBNAIL_SNAPSHOTS
    /// names a folder:
    ///
    ///     TEST_RUNNER_MYSLI_THUMBNAIL_SNAPSHOTS="$HOME/thumbnail-snapshots" xcodebuild -project Mysli.xcodeproj \
    ///         -scheme Mysli test -only-testing:MysliTests/ThumbnailStackManagerTests/testWritesAPictureOfOneThumbnailAndAStack
    @MainActor
    func testWritesAPictureOfOneThumbnailAndAStack() throws {
        let folder = try pictureFolder("MYSLI_THUMBNAIL_SNAPSHOTS",
                                       skipMessage: "Set MYSLI_THUMBNAIL_SNAPSHOTS to a folder to write pictures of the screenshot thumbnails.")
        // Each thumbnail and each Combine button is its own window, so the picture puts their
        // content views together at their screen positions.
        func snap(_ name: String) throws {
            let panels: [NSWindow] = sut.entries.map(\.panel)
            let stack = panels.dropFirst().reduce(panels[0].frame) { $0.union($1.frame) }
            let buttons = NSApp.windows.filter { $0 is CombineButton && $0.isVisible && stack.contains($0.frame) }
            let margin: CGFloat = 24
            let parts = try (panels + buttons).map { window in
                (view: try XCTUnwrap(window.contentView),
                 origin: NSPoint(x: window.frame.minX - stack.minX + margin, y: window.frame.minY - stack.minY + margin))
            }
            try writePictures(of: parts, size: NSSize(width: stack.width + 2 * margin, height: stack.height + 2 * margin),
                              backdrop: pictureDesktop, named: name, in: folder)
        }
        let image = CapturePreview.sampleImage()
        func capture(_ name: String) -> CaptureResult {
            CaptureResult(image: image, fileURL: URL(fileURLWithPath: "/tmp/mysli-test/\(name)"))
        }

        add(capture("first.png"))
        try snap("01-one")
        add(capture("second.png"))
        add(capture("third.png"))
        try snap("02-stack")

        let newest = try XCTUnwrap(sut.entries.first?.panel.contentView)
        let trash = try XCTUnwrap(newest.subviews.compactMap { $0 as? NSButton }
            .first { $0.image?.accessibilityDescription == "Delete" })
        trash.mouseEntered(with: try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)))
        try snap("03-delete-hover")
    }
    #endif
}
