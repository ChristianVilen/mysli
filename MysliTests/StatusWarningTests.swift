import XCTest
@testable import Mysli

final class StatusWarningTests: XCTestCase {
    private let shortcutProblem = [HotkeyRegistrationIssue(shortcut: .captureArea, failure: .systemConflict)]

    func testAMissingAccessibilityGrantAloneIsNoShortcutProblem() {
        XCTAssertEqual(StatusWarning(health: HotkeyHealth(accessibilityMissing: true), screenRecordingMissing: false),
                       .accessibilityMissing)
        XCTAssertEqual(StatusWarning(health: .healthy, screenRecordingMissing: true), .screenRecordingMissing)
        XCTAssertEqual(StatusWarning(health: .healthy, screenRecordingMissing: false), [])
    }

    func testAShortcutProblemKeepsTheMissingPermissions() {
        XCTAssertEqual(StatusWarning(health: HotkeyHealth(accessibilityMissing: true, issues: shortcutProblem),
                                     screenRecordingMissing: true),
                       [.shortcutsUnavailable, .accessibilityMissing, .screenRecordingMissing])
    }
}
