import XCTest
@testable import Mysli

final class RequiredPermissionsTests: XCTestCase {
    func testEachToolNeedsOnlyItsOwnPermissions() {
        let cases: [(Set<MysliTool>, [MysliPermission])] = [
            ([], []), ([.screenshots], [.screenRecording]), ([.clipboard], [.accessibility]),
            ([.windows], [.accessibility]), ([.keepAwake], []),
            ([.meetings], [.screenRecording, .microphone]),
            ([.launcher], [.accessibility, .filesAndFolders])
        ]
        for (tools, expected) in cases {
            XCTAssertEqual(RequiredPermissions(tools: tools, calendarReminders: false).permissions, expected)
        }
    }

    func testSharedPermissionsAppearOnceAndRemindersNeedMeetings() {
        let tools = Set(MysliTool.allCases)
        XCTAssertEqual(RequiredPermissions(tools: tools, calendarReminders: false).permissions,
                       [.accessibility, .screenRecording, .microphone, .inputMonitoring, .filesAndFolders])
        XCTAssertEqual(RequiredPermissions(tools: tools, calendarReminders: true).permissions,
                       [.accessibility, .screenRecording, .microphone, .calendar, .notifications, .inputMonitoring, .filesAndFolders])
        XCTAssertEqual(RequiredPermissions(tools: [.keepAwake], calendarReminders: true).permissions, [])
    }

    func testOnlyRequiredPermissionsCanPreventCompletion() {
        let missing = PermissionSnapshot(accessibility: false, screenRecording: false,
                                         microphone: .denied, calendar: .denied, notifications: .denied)
        XCTAssertTrue(RequiredPermissions(tools: [.keepAwake], calendarReminders: false).allGranted(in: missing))
        let screenOnly = PermissionSnapshot(accessibility: false, screenRecording: true,
                                            microphone: .denied, calendar: .denied, notifications: .denied)
        XCTAssertTrue(RequiredPermissions(tools: [.screenshots], calendarReminders: false).allGranted(in: screenOnly))
        XCTAssertFalse(RequiredPermissions(tools: [.meetings], calendarReminders: false).allGranted(in: screenOnly))
        let meeting = PermissionSnapshot(accessibility: false, screenRecording: true,
                                         microphone: .granted, calendar: .full, notifications: .notDetermined)
        XCTAssertTrue(RequiredPermissions(tools: [.meetings], calendarReminders: false).allGranted(in: meeting))
        XCTAssertFalse(RequiredPermissions(tools: [.meetings], calendarReminders: true).allGranted(in: meeting))
        let complete = PermissionSnapshot(accessibility: true, screenRecording: true,
                                          microphone: .granted, calendar: .full, notifications: .granted,
                                          inputMonitoring: true, filesAndFolders: .granted)
        XCTAssertTrue(RequiredPermissions(tools: Set(MysliTool.allCases), calendarReminders: true).allGranted(in: complete))
    }

    func testARefusedPermissionDiffersFromOneThatWasNotGivenYet() {
        let snapshot = PermissionSnapshot(accessibility: false, screenRecording: false, microphone: .denied,
                                          calendar: .denied, notifications: .notDetermined, filesAndFolders: .denied)
        let expected: [MysliPermission: PermissionSnapshot.Status] = [
            .accessibility: .missing, .screenRecording: .missing, .inputMonitoring: .missing,
            .microphone: .denied, .calendar: .denied, .filesAndFolders: .denied, .notifications: .notAsked
        ]
        for (permission, status) in expected { XCTAssertEqual(snapshot.status(for: permission), status, permission.title) }
    }

    func testAccessForOnlySomeAppsCountsAsMissing() {
        let snapshot = PermissionSnapshot(accessibilityTrust: .someApps, screenRecording: true, microphone: .granted,
                                          calendar: .full, notifications: .granted)
        let required = RequiredPermissions(tools: [.windows], calendarReminders: false)
        XCTAssertEqual(snapshot.status(for: .accessibility), .someApps)
        XCTAssertFalse(snapshot.accessibility)
        XCTAssertFalse(required.allGranted(in: snapshot))
        XCTAssertEqual(required.missing(in: snapshot), [.accessibility])
    }

    func testMissingListsOnlyWhatATurnedOnToolNeeds() {
        let snapshot = PermissionSnapshot(accessibility: false, screenRecording: false, microphone: .denied,
                                          calendar: .denied, notifications: .notDetermined)
        func missing(_ tools: Set<MysliTool>, in snapshot: PermissionSnapshot) -> [MysliPermission] {
            RequiredPermissions(tools: tools, calendarReminders: false).missing(in: snapshot)
        }
        XCTAssertEqual(missing([.meetings], in: snapshot), [.screenRecording, .microphone])
        XCTAssertEqual(missing([.keepAwake], in: snapshot), [])
        XCTAssertEqual(missing([.launcher], in: snapshot), [.accessibility], "Launcher works before the user is asked about folders")
        XCTAssertEqual(missing([.launcher], in: .init(accessibility: true, screenRecording: false, microphone: .denied,
                                                      calendar: .denied, notifications: .denied, filesAndFolders: .denied)),
                       [.filesAndFolders])
    }

    func testEachMissingPermissionPreventsCompletionWhenAllToolsAndRemindersAreOn() {
        let required = RequiredPermissions(tools: Set(MysliTool.allCases), calendarReminders: true)
        let snapshots: [PermissionSnapshot] = [
            .init(accessibility: false, screenRecording: true, microphone: .granted, calendar: .full, notifications: .granted, inputMonitoring: true, filesAndFolders: .granted),
            .init(accessibility: true, screenRecording: false, microphone: .granted, calendar: .full, notifications: .granted, inputMonitoring: true, filesAndFolders: .granted),
            .init(accessibility: true, screenRecording: true, microphone: .notDetermined, calendar: .full, notifications: .granted, inputMonitoring: true, filesAndFolders: .granted),
            .init(accessibility: true, screenRecording: true, microphone: .granted, calendar: .denied, notifications: .granted, inputMonitoring: true, filesAndFolders: .granted),
            .init(accessibility: true, screenRecording: true, microphone: .granted, calendar: .full, notifications: .denied, inputMonitoring: true, filesAndFolders: .granted),
            .init(accessibility: true, screenRecording: true, microphone: .granted, calendar: .full, notifications: .granted, inputMonitoring: false, filesAndFolders: .granted),
            .init(accessibility: true, screenRecording: true, microphone: .granted, calendar: .full, notifications: .granted, inputMonitoring: true, filesAndFolders: .notDetermined),
            .init(accessibility: true, screenRecording: true, microphone: .granted, calendar: .full, notifications: .granted, inputMonitoring: true, filesAndFolders: .denied)
        ]
        for snapshot in snapshots {
            XCTAssertFalse(required.allGranted(in: snapshot))
        }
    }
}
