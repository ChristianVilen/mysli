import Cocoa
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

        XCTAssertEqual(guide.instruction(in: snapshot(granted: [])), .dragIntoList)
    }

    func testFromMacOS27_3TheAccessibilityPaneAsksForTheWholeMacAndToReplaceAccessForOnlySomeApps() {
        let cases: [(minorVersion: Int, trust: AccessibilityTrust, expected: PermissionGuide.Instruction)] = [
            (3, .off, .addForWholeMac), (3, .someApps, .replaceSomeApps), (3, .wholeMac, .addForWholeMac),
            (2, .off, .dragIntoList), (2, .wholeMac, .dragIntoList)
        ]
        for (minorVersion, trust, expected) in cases {
            var guide = PermissionGuide(osVersion: .init(majorVersion: 27, minorVersion: minorVersion, patchVersion: 0))
            let snapshot = PermissionSnapshot(accessibilityTrust: trust, screenRecording: false, microphone: .denied,
                                              calendar: .denied, notifications: .denied)
            guide.paneOpened(for: .accessibility, required: required([.windows]))
            XCTAssertEqual(guide.instruction(in: snapshot), expected, "27.\(minorVersion) \(trust)")
            XCTAssertEqual(guide.instruction(in: snapshot)?.canDrag, expected == .dragIntoList, "27.\(minorVersion) \(trust)")
            guide.paneOpened(for: .screenRecording, required: required([.windows]))
            XCTAssertEqual(guide.instruction(in: snapshot), .dragIntoList, "27.\(minorVersion) \(trust)")
        }
    }

    func testAPaneWithOnlyASwitchAsksToTurnItOnAndAllowsNoDrag() {
        var guide = PermissionGuide()

        guide.paneOpened(for: .microphone, required: required([.meetings]))

        XCTAssertEqual(guide.instruction(in: snapshot(granted: [])), .switchOn)
        XCTAssertEqual(guide.instruction(in: snapshot(granted: []))?.canDrag, false)
    }

    func testNotificationsPaneUsesDedicatedInstructionAndAllowsNoDrag() {
        var guide = PermissionGuide()

        guide.paneOpened(for: .notifications, required: required([.meetings]))

        XCTAssertEqual(guide.instruction(in: snapshot(granted: [])), .notifications)
        XCTAssertEqual(guide.instruction(in: snapshot(granted: []))?.canDrag, false)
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

    func testAtLaunchTheGuideResumesForAccessForOnlySomeApps() {
        let someApps = PermissionSnapshot(accessibilityTrust: .someApps, screenRecording: true, microphone: .granted,
                                          calendar: .full, notifications: .granted)

        XCTAssertEqual(PermissionGuide.permissionToResume(required: required([.windows]), snapshot: someApps,
                                                          settingsWindowVisible: true), .accessibility)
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

    /// A 13-inch MacBook with larger text has about 795 points below the menu bar.
    @MainActor
    func testTheGuideWithEveryPermissionFitsASmallScreen() {
        let view = PermissionGuideView(actions: .inert, onClose: {})
        var guide = PermissionGuide(osVersion: .init(majorVersion: 27, minorVersion: 3, patchVersion: 0))
        guide.paneOpened(for: .accessibility, required: everyPermission)

        view.render(guide, in: snapshot(granted: []))

        XCTAssertEqual(guide.shown, MysliPermission.allCases)
        XCTAssertLessThanOrEqual(view.measuredSize().height, 760)
    }

    @MainActor
    func testOnlyTheSelectedRowShowsItsExplanation() {
        let view = PermissionGuideView(actions: .inert, onClose: {})
        var guide = PermissionGuide()

        for selected in [MysliPermission.accessibility, .screenRecording, .accessibility] {
            guide.paneOpened(for: selected, required: everyPermission)
            view.render(guide, in: snapshot(granted: []))

            XCTAssertEqual(explained(in: view), [selected])
        }
    }

    @MainActor
    private func explained(in view: NSView) -> [MysliPermission] {
        if let label = view as? NSTextField, !label.isHiddenOrHasHiddenAncestor,
           let permission = MysliPermission.allCases.first(where: { $0.explanation == label.stringValue }) {
            return [permission]
        }
        return view.subviews.flatMap { explained(in: $0) }
    }

    private var everyPermission: RequiredPermissions {
        RequiredPermissions(tools: Set(MysliTool.allCases), calendarReminders: true)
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

    /// Writes light and dark PNGs for each permission guide instruction when
    /// MYSLI_PERMISSION_GUIDE_SNAPSHOTS names a folder:
    ///
    ///     TEST_RUNNER_MYSLI_PERMISSION_GUIDE_SNAPSHOTS="$HOME/permission-guide-snapshots" xcodebuild -project Mysli.xcodeproj \
    ///         -scheme Mysli test -only-testing:MysliTests/PermissionGuideTests/testWritesAPictureOfEachGuideState
    @MainActor
    func testWritesAPictureOfEachGuideState() throws {
        let folder = try pictureFolder(
            "MYSLI_PERMISSION_GUIDE_SNAPSHOTS",
            skipMessage: "Set MYSLI_PERMISSION_GUIDE_SNAPSHOTS to a folder to write pictures of the permission guide."
        )
        let panel = PermissionGuidePanel(actions: .inert, onClose: {})
        defer { panel.close() }
        let margin: CGFloat = 24
        let someApps = PermissionSnapshot(accessibilityTrust: .someApps, screenRecording: true, microphone: .granted,
                                          calendar: .denied, notifications: .denied)
        let states: [(name: String, permission: MysliPermission, tools: Set<MysliTool>, snapshot: PermissionSnapshot)] = [
            ("permission-guide-drag", .screenRecording, [.screenshots], snapshot(granted: [])),
            ("permission-guide-accessibility", .accessibility, [.screenshots, .windows], snapshot(granted: [.screenRecording])),
            ("permission-guide-accessibility-some-apps", .accessibility, [.screenshots, .windows], someApps),
            ("permission-guide-switch", .microphone, [.meetings], snapshot(granted: [.screenRecording])),
            ("permission-guide-notifications", .notifications, [.meetings], snapshot(granted: [.screenRecording, .microphone])),
            ("permission-guide-all", .accessibility, Set(MysliTool.allCases), snapshot(granted: [])),
        ]
        for state in states {
            var guide = PermissionGuide()
            let needed = state.name == "permission-guide-all" ? everyPermission : required(state.tools)
            guide.paneOpened(for: state.permission, required: needed)
            panel.guideView.render(guide, in: state.snapshot)
            let size = panel.guideView.measuredSize()
            panel.setContentSize(size)
            try writePictures(
                of: [(panel.guideView, NSPoint(x: margin, y: margin))],
                size: NSSize(width: size.width + 2 * margin, height: size.height + 2 * margin),
                backdrop: pictureDesktop,
                named: state.name,
                in: folder
            )
        }
    }
}

@MainActor
final class SystemSettingsWindowTests: XCTestCase {
    private func windowDict(bounds: CGRect, onScreen: Bool = true, layer: Int = 0, alpha: CGFloat = 1) -> [CFString: Any] {
        [
            kCGWindowIsOnscreen: onScreen,
            kCGWindowLayer: layer,
            kCGWindowAlpha: alpha,
            kCGWindowBounds: bounds.dictionaryRepresentation as NSDictionary,
        ]
    }

    func testSwitchesToAnotherOnScreenWindowWhenTrackedWindowGoesOffScreen() {
        let firstBounds = CGRect(x: 100, y: 100, width: 700, height: 600)
        let secondBounds = CGRect(x: 250, y: 120, width: 720, height: 620)
        var infoByID: [CGWindowID: [CFString: Any]] = [
            1: windowDict(bounds: firstBounds, onScreen: true),
            2: windowDict(bounds: secondBounds, onScreen: true),
        ]
        var largest: (id: CGWindowID, window: [CFString: Any])? = (1, infoByID[1]!)

        let sut = SystemSettingsWindow(
            windowInfo: { infoByID[$0] },
            largestOnScreen: { largest },
            primaryScreenHeight: { 900 }
        )

        XCTAssertEqual(sut.state(), .onScreen(CGRect(x: 100, y: 200, width: 700, height: 600)))

        infoByID[1] = windowDict(bounds: firstBounds, onScreen: false)
        largest = (2, infoByID[2]!)

        XCTAssertEqual(sut.state(), .onScreen(CGRect(x: 250, y: 160, width: 720, height: 620)))
    }

    func testReturnsHiddenWhenTrackedWindowIsOffScreenAndNoOtherWindowIsOnScreen() {
        let bounds = CGRect(x: 100, y: 100, width: 700, height: 600)
        var infoByID: [CGWindowID: [CFString: Any]] = [1: windowDict(bounds: bounds, onScreen: true)]
        var largest: (id: CGWindowID, window: [CFString: Any])? = (1, infoByID[1]!)

        let sut = SystemSettingsWindow(
            windowInfo: { infoByID[$0] },
            largestOnScreen: { largest },
            primaryScreenHeight: { 900 }
        )

        XCTAssertEqual(sut.state(), .onScreen(CGRect(x: 100, y: 200, width: 700, height: 600)))

        infoByID[1] = windowDict(bounds: bounds, onScreen: false)
        largest = nil

        XCTAssertEqual(sut.state(), .hidden)
    }
}

@MainActor
final class PermissionGuideControllerTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let settingsFrame = CGRect(x: 200, y: 150, width: 700, height: 600)

    private func makeController(
        settings: @escaping @MainActor () -> SystemSettingsWindow.State,
        focused: @escaping @MainActor () -> Bool,
        onScheduled: @escaping (@escaping @MainActor () -> Void) -> Void = { _ in },
        onFrameTick: @escaping (@escaping @MainActor () -> Void) -> Void = { _ in },
        onWake: @escaping (@escaping @MainActor () -> Void) -> Void = { _ in },
        onFrameTickStop: @escaping () -> Void = {}
    ) -> PermissionGuideController {
        let permissions = PermissionsManager(
            accessibilityTrust: { .off },
            hasScreenCaptureAccess: { false },
            startPollTimer: { _ in {} }
        )
        return PermissionGuideController(
            guide: PermissionGuide(osVersion: .init(majorVersion: 27, minorVersion: 3, patchVersion: 0)),
            permissions: permissions,
            actions: .inert,
            required: { RequiredPermissions(tools: [.screenshots], calendarReminders: false) },
            systemSettings: settings,
            isSettingsFocused: focused,
            screens: FakeScreens(all: [ScreenGeometry(frame: screen, visibleFrame: screen)], mainIndex: 0),
            schedule: { _, work in
                var cancelled = false
                onScheduled { if !cancelled { work() } }
                return { cancelled = true }
            },
            frameTicks: { tick in
                var stopped = false
                onFrameTick { if !stopped { tick() } }
                return {
                    if !stopped {
                        stopped = true
                        onFrameTickStop()
                    }
                }
            },
            observeWake: { wake in
                var stopped = false
                onWake { if !stopped { wake() } }
                return { stopped = true }
            }
        )
    }

    func testPanelHidesWhenSystemSettingsLosesFocusAndReappearsWhenItRegainsFocus() {
        var focused = true
        var tick: (@MainActor () -> Void)?
        var wake: (@MainActor () -> Void)?
        var frameTickStops = 0
        let sut = makeController(
            settings: { [settingsFrame] in .onScreen(settingsFrame) },
            focused: { focused },
            onFrameTick: { tick = $0 },
            onWake: { wake = $0 },
            onFrameTickStop: { frameTickStops += 1 }
        )
        defer { sut.close() }

        sut.paneOpened(.accessibility)
        XCTAssertTrue(sut.isOpen)
        XCTAssertTrue(sut.isPanelVisible)

        focused = false
        tick?()
        XCTAssertTrue(sut.isOpen)
        XCTAssertFalse(sut.isPanelVisible)
        XCTAssertEqual(frameTickStops, 1, "frame ticks pause while the panel is hidden")

        focused = true
        wake?()
        XCTAssertTrue(sut.isOpen)
        XCTAssertTrue(sut.isPanelVisible)
        XCTAssertEqual(sut.placedBeside, settingsFrame)
    }

    func testTheOpenGuideFollowsAChangeToAccessForOnlySomeApps() {
        let sut = makeController(settings: { [settingsFrame] in .onScreen(settingsFrame) }, focused: { true })
        defer { sut.close() }
        sut.paneOpened(.accessibility)
        XCTAssertEqual(sut.panel.guideView.shownInstruction, .addForWholeMac)

        sut.render(.init(accessibilityTrust: .someApps, screenRecording: false, microphone: .denied,
                         calendar: .denied, notifications: .denied))

        XCTAssertEqual(sut.panel.guideView.shownInstruction, .replaceSomeApps)
    }

    func testPaneOpenedResetsManualDragOffset() {
        let sut = makeController(
            settings: { [settingsFrame] in .onScreen(settingsFrame) },
            focused: { true }
        )
        defer { sut.close() }

        sut.paneOpened(.accessibility)
        let initialX = sut.placedFrame?.minX

        sut.panel.guideView.onBegan?()
        sut.panel.guideView.onMoved?(CGSize(width: -80, height: -40))
        sut.panel.guideView.onEnded?()
        XCTAssertNotEqual(sut.placedFrame?.minX, initialX)

        sut.paneOpened(.screenRecording)
        XCTAssertEqual(sut.placedFrame?.minX, initialX)
    }

    func testCornerFallbackSnapsBesideSettingsWhenWindowAppearsLater() {
        var settingsState = SystemSettingsWindow.State.absent
        var scheduled: (@MainActor () -> Void)?
        var tick: (@MainActor () -> Void)?
        let sut = makeController(
            settings: { settingsState },
            focused: { true },
            onScheduled: { scheduled = $0 },
            onFrameTick: { tick = $0 }
        )
        defer { sut.close() }

        sut.paneOpened(.accessibility)
        XCTAssertFalse(sut.isPanelVisible)

        scheduled?()
        XCTAssertTrue(sut.isPanelVisible)
        XCTAssertNil(sut.placedBeside)

        settingsState = .onScreen(settingsFrame)
        tick?()
        XCTAssertEqual(sut.placedBeside, settingsFrame)
        XCTAssertEqual(sut.placedFrame?.minX, settingsFrame.maxX + PermissionGuidePlacement.gap)
    }

    func testWaitLimitDoesNotShowPanelWhileSystemSettingsIsNotFocused() {
        var scheduled: (@MainActor () -> Void)?
        let sut = makeController(
            settings: { .absent },
            focused: { false },
            onScheduled: { scheduled = $0 }
        )
        defer { sut.close() }

        sut.paneOpened(.accessibility)
        XCTAssertFalse(sut.isPanelVisible)

        scheduled?()
        XCTAssertFalse(sut.isPanelVisible)
    }
}
