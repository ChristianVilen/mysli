import Cocoa
import XCTest
@testable import Mysli

/// The numbers come from a separate program on macOS 27.3, on one display with a notch.
final class StatusIconPlaceTests: XCTestCase {
    private let icon = CGRect(x: 1068, y: 952, width: 22.5, height: 29)

    private func screen(visibleHeight: CGFloat, cameraHousingHeight: CGFloat = 32) -> ScreenGeometry {
        ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                       visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: visibleHeight),
                       cameraHousingHeight: cameraHousingHeight)
    }

    func testOnlyAnIconInTheMenuBarCounts() {
        let screen = screen(visibleHeight: 949)
        XCTAssertTrue(screen.hasInMenuBar(icon))
        XCTAssertFalse(screen.hasInMenuBar(CGRect(x: 0, y: -33, width: 22.5, height: 29)), "no room in the menu bar")
        XCTAssertFalse(screen.hasInMenuBar(CGRect(x: 0, y: 0, width: 38, height: 0)), "before the first layout")
        XCTAssertFalse(screen.hasInMenuBar(icon.offsetBy(dx: 1512, dy: 0)), "beside the display")
    }

    /// The icon keeps its frame when the menu bar hides.
    func testAHiddenMenuBarHasNoIcon() {
        XCTAssertFalse(screen(visibleHeight: 950).hasInMenuBar(icon), "beside the notch stays free")
        // Not seen in a real run: no display without a notch was there.
        XCTAssertFalse(screen(visibleHeight: 982, cameraHousingHeight: 0).hasInMenuBar(icon), "no notch")
    }
}

/// How the panel leaves the screen at the end of a meeting. The displays are far outside every real one.
@MainActor
final class SavedPillFlightTests: XCTestCase {
    private let screens = FakeScreens(
        all: [ScreenGeometry(frame: CGRect(x: 40_000, y: 40_000, width: 1440, height: 900),
                             visibleFrame: CGRect(x: 40_000, y: 40_000, width: 1440, height: 875)),
              ScreenGeometry(frame: CGRect(x: 41_440, y: 40_000, width: 1440, height: 900),
                             visibleFrame: CGRect(x: 41_440, y: 40_000, width: 1440, height: 875))],
        mainIndex: 0)
    private let iconInMenuBar = CGRect(x: 41_000, y: 40_876, width: 22, height: 23)
    private var icon: CGRect?
    private var reduceMotion = true
    private let motions = HeldMotions()
    private var flights: [(window: FlightPanel, arrive: @MainActor () -> Void)] = []
    private var endSavedNotice: (@MainActor () -> Void)?
    private var capture: FakeMeetingAudioCapture!
    private var recorder: MeetingRecorder!
    private var panel: MeetingControlsPanel!

    override func setUpWithError() throws {
        let root = try makeTemporaryDirectory()
        capture = FakeMeetingAudioCapture()
        icon = iconInMenuBar
        recorder = MeetingRecorder(
            permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                            microphoneAccess: { .granted }, requestMicrophoneAccess: { true }),
            root: { root }, capture: capture, liveTranscriber: FakeLiveTranscriber(), notifier: FakeNotifier(),
            sleepPreventer: FakeSleepPreventer(), alertStartFailure: { _, _ in .dismiss },
            hostNow: { HostTime(seconds: 1_030) },
            closeSavedNoticeLater: { [unowned self] in endSavedNotice = $0 })
        panel = MeetingControlsPanel(
            recorder: recorder, settings: Settings(defaults: UserDefaults(suiteName: UUID().uuidString)!, loginItem: FakeLoginItem()),
            screens: screens, liveTranslator: FixedLiveTranslator.sample, announce: { _, _ in },
            displayOptions: { [unowned self] in (reduceMotion, true) }, constrainFrame: { $0 },
            runMotion: { [motions] in motions.run($0, $1, $2) },
            runFlight: { [unowned self] in flights.append(($0, $1)) })
        panel.statusIconFrame = { [unowned self] in icon }
        panel.bindRecorder()
    }

    override func tearDown() {
        for flight in flights { flight.window.close() }
        panel.close()
        recorder.shutDown()
    }

    /// Without motions, so that the first one that a test sees is the one of the exit.
    private func showSavedPill() async {
        await recorder.toggleRecording()
        recorder.stopRecording()
        XCTAssertTrue(panel.isVisible)
        reduceMotion = false
    }

    private func attachNotes() throws {
        let session = try MeetingTypedNotesSession(meeting: XCTUnwrap(recorder.activeMeeting))
        panel.attachNotes(MeetingTypedNotesView(session: session, requestUpdate: {}))
        panel.onCloseNotes = { [unowned self] in panel.detachNotes() }
    }

    private func clickClose() throws {
        func find(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.accessibilityLabel() == MeetingPanelCopy.closeButton.label { return button }
            return view.subviews.lazy.compactMap(find).first
        }
        try XCTUnwrap(panel.contentView.flatMap(find)).performClick(nil)
    }

    private func assertFlies(from pill: CGRect, line: UInt = #line) {
        XCTAssertFalse(panel.isVisible, "the panel goes at once", line: line)
        XCTAssertEqual(motions.count, 0, "no fade", line: line)
        XCTAssertEqual(flights.count, 1, line: line)
        XCTAssertEqual(flights.last?.window.isVisible, true, line: line)
        XCTAssertEqual(flights.last?.window.path.start, pill, line: line)
        XCTAssertEqual(flights.last?.window.path.target, iconInMenuBar, line: line)
    }

    private func assertFades(_ why: String, motions expected: Int = 1, line: UInt = #line) {
        XCTAssertTrue(flights.isEmpty, why, line: line)
        XCTAssertTrue(panel.isVisible, "\(why): the fade still runs", line: line)
        XCTAssertEqual(motions.count, expected, why, line: line)
        motions.finish()
        XCTAssertFalse(panel.isVisible, why, line: line)
    }

    // MARK: - When it flies

    func testThePillFliesToTheIconWhenTheNoticeEnds() async throws {
        await showSavedPill()
        let pill = panel.frame

        try XCTUnwrap(endSavedNotice)()

        assertFlies(from: pill)
    }

    func testThePillFliesToTheIconAfterTheCloseButton() async throws {
        await showSavedPill()
        let pill = panel.frame

        try clickClose()

        assertFlies(from: pill)
    }

    // MARK: - When it fades

    func testHidingTheControlsOfARecordingFades() async {
        await recorder.toggleRecording()
        reduceMotion = false

        recorder.dismissControls()

        assertFades("a recording")
    }

    func testClosingAnInterruptionNoticeFades() async throws {
        await recorder.toggleRecording()
        capture.interrupt(reason: "The microphone was disconnected.")
        reduceMotion = false

        try clickClose()

        assertFades("an interruption")
    }

    func testNotesThatLeaveThePanelFade() async throws {
        await recorder.toggleRecording()
        try attachNotes()
        recorder.stopRecording()
        reduceMotion = false
        try XCTUnwrap(endSavedNotice)()
        XCTAssertTrue(panel.isVisible, "open notes stay")

        panel.detachNotes()

        assertFades("open notes")
    }

    func testClosingTheNoticeWithOpenNotesFades() async throws {
        await recorder.toggleRecording()
        try attachNotes()
        recorder.stopRecording()
        reduceMotion = false

        try clickClose()

        assertFades("notes that still close", motions: 2)
    }

    func testAPillWithoutAnIconInTheMenuBarOfItsDisplayFades() async {
        await showSavedPill()
        icon = nil
        recorder.dismissControls()
        assertFades("no icon")
    }

    func testAnIconOutsideTheMenuBarGetsNoFlight() async {
        await showSavedPill()
        icon = CGRect(x: 40_000, y: 39_967, width: 22, height: 23)
        recorder.dismissControls()
        assertFades("no room in the menu bar")
    }

    func testAnIconBelowTheMenuBarOfTheSameDisplayGetsNoFlight() async {
        await showSavedPill()
        icon = iconInMenuBar.offsetBy(dx: 0, dy: -100)
        recorder.dismissControls()
        assertFades("not in the menu bar")
    }

    func testAnIconOnAnotherDisplayGetsNoFlight() async {
        await showSavedPill()
        icon = iconInMenuBar.offsetBy(dx: 1440, dy: 0)
        recorder.dismissControls()
        assertFades("another display")
    }

    // MARK: - When it goes at once

    func testWithReduceMotionThePanelGoesAtOnce() async {
        await showSavedPill()
        reduceMotion = true

        recorder.dismissControls()

        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(flights.isEmpty)
        XCTAssertEqual(motions.count, 0)
    }

    func testAScreenShareTakesThePanelAwayAtOnce() async {
        await showSavedPill()

        recorder.setScreenSharing(true)

        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(flights.isEmpty)
        XCTAssertEqual(motions.count, 0)
    }

    // MARK: - During and after a flight

    func testANewRecordingDuringTheFlightShowsThePanelAtOnce() async throws {
        await recorder.toggleRecording()
        let place = panel.frame
        recorder.stopRecording()
        reduceMotion = false
        recorder.dismissControls()
        let flight = try XCTUnwrap(flights.first)

        await recorder.toggleRecording()

        XCTAssertFalse(flight.window.isVisible)
        for _ in 0..<motions.count { motions.finish() }
        flight.arrive()
        assertShows(at: place)
    }

    /// The fade in is a real animation. In this test host, its animator gives the opacity at its end.
    private func assertShows(at place: CGRect, line: UInt = #line) {
        XCTAssertTrue(panel.isVisible, line: line)
        XCTAssertEqual(panel.frame, place, line: line)
        XCTAssertEqual(panel.animator().alphaValue, 1, line: line)
    }

    func testALateCompletionLeavesTheNextFlightAlone() async throws {
        await showSavedPill()
        recorder.dismissControls()
        reduceMotion = true
        await showSavedPill()
        recorder.dismissControls()
        XCTAssertEqual(flights.map(\.window.isVisible), [false, true])

        flights[0].arrive()

        XCTAssertTrue(flights[1].window.isVisible)
    }

    func testAScreenShareDuringTheFlightEndsIt() async throws {
        await showSavedPill()
        recorder.dismissControls()
        XCTAssertEqual(flights.first?.window.isVisible, true)

        recorder.setScreenSharing(true)

        XCTAssertEqual(flights.first?.window.isVisible, false)
    }

    func testReduceMotionDuringTheFlightEndsIt() async throws {
        await showSavedPill()
        recorder.dismissControls()
        XCTAssertEqual(flights.first?.window.isVisible, true)

        reduceMotion = true
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)

        XCTAssertEqual(flights.first?.window.isVisible, false)
    }

    func testAChangeOfTheDisplaysDuringTheFlightEndsIt() async throws {
        await showSavedPill()
        recorder.dismissControls()
        XCTAssertEqual(flights.first?.window.isVisible, true)

        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)

        XCTAssertEqual(flights.first?.window.isVisible, false)
    }

    func testThePanelShowsAtItsPlaceAfterAFlight() async throws {
        await recorder.toggleRecording()
        let place = panel.frame
        recorder.stopRecording()
        reduceMotion = false
        recorder.dismissControls()
        let flight = try XCTUnwrap(flights.first)
        flight.arrive()
        XCTAssertFalse(flight.window.isVisible)

        reduceMotion = true
        await recorder.toggleRecording()

        assertShows(at: place)
    }
}
