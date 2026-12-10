import XCTest
@testable import Mysli

@MainActor
final class ClipboardPanelTests: XCTestCase {
    func testFinishedDecodeFillsOnlyTheRowOfItsOwnItem() throws {
        let pasteboard = FakePasteboard()
        let controller = ClipboardHistoryController(reader: pasteboard, writer: pasteboard,
                                                    keystrokes: FakeKeystrokeSender(), delay: { $0() })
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
                                                    keystrokes: FakeKeystrokeSender(), delay: { $0() })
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

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }
}
