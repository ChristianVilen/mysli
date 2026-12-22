import XCTest
@testable import Mysli

final class StatusItemDescriptionTests: XCTestCase {
    func testTheProblemsFollowTheRecordingAndDictationParts() {
        let accessibility = MysliPermission.accessibility.title
        XCTAssertEqual(describe(.idle, warning: [.shortcutsUnavailable, .accessibilityMissing, .screenRecordingMissing]),
                       ["Mysli, shortcuts unavailable, \(accessibility) permission missing, Screen Recording permission missing",
                        "Mysli: shortcuts unavailable, \(accessibility) permission missing, Screen Recording permission missing"])
        XCTAssertEqual(describe(.paused, dictationListening: true, warning: .screenRecordingMissing),
                       ["Mysli, recording paused, dictation listening, Screen Recording permission missing",
                        "Mysli: recording paused, Screen Recording permission missing"])
        XCTAssertEqual(describe(.idle, warning: []), ["Mysli", "Mysli"])
    }

    /// The VoiceOver label, then the tooltip.
    private func describe(_ phase: RecorderPhase, dictationListening: Bool = false,
                          warning: StatusWarning) -> [String] {
        let description = StatusItemDescription(appName: "Mysli", phase: phase, dictationListening: dictationListening,
                                                warning: warning)
        return [description.accessibilityLabel, description.toolTip]
    }
}
