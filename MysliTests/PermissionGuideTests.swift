import XCTest
@testable import Mysli

final class PermissionGuideTests: XCTestCase {
    func testOpeningAPaneSelectsItsPermission() {
        var guide = PermissionGuide()

        guide.paneOpened(for: .screenRecording, required: required([.screenshots]))
        XCTAssertEqual(guide.selected, .screenRecording)

        guide.paneOpened(for: .accessibility, required: required([.screenshots]))
        XCTAssertEqual(guide.selected, .accessibility)
    }

    func testAPaneWithAnAppListAsksToDragTheIcon() {
        var guide = PermissionGuide()

        guide.paneOpened(for: .inputMonitoring, required: required([.dictation]))

        XCTAssertEqual(guide.instruction, .dragIntoList)
        XCTAssertTrue(guide.canDrag)
    }

    func testAPaneWithOnlyASwitchAsksToTurnItOnAndAllowsNoDrag() {
        var guide = PermissionGuide()

        guide.paneOpened(for: .microphone, required: required([.meetings]))

        XCTAssertEqual(guide.instruction, .switchOn)
        XCTAssertFalse(guide.canDrag)
    }

    func testTheListShowsTheRequiredPermissionsAndTheSelectedOneEvenWhenItIsNotRequired() {
        var guide = PermissionGuide()

        guide.paneOpened(for: .accessibility, required: required([.meetings]))

        XCTAssertEqual(guide.shown, [.accessibility, .screenRecording, .microphone])
    }

    func testAnotherPaneReplacesTheRequiredPermissionsButKeepsEarlierSelectedOnes() {
        var guide = PermissionGuide()
        guide.paneOpened(for: .accessibility, required: required([.meetings]))

        guide.paneOpened(for: .inputMonitoring, required: required([.screenshots]))

        XCTAssertEqual(guide.shown, [.accessibility, .screenRecording, .inputMonitoring])
    }

    func testWhenEveryShownPermissionIsAllowedTheGuideAsksOnceToCloseAfterADelay() {
        var guide = PermissionGuide()
        guide.paneOpened(for: .accessibility, required: required([.screenshots]))
        let allowed = snapshot(granted: [.accessibility, .screenRecording])

        XCTAssertEqual(guide.update(snapshot: snapshot(granted: [.screenRecording]), settingsWindowExists: true), .stay)
        XCTAssertEqual(guide.update(snapshot: allowed, settingsWindowExists: true), .closeAfterDelay)
        XCTAssertEqual(guide.update(snapshot: allowed, settingsWindowExists: true), .stay)
    }

    func testAnotherPaneAfterTheCloseWasReportedReportsItAgainOnceThatPermissionIsAllowed() {
        var guide = PermissionGuide()
        guide.paneOpened(for: .screenRecording, required: required([.screenshots]))
        XCTAssertEqual(guide.update(snapshot: snapshot(granted: [.screenRecording]), settingsWindowExists: true),
                       .closeAfterDelay)

        guide.paneOpened(for: .accessibility, required: required([.screenshots]))

        XCTAssertEqual(guide.update(snapshot: snapshot(granted: [.screenRecording]), settingsWindowExists: true), .stay)
        XCTAssertEqual(guide.update(snapshot: snapshot(granted: [.screenRecording, .accessibility]),
                                    settingsWindowExists: true), .closeAfterDelay)
    }

    func testTheGuideClosesAtOnceWhenTheSettingsWindowIsGoneAfterItExisted() {
        var guide = PermissionGuide()
        guide.paneOpened(for: .accessibility, required: required([.screenshots]))
        let missing = snapshot(granted: [])

        XCTAssertEqual(guide.update(snapshot: missing, settingsWindowExists: true), .stay)
        XCTAssertEqual(guide.update(snapshot: missing, settingsWindowExists: false), .closeNow)
        XCTAssertFalse(guide.isOpen)
        XCTAssertEqual(guide.shown, [])
    }

    func testTheGuideStaysOpenWhileTheSettingsWindowNeverExisted() {
        var guide = PermissionGuide()
        guide.paneOpened(for: .accessibility, required: required([.screenshots]))
        let missing = snapshot(granted: [])

        XCTAssertEqual(guide.update(snapshot: missing, settingsWindowExists: false), .stay)
        XCTAssertEqual(guide.update(snapshot: missing, settingsWindowExists: false), .stay)
        XCTAssertTrue(guide.isOpen)
    }

    func testAClosedGuideAlwaysStays() {
        var guide = PermissionGuide()

        XCTAssertEqual(guide.update(snapshot: snapshot(granted: Set(MysliPermission.allCases)),
                                    settingsWindowExists: true), .stay)
        XCTAssertEqual(guide.update(snapshot: snapshot(granted: []), settingsWindowExists: false), .stay)
    }

    func testAfterCloseANewPaneStartsFresh() {
        var guide = PermissionGuide()
        let allowed = snapshot(granted: Set(MysliPermission.allCases))
        guide.paneOpened(for: .accessibility, required: required([.screenshots]))
        XCTAssertEqual(guide.update(snapshot: allowed, settingsWindowExists: true), .closeAfterDelay)

        guide.close()
        XCTAssertFalse(guide.isOpen)
        guide.paneOpened(for: .microphone, required: required([]))

        XCTAssertEqual(guide.shown, [.microphone])
        XCTAssertEqual(guide.update(snapshot: snapshot(granted: []), settingsWindowExists: false), .stay)
        XCTAssertEqual(guide.update(snapshot: allowed, settingsWindowExists: true), .closeAfterDelay)
    }

    func testAtLaunchTheGuideResumesForTheFirstMissingRequiredPermissionWhileSettingsIsOpen() {
        let missing = snapshot(granted: [.accessibility])

        XCTAssertEqual(PermissionGuide.permissionToResume(required: required([.meetings, .dictation]), snapshot: missing,
                                                          settingsWindowVisible: true), .screenRecording)
    }

    func testAtLaunchTheGuideDoesNotResumeWhenSettingsIsNotOpen() {
        let missing = snapshot(granted: [.accessibility])

        XCTAssertNil(PermissionGuide.permissionToResume(required: required([.meetings, .dictation]), snapshot: missing,
                                                        settingsWindowVisible: false))
    }

    func testAtLaunchTheGuideSkipsAPermissionThatMacOSHasNotAskedAbout() {
        let microphoneNotAsked = PermissionSnapshot(accessibility: true, screenRecording: false, microphone: .notDetermined,
                                                    calendar: .notDetermined, notifications: .notDetermined,
                                                    inputMonitoring: false)

        XCTAssertEqual(PermissionGuide.permissionToResume(required: required([.dictation]), snapshot: microphoneNotAsked,
                                                          settingsWindowVisible: true), .inputMonitoring)
    }

    func testAtLaunchTheGuideDoesNotResumeWhenEveryRequiredPermissionIsAllowed() {
        let allowed = snapshot(granted: Set(MysliPermission.allCases))

        XCTAssertNil(PermissionGuide.permissionToResume(required: required([.meetings, .dictation]), snapshot: allowed,
                                                        settingsWindowVisible: true))
    }

    private func required(_ tools: Set<MysliTool>) -> RequiredPermissions {
        RequiredPermissions(tools: tools, calendarReminders: false)
    }

    private func snapshot(granted: Set<MysliPermission>) -> PermissionSnapshot {
        PermissionSnapshot(accessibility: granted.contains(.accessibility),
                           screenRecording: granted.contains(.screenRecording),
                           microphone: granted.contains(.microphone) ? .granted : .denied,
                           calendar: granted.contains(.calendar) ? .full : .denied,
                           notifications: granted.contains(.notifications) ? .granted : .denied,
                           inputMonitoring: granted.contains(.inputMonitoring))
    }
}
