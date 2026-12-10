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

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }
}
