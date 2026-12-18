import XCTest
@testable import Mysli

@MainActor
final class ClipboardPanelTests: XCTestCase {
    func testFinishedDecodeFillsOnlyTheRowOfItsOwnItem() throws {
        let pasteboard = FakePasteboard()
        let controller = ClipboardHistoryController(reader: pasteboard, writer: pasteboard,
                                                    keystrokes: FakeKeystrokeSender(), delay: { $0() },
                                                    startPollTimer: { _ in {} })
        let decodes = HeldThumbnailDecodes()
        let panel = ClipboardPanel(controller: controller, screens: FakeScreens(), runThumbnailDecode: decodes.run)
        defer { panel.close() }
        panel.bindController()
        controller.enable()
        defer { controller.disable() }
        func copy(_ item: ClipboardItem) {
            pasteboard.currentItem = item
            pasteboard.changeCount += 1
            controller.pollNow()
        }
        let table = try XCTUnwrap(descendants(of: try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTableView }.first)
        func thumbnail(row: Int) -> NSImage? {
            (table.view(atColumn: 0, row: row, makeIfNecessary: true) as? ClipboardHistoryCellView)?.thumbnail
        }
        // Each screenshot starts its decode when its row is first shown, so decode 0 is the older one.
        copy(.testImage(width: 4))
        XCTAssertNil(thumbnail(row: 0))
        copy(.testImage(width: 5))
        XCTAssertNil(thumbnail(row: 0))
        XCTAssertEqual(decodes.startedCount, 2)

        // A new copy moves both screenshots down one row while their decodes run.
        copy(.text(plain: "text", copiedAt: Date(timeIntervalSince1970: 0)))
        XCTAssertEqual((0..<3).compactMap { thumbnail(row: $0) }.count, 0)
        decodes.finish(0)

        XCTAssertNil(thumbnail(row: 0))
        XCTAssertNil(thumbnail(row: 1), "the newer screenshot's decode has not ended")
        XCTAssertNotNil(thumbnail(row: 2))
        XCTAssertEqual(decodes.startedCount, 2, "a reload does not start a second decode for the same item")
    }

    func testPreviewPaneFollowsSelectionAndClearsWhenEmptyOrDismissed() throws {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let pasteboard = FakePasteboard()
        let controller = ClipboardHistoryController(reader: pasteboard, writer: pasteboard,
                                                    keystrokes: FakeKeystrokeSender(), delay: { $0() },
                                                    startPollTimer: { _ in {} })
        let previewDecodes = HeldThumbnailDecodes()
        let panel = ClipboardPanel(
            controller: controller,
            screens: FakeScreens(),
            runThumbnailDecode: HeldThumbnailDecodes().run,
            runPreviewDecode: previewDecodes.run,
            now: { t0.addingTimeInterval(120) }
        )
        defer { panel.close() }
        panel.bindController()
        controller.enable()
        defer { controller.disable() }

        let preview = try XCTUnwrap(descendants(of: try XCTUnwrap(panel.contentView))
            .compactMap { $0 as? ClipboardPreviewView }.first)

        panel.reload()
        XCTAssertFalse(preview.isShowingContent)

        func copy(_ item: ClipboardItem) {
            pasteboard.currentItem = item
            pasteboard.changeCount += 1
            controller.pollNow()
        }

        let image = ClipboardItem.testImage(width: 6)
        let olderImage = ClipboardItem.testImage(width: 8)
        let rich = ClipboardItem.text(plain: "Line one\nLine two", html: Data("<b>Line one</b>".utf8), copiedAt: t0)
        copy(olderImage)
        copy(image)
        copy(rich)
        // Newest first: [rich, image, olderImage]. Row 0 (rich) is selected.
        XCTAssertEqual(preview.displayedText, "Line one\nLine two")
        XCTAssertNil(preview.displayedImage)
        XCTAssertTrue(preview.metadataText?.contains("Formatted") == true)
        XCTAssertTrue(preview.metadataText?.contains("2m ago") == true)

        // A stale preview decode finishing while another item is selected does not overwrite the preview.
        previewDecodes.finish(0)
        XCTAssertEqual(preview.displayedText, "Line one\nLine two")
        XCTAssertNil(preview.displayedImage)

        // Chooser mode keeps showing the item being decided on.
        controller.enterPressed()
        XCTAssertEqual(preview.displayedText, "Line one\nLine two")
        controller.escPressed()

        // Moving to the image row reuses the in-flight preview decode and fills it when done.
        controller.moveSelectionDown()
        XCTAssertNil(preview.displayedText)
        XCTAssertNil(preview.displayedImage)
        XCTAssertEqual(previewDecodes.startedCount, 2)
        previewDecodes.finish(1)
        XCTAssertNotNil(preview.displayedImage)
        XCTAssertTrue(preview.metadataText?.hasPrefix("6×4 · ") == true)

        // Filtering to no matches clears the preview pane.
        controller.setSearchQuery("no-such-item")
        XCTAssertFalse(preview.isShowingContent)

        // Clearing the filter restores the preview, and dismiss() clears it again.
        controller.setSearchQuery("")
        XCTAssertEqual(preview.displayedText, "Line one\nLine two")
        panel.dismiss()
        XCTAssertFalse(preview.isShowingContent)
    }

    func testSpringEntranceAnimatesScaleUnlessReduceMotionIsEnabled() throws {
        var reduced = false
        let pasteboard = FakePasteboard()
        let controller = ClipboardHistoryController(reader: pasteboard, writer: pasteboard,
                                                    keystrokes: FakeKeystrokeSender(), delay: { $0() },
                                                    startPollTimer: { _ in {} })
        let panel = ClipboardPanel(controller: controller, screens: FakeScreens(), reduceMotion: { reduced })
        defer { panel.close() }
        panel.bindController()

        panel.show()
        let layer = try XCTUnwrap(panel.contentView?.layer)
        XCTAssertTrue(layer.animation(forKey: ClipboardPanel.entranceScaleKey) is CASpringAnimation)

        panel.dismiss()
        XCTAssertNil(layer.animation(forKey: ClipboardPanel.entranceScaleKey))

        reduced = true
        panel.show()
        XCTAssertNil(layer.animation(forKey: ClipboardPanel.entranceScaleKey))
        XCTAssertEqual(panel.alphaValue, 1)
    }

    func testSelectionHighlightSlidesBetweenRowsAndHonorsReduceMotion() throws {
        var reduced = false
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let pasteboard = FakePasteboard()
        let controller = ClipboardHistoryController(reader: pasteboard, writer: pasteboard,
                                                    keystrokes: FakeKeystrokeSender(), delay: { $0() },
                                                    startPollTimer: { _ in {} })
        let panel = ClipboardPanel(controller: controller, screens: FakeScreens(), reduceMotion: { reduced })
        defer { panel.close() }
        panel.bindController()
        controller.enable()
        defer { controller.disable() }

        func copy(_ text: String) {
            pasteboard.currentItem = .text(plain: text, copiedAt: t0)
            pasteboard.changeCount += 1
            controller.pollNow()
        }

        copy("third")
        copy("second")
        copy("first")

        let content = try XCTUnwrap(panel.contentView)
        content.layoutSubtreeIfNeeded()
        panel.reload()

        let pill = try XCTUnwrap(descendants(of: content).compactMap { $0 as? ClipboardSelectionHighlightView }.first)
        XCTAssertFalse(pill.isHidden)
        XCTAssertNil(pill.layer?.animation(forKey: ClipboardSelectionHighlightView.slidePositionKey))
        let row0Origin = pill.frame.origin

        controller.moveSelectionDown()
        XCTAssertNotEqual(pill.frame.origin, row0Origin)
        XCTAssertTrue(pill.layer?.animation(forKey: ClipboardSelectionHighlightView.slidePositionKey) is CASpringAnimation)

        // Rapid pointer jump retargets cleanly with another spring animation.
        controller.selectRow(2)
        XCTAssertTrue(pill.layer?.animation(forKey: ClipboardSelectionHighlightView.slidePositionKey) is CASpringAnimation)

        // Reduce motion snaps the pill without adding a spring animation.
        reduced = true
        controller.moveSelectionUp()
        XCTAssertNil(pill.layer?.animation(forKey: ClipboardSelectionHighlightView.slidePositionKey))

        // No matches hides the pill; restoring matches snaps it back without sliding.
        reduced = false
        controller.setSearchQuery("no-such-item")
        XCTAssertTrue(pill.isHidden)
        controller.setSearchQuery("")
        XCTAssertFalse(pill.isHidden)
        XCTAssertNil(pill.layer?.animation(forKey: ClipboardSelectionHighlightView.slidePositionKey))
    }

    func testPreviewPaneCrossfadesWithNudgeAndFallsBackToCrossfadeOnlyUnderReduceMotion() throws {
        var reduced = false
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let preview = ClipboardPreviewView(frame: NSRect(x: 0, y: 0, width: 380, height: 360),
                                           reduceMotion: { reduced })
        preview.layoutSubtreeIfNeeded()

        let textItem = ClipboardItem.text(plain: "Hello world", copiedAt: t0)
        let imageItem = ClipboardItem.testImage(width: 12)

        // First presentation shows content without running a switch transition.
        preview.show(item: textItem, image: nil, now: t0)
        XCTAssertEqual(preview.displayedText, "Hello world")
        XCTAssertTrue(preview.bodyAnimationKeys.isEmpty)

        // Re-showing the same item refreshes metadata without re-animating.
        preview.show(item: textItem, image: nil, now: t0.addingTimeInterval(60))
        XCTAssertTrue(preview.bodyAnimationKeys.isEmpty)

        // Switching from text to screenshot crossfades with a subtle vertical nudge.
        preview.show(item: imageItem, image: nil, now: t0)
        XCTAssertNil(preview.displayedText)
        XCTAssertTrue(preview.bodyAnimationKeys.contains("motion.opacity"))
        XCTAssertTrue(preview.bodyAnimationKeys.contains("motion.transform.translation.y"))

        // Under Reduce Motion, switching back crossfades without vertical motion.
        reduced = true
        preview.show(item: textItem, image: nil, now: t0)
        XCTAssertEqual(preview.displayedText, "Hello world")
        XCTAssertTrue(preview.bodyAnimationKeys.contains("motion.opacity"))
        XCTAssertFalse(preview.bodyAnimationKeys.contains("motion.transform.translation.y"))

        preview.clear()
        XCTAssertTrue(preview.bodyAnimationKeys.isEmpty)
    }

    func testPastePulseTriggersOnPasteWithoutDelayingAndCancelsOnReopen() throws {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let pasteboard = FakePasteboard()
        let keystrokes = FakeKeystrokeSender()
        let controller = ClipboardHistoryController(reader: pasteboard, writer: pasteboard,
                                                    keystrokes: keystrokes, delay: { $0() },
                                                    startPollTimer: { _ in {} })
        let panel = ClipboardPanel(controller: controller, screens: FakeScreens(), reduceMotion: { false })
        defer { panel.close() }
        panel.bindController()
        controller.enable()
        defer { controller.disable() }

        pasteboard.currentItem = .text(plain: "rich", html: Data("<b>rich</b>".utf8), copiedAt: t0)
        pasteboard.changeCount += 1
        controller.pollNow()

        // Return on rich text opens the chooser without pulsing; second Return pastes and pulses.
        panel.show()
        try XCTUnwrap(panel.contentView).layoutSubtreeIfNeeded()
        controller.enterPressed()
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.isPastePulseActive)

        controller.enterPressed()
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(panel.isPastePulseActive)
        XCTAssertEqual(pasteboard.writes.count, 1)
        XCTAssertEqual(keystrokes.sendCount, 1)

        // Re-opening immediately cancels any in-flight paste pulse.
        panel.show()
        XCTAssertFalse(panel.isPastePulseActive)
    }

    func testPastePulseSkipsEscAndHonorsReduceMotion() throws {
        var reduced = false
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let pasteboard = FakePasteboard()
        let keystrokes = FakeKeystrokeSender()
        let controller = ClipboardHistoryController(reader: pasteboard, writer: pasteboard,
                                                    keystrokes: keystrokes, delay: { $0() },
                                                    startPollTimer: { _ in {} })
        let panel = ClipboardPanel(controller: controller, screens: FakeScreens(), reduceMotion: { reduced })
        defer { panel.close() }
        panel.bindController()
        controller.enable()
        defer { controller.disable() }

        pasteboard.currentItem = .text(plain: "plain", copiedAt: t0)
        pasteboard.changeCount += 1
        controller.pollNow()

        // Esc closes without triggering a paste pulse.
        panel.show()
        try XCTUnwrap(panel.contentView).layoutSubtreeIfNeeded()
        controller.escPressed()
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(panel.isPastePulseActive)

        // Reduce Motion suppresses the paste pulse completely without delaying paste.
        reduced = true
        panel.show()
        try XCTUnwrap(panel.contentView).layoutSubtreeIfNeeded()
        controller.enterPressed()
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(panel.isPastePulseActive)
        XCTAssertEqual(pasteboard.writes.count, 1)
        XCTAssertEqual(keystrokes.sendCount, 1)
    }

    func testRemovingItemOpenInChooserReturnsPanelToListAndClearsPreview() throws {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let pasteboard = FakePasteboard()
        let keystrokes = FakeKeystrokeSender()
        let controller = ClipboardHistoryController(reader: pasteboard, writer: pasteboard,
                                                    keystrokes: keystrokes, delay: { $0() },
                                                    startPollTimer: { _ in {} })
        let panel = ClipboardPanel(controller: controller, screens: FakeScreens(), reduceMotion: { true })
        defer { panel.close() }
        panel.bindController()
        controller.enable()
        defer { controller.disable() }

        let secret = ClipboardItem.text(plain: "concealed secret", html: Data("<b>concealed secret</b>".utf8), copiedAt: t0)
        pasteboard.currentItem = secret
        pasteboard.changeCount += 1
        controller.pollNow()

        panel.show()
        controller.enterPressed()
        let preview = try XCTUnwrap(descendants(of: try XCTUnwrap(panel.contentView))
            .compactMap { $0 as? ClipboardPreviewView }.first)
        XCTAssertEqual(preview.displayedText, "concealed secret")

        controller.removeItem(hash: secret.contentHash)

        XCTAssertEqual(controller.mode, .list)
        XCTAssertFalse(preview.isShowingContent)
        XCTAssertNil(preview.displayedText)

        controller.enterPressed()
        XCTAssertTrue(pasteboard.writes.isEmpty)
        XCTAssertEqual(keystrokes.sendCount, 0)
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }
}
