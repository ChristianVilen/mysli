import XCTest
@testable import Mysli

@MainActor
final class PermissionsManagerTests: XCTestCase {
    func testRefreshReadsProbesAndUpdatesStatuses() {
        let sut = PermissionsManager(
            accessibilityTrust: { .wholeMac },
            hasScreenCaptureAccess: { false }
        )

        sut.refresh()

        XCTAssertTrue(sut.accessibility)
        XCTAssertFalse(sut.screenRecording)
    }

    func testAccessForOnlySomeAppsIsMissingAndAChangeToTheWholeMacIsReported() {
        var trust = AccessibilityTrust.someApps
        let sut = PermissionsManager(accessibilityTrust: { trust }, hasScreenCaptureAccess: { true })
        sut.refresh()
        XCTAssertFalse(sut.accessibility)

        var changeCount = 0
        sut.onChange = { changeCount += 1 }
        trust = .wholeMac
        sut.refresh()

        XCTAssertTrue(sut.accessibility)
        XCTAssertEqual(changeCount, 1)
    }

    func testOnChangeFiresWhenAStatusChanges() {
        var screenGranted = false
        let sut = PermissionsManager(
            accessibilityTrust: { .wholeMac },
            hasScreenCaptureAccess: { screenGranted },
            calendarAccess: { .full }
        )
        sut.refresh()

        var changeCount = 0
        sut.onChange = { changeCount += 1 }

        screenGranted = true
        sut.refresh()

        XCTAssertEqual(changeCount, 1)
    }

    func testOnChangeDoesNotFireWhenNothingChanged() {
        let sut = PermissionsManager(
            accessibilityTrust: { .wholeMac },
            hasScreenCaptureAccess: { true }
        )
        sut.refresh()

        var changeCount = 0
        sut.onChange = { changeCount += 1 }

        sut.refresh()

        XCTAssertEqual(changeCount, 0)
    }

    func testOpenSettingsFallsBackToLegacyURLWhenModernFails() {
        var opened: [URL] = []
        let sut = PermissionsManager(
            accessibilityTrust: { .off },
            hasScreenCaptureAccess: { false },
            openURL: { url in
                opened.append(url)
                return opened.count > 1
            }
        )

        sut.openSettings(.accessibility)

        XCTAssertEqual(opened.count, 2)
        XCTAssertTrue(opened[0].absoluteString.contains("com.apple.settings.PrivacySecurity.extension"))
        XCTAssertTrue(opened[1].absoluteString.contains("com.apple.preference.security"))
        XCTAssertTrue(opened.allSatisfy { $0.absoluteString.hasSuffix("Privacy_Accessibility") })
    }

    func testNotificationsSettingsPaneTriesBundleDeepLinkBeforeBarePane() {
        XCTAssertEqual(
            SettingsPane.notifications.urls(bundleIdentifier: "com.example.mysli").map(\.absoluteString),
            [
                "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.example.mysli",
                "x-apple.systempreferences:com.apple.Notifications-Settings.extension",
            ]
        )
        XCTAssertEqual(
            SettingsPane.notifications.urls(bundleIdentifier: nil).map(\.absoluteString),
            ["x-apple.systempreferences:com.apple.Notifications-Settings.extension"]
        )
        XCTAssertEqual(
            SettingsPane.notifications.urls(bundleIdentifier: "").map(\.absoluteString),
            ["x-apple.systempreferences:com.apple.Notifications-Settings.extension"]
        )

        var opened: [String] = []
        let sut = PermissionsManager(
            accessibilityTrust: { .off },
            hasScreenCaptureAccess: { false },
            openURL: { url in
                opened.append(url.absoluteString)
                return opened.count > 1
            }
        )

        XCTAssertTrue(sut.openSettings(.notifications))
        XCTAssertEqual(opened, SettingsPane.notifications.urls.map(\.absoluteString))
        XCTAssertEqual(opened.last, "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
    }

    func testOpenSettingsStopsAfterModernURLSucceeds() {
        var opened: [URL] = []
        let sut = PermissionsManager(
            accessibilityTrust: { .off },
            hasScreenCaptureAccess: { false },
            openURL: { opened.append($0); return true }
        )

        sut.openSettings(.screenCapture)

        XCTAssertEqual(opened.count, 1)
        XCTAssertTrue(opened[0].absoluteString.hasSuffix("Privacy_ScreenCapture"))
    }

    func testMonitoringRefreshesWhenAppBecomesActive() {
        var axGranted = false
        let sut = PermissionsManager(
            accessibilityTrust: { axGranted ? .wholeMac : .off },
            hasScreenCaptureAccess: { true }
        )
        sut.refresh()

        let changed = expectation(description: "onChange fired on app activation")
        sut.onChange = { changed.fulfill() }

        axGranted = true
        sut.startMonitoring()
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)

        wait(for: [changed], timeout: 2)
        XCTAssertTrue(sut.accessibility)
    }

    @MainActor private final class FakePollTimer {
        private(set) var starts = 0
        private(set) var isRunning = false
        private var tick: (@MainActor () -> Void)?

        var start: PermissionsManager.PollTimer {
            { [self] tick in
                starts += 1
                isRunning = true
                self.tick = tick
                return { [self] in isRunning = false }
            }
        }

        func fire() { if isRunning { tick?() } }
    }

    func testPollingPicksUpAGrantWithoutManualRefresh() {
        var axGranted = false
        let timer = FakePollTimer()
        let sut = PermissionsManager(
            accessibilityTrust: { axGranted ? .wholeMac : .off },
            hasScreenCaptureAccess: { true },
            startPollTimer: timer.start
        )
        sut.refresh()

        var changes = 0
        sut.onChange = { changes += 1 }

        axGranted = true
        sut.startPolling(for: .permissionsPage)
        timer.fire()

        XCTAssertEqual(changes, 1)
        XCTAssertTrue(sut.accessibility)
    }

    func testPollingStopsOnlyWhenEveryNeedHasStopped() {
        let timer = FakePollTimer()
        let sut = PermissionsManager(
            accessibilityTrust: { .wholeMac },
            hasScreenCaptureAccess: { true },
            startPollTimer: timer.start
        )
        sut.startPolling(for: .permissionsPage)
        sut.startPolling(for: .guide)
        XCTAssertEqual(timer.starts, 1)

        sut.stopPolling(for: .guide)
        XCTAssertTrue(timer.isRunning)

        sut.stopPolling(for: .permissionsPage)
        XCTAssertFalse(timer.isRunning)
    }

    func testRefreshReadsTheMicrophoneAndReportsAChange() {
        var microphone = MicrophoneAccess.notDetermined
        let sut = PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                     microphoneAccess: { microphone })
        sut.refresh()
        var changeCount = 0
        sut.onChange = { changeCount += 1 }

        microphone = .granted
        sut.refresh()

        XCTAssertEqual(sut.microphone, .granted)
        XCTAssertEqual(changeCount, 1)
    }

    func testNotificationRefreshReadsStatusWithoutPrompting() async {
        var access = NotificationAccess.notDetermined
        var prompts = 0
        let sut = PermissionsManager(accessibilityTrust: { .off }, hasScreenCaptureAccess: { false },
                                     microphoneAccess: { .notDetermined }, notificationAccess: { access },
                                     requestNotificationAccess: { prompts += 1; return true })
        var changes = 0
        sut.onChange = { changes += 1 }
        await sut.refreshAndWait()
        XCTAssertEqual(changes, 0)
        access = .granted
        await sut.refreshAndWait()
        XCTAssertEqual(sut.snapshot.notifications, .granted)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(prompts, 0)
    }

    func testRoutineRefreshIncludesNotificationsWithoutPrompting() async {
        var prompts = 0
        let sut = PermissionsManager(
            accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
            microphoneAccess: { .granted }, calendarAccess: { .full },
            notificationAccess: { .granted }, requestNotificationAccess: { prompts += 1; return true })
        sut.refresh()
        for _ in 0..<1_000 where sut.snapshot.notifications != .granted { await Task.yield() }
        XCTAssertEqual(sut.snapshot, PermissionSnapshot(accessibility: true, screenRecording: true,
                                                       microphone: .granted, calendar: .full, notifications: .granted))
        XCTAssertEqual(prompts, 0)
    }

    func testOlderNotificationReadCannotReplaceANewerGrant() async throws {
        var replies: [CheckedContinuation<NotificationAccess, Never>] = []
        let sut = PermissionsManager(
            accessibilityTrust: { .off }, hasScreenCaptureAccess: { false },
            microphoneAccess: { .notDetermined }, notificationAccess: {
                await withCheckedContinuation { replies.append($0) }
            })
        var published: [NotificationAccess] = []
        sut.onChange = { published.append(sut.snapshot.notifications) }
        defer { sut.onChange = nil }

        let older = Task { await sut.refreshAndWait() }
        for _ in 0..<1_000 where replies.count < 1 { await Task.yield() }
        let olderReply = try XCTUnwrap(replies.first)
        let newer = Task { await sut.refreshAndWait() }
        for _ in 0..<1_000 where replies.count < 2 { await Task.yield() }
        let newerReply = try XCTUnwrap(replies.dropFirst().first)

        newerReply.resume(returning: .granted)
        await newer.value
        olderReply.resume(returning: .denied)
        await older.value

        XCTAssertEqual(sut.snapshot.notifications, .granted)
        XCTAssertEqual(published, [.granted])
    }

    func testNotificationRequestAsksOnceThenOpensSettingsAfterDenial() async {
        var access = NotificationAccess.notDetermined
        var prompts = 0
        var opened: [String] = []
        let sut = PermissionsManager(accessibilityTrust: { .off }, hasScreenCaptureAccess: { false },
                                     microphoneAccess: { .notDetermined }, notificationAccess: { access }, requestNotificationAccess: {
            prompts += 1
            access = .denied
            return false
        }, openURL: { opened.append($0.absoluteString); return true })
        await sut.requestNotifications()
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(sut.snapshot.notifications, .denied)
        await sut.requestNotifications()
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(opened, [SettingsPane.notifications.urls[0].absoluteString])
        access = .granted
        await sut.requestNotifications()
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(opened.count, 1)
    }

    func testNotificationRequestOpensSettingsWhenPromptLeavesStatusNotDetermined() async {
        var prompts = 0
        var opened: [String] = []
        var announced: [MysliPermission] = []
        let sut = PermissionsManager(accessibilityTrust: { .off }, hasScreenCaptureAccess: { false },
                                     microphoneAccess: { .notDetermined }, notificationAccess: { .notDetermined },
                                     requestNotificationAccess: { prompts += 1; return false },
                                     openURL: { opened.append($0.absoluteString); return true })
        sut.onPaneOpened = { announced.append($0) }

        await sut.requestNotifications()

        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(sut.snapshot.notifications, .notDetermined)
        XCTAssertEqual(opened, [SettingsPane.notifications.urls[0].absoluteString])
        XCTAssertEqual(announced, [.notifications])
    }

    func testRequestCalendarAsksOnlyWhenNeverAskedAndThenOpensItsSettingsPane() async {
        var calendar = CalendarAccess.notDetermined
        var prompts = 0
        var opened: [String] = []
        let sut = PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                     calendarAccess: { calendar },
                                     requestCalendarAccess: { prompts += 1; calendar = .denied; return false },
                                     openURL: { opened.append($0.absoluteString); return true })
        sut.refresh()

        await sut.requestCalendar()
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(sut.calendar, .denied)
        XCTAssertEqual(opened, [])

        await sut.requestCalendar()
        XCTAssertEqual(prompts, 1, "macOS asks only once")
        XCTAssertEqual(opened, ["x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Calendars"])
    }

    func testRequestMicrophoneShowsTheSystemPromptWhenNeverAsked() async {
        var microphone = MicrophoneAccess.notDetermined
        var prompts = 0
        let sut = PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                     microphoneAccess: { microphone },
                                     requestMicrophoneAccess: { prompts += 1; microphone = .granted; return true })
        sut.refresh()

        let granted = await sut.requestMicrophone()

        XCTAssertTrue(granted)
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(sut.microphone, .granted)
    }

    func testOnPaneOpenedFiresOnlyWhenAPaneOpensForAPermission() async {
        var urlOpens = true
        let sut = PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                     microphoneAccess: { .notDetermined },
                                     requestMicrophoneAccess: { true },
                                     openURL: { _ in urlOpens })
        sut.refresh()
        var announced: [MysliPermission] = []
        sut.onPaneOpened = { announced.append($0) }

        sut.requestAccessibility()
        XCTAssertEqual(announced, [.accessibility])

        urlOpens = false
        sut.requestScreenRecording()
        XCTAssertEqual(announced, [.accessibility], "no URL opened")

        urlOpens = true
        _ = await sut.requestMicrophone()
        XCTAssertEqual(announced, [.accessibility], "a system prompt is not a pane")

        sut.openSettings(.keyboardShortcuts)
        XCTAssertEqual(announced, [.accessibility], "the keyboard panes are not a permission")
    }

    func testRequestMicrophoneOpensItsSettingsPaneWhenDenied() async {
        var opened: [String] = []
        var prompts = 0
        let sut = PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                     microphoneAccess: { .denied },
                                     requestMicrophoneAccess: { prompts += 1; return false },
                                     openURL: { opened.append($0.absoluteString); return true })
        sut.refresh()

        let granted = await sut.requestMicrophone()

        XCTAssertFalse(granted)
        XCTAssertEqual(prompts, 0)
        XCTAssertEqual(opened, ["x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone"])
    }

    func testFilesAndFoldersProbeNeverOpensProtectedFoldersBeforeRequest() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("mysli-ff-\(UUID().uuidString)", isDirectory: true)
        let desktop = home.appendingPathComponent("Desktop", isDirectory: true)
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        XCTAssertEqual(PermissionsManager.systemFilesAndFoldersAccess(requested: { false }, homeDirectory: home),
                       .notDetermined)
        XCTAssertEqual(PermissionsManager.systemFilesAndFoldersAccess(requested: { true }, homeDirectory: home),
                       .granted)
    }

    func testRequestFilesAndFoldersPromptsOnceAndOpensSettingsWhenDenied() async {
        var current: ProtectedFolderAccess = .notDetermined
        var prompts = 0
        var opened: [String] = []
        var panes: [MysliPermission] = []
        let sut = PermissionsManager(
            accessibilityTrust: { .wholeMac },
            hasScreenCaptureAccess: { true },
            filesAndFoldersAccess: { current },
            requestFilesAndFoldersAccess: {
                prompts += 1
                current = .denied
                return current
            },
            openURL: { opened.append($0.absoluteString); return true }
        )
        sut.onPaneOpened = { panes.append($0) }

        await sut.requestFilesAndFolders()
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(sut.filesAndFolders, .denied)
        XCTAssertTrue(opened.isEmpty)

        await sut.requestFilesAndFolders()
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(panes, [.filesAndFolders])
        XCTAssertEqual(opened, ["x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_FilesAndFolders"])
    }

    func testRequestCalendarRefreshesBeforePromptingOrOpeningSettings() async {
        var prompts = 0
        var opened: [String] = []
        let sut = PermissionsManager(
            accessibilityTrust: { .wholeMac },
            hasScreenCaptureAccess: { true },
            calendarAccess: { .full },
            requestCalendarAccess: { prompts += 1; return true },
            openURL: { opened.append($0.absoluteString); return true }
        )

        await sut.requestCalendar()

        XCTAssertEqual(sut.calendar, .full)
        XCTAssertEqual(prompts, 0)
        XCTAssertTrue(opened.isEmpty)
    }
}
