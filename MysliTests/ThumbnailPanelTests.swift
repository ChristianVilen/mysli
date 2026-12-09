import XCTest
@testable import Mysli

final class ThumbnailPanelTests: XCTestCase {
    private let visible = CGRect(x: 0, y: 0, width: 1440, height: 800)

    func testVeryTallImageIsCappedInHeight() {
        let layout = ThumbnailPanel.layout(for: NSSize(width: 4, height: 1000), in: visible)

        XCTAssertEqual(layout.image.height, 300, accuracy: 0.001)
        XCTAssertEqual(layout.image.width, 1.2, accuracy: 0.001)
        XCTAssertEqual(layout.panel.height, 300, accuracy: 0.001)
        XCTAssertEqual(layout.panel.width, ThumbnailPanel.minPanelSize.width)
    }

    func testWideImageIsFittedToWidth() {
        let layout = ThumbnailPanel.layout(for: NSSize(width: 2000, height: 1000), in: visible)

        XCTAssertEqual(layout.image, NSSize(width: 200, height: 100))
        XCTAssertEqual(layout.panel, NSSize(width: 200, height: 100))
    }

    func testSmallImageIsNotEnlarged() {
        let layout = ThumbnailPanel.layout(for: NSSize(width: 50, height: 30), in: visible)

        XCTAssertEqual(layout.image, NSSize(width: 50, height: 30))
        XCTAssertEqual(layout.panel, ThumbnailPanel.minPanelSize)
    }

    func testShortVisibleFrameCapsHeight() {
        let short = CGRect(x: 0, y: 0, width: 1440, height: 150)
        let layout = ThumbnailPanel.layout(for: NSSize(width: 100, height: 1000), in: short)

        XCTAssertEqual(layout.image.height, 150 - 2 * ThumbnailPanel.padding, accuracy: 0.001)
        XCTAssertEqual(layout.panel.height, 150 - 2 * ThumbnailPanel.padding, accuracy: 0.001)
    }
}
