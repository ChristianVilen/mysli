import XCTest
@testable import Mysli

@MainActor
final class SystemShortcutConflictGuideTests: XCTestCase {
    func testThePictureMarksOnlyTheShortcutsThatMacOSUsesNow() {
        let guide = SystemShortcutConflictGuide(spec: .screenshots, openKeyboardSettings: {})
        XCTAssertEqual(guide.picture.markedRows.map(\.keys), [])
        guide.show(conflicts: [.captureArea, .captureFullScreen])
        XCTAssertEqual(guide.picture.markedRows.map(\.keys), ["⇧⌘3", "⇧⌘4"])
        guide.show(conflicts: [.captureArea])
        XCTAssertEqual(guide.picture.markedRows.map(\.keys), ["⇧⌘4"])
        XCTAssertFalse(guide.picture.accessibilityLabel()?.contains("Save picture of screen as a file") ?? true)
    }
}
