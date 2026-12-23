import Cocoa
import XCTest
@testable import Mysli

final class ScreenshotFlightPathTests: XCTestCase {
    private let left = ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                      visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875))
    private let right = ScreenGeometry(frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
                                       visibleFrame: CGRect(x: 1440, y: 0, width: 1920, height: 1055))
    private let button = CGRect(x: 1300, y: 830, width: 28, height: 28)

    private func path(imageSize: CGSize = CGSize(width: 1600, height: 800),
                      from source: CGRect? = CGRect(x: 100, y: 100, width: 800, height: 600),
                      to button: CGRect?, reduceMotion: Bool = false,
                      hidesMeetingText: Bool = false) -> FlightPath? {
        FlightPath.resolve(imageSize: imageSize, from: source, to: button, in: [left, right],
                           reduceMotion: reduceMotion, hidesMeetingText: hidesMeetingText)
    }

    func testTheFlightStartsWithASmallPictureInTheMiddleOfTheSourceAndEndsAtTheButton() throws {
        let path = try XCTUnwrap(path(to: button))

        XCTAssertEqual(path.start, CGRect(x: 400, y: 350, width: 200, height: 100))
        XCTAssertEqual(path.end, CGPoint(x: 1314, y: 844))
    }

    func testThePictureIsNeverLargerThanItsSource() throws {
        let thumbnail = CGRect(x: 1200, y: 16, width: 120, height: 90)

        let path = try XCTUnwrap(path(from: thumbnail, to: button))

        XCTAssertEqual(path.start, CGRect(x: 1200, y: 31, width: 120, height: 60))
    }

    func testEachReasonStopsTheFlight() {
        XCTAssertNil(path(to: button, reduceMotion: true), "Reduce Motion")
        XCTAssertNil(path(to: button, hidesMeetingText: true), "a screen share hides meeting text")
        XCTAssertNil(path(from: nil, to: button), "no start")
        XCTAssertNil(path(from: .zero, to: button), "empty start")
        XCTAssertNil(path(to: nil), "no button on screen")
        XCTAssertNil(path(to: .zero), "empty button")
        XCTAssertNil(path(imageSize: .zero, to: button), "empty picture")
        XCTAssertNil(path(to: button.offsetBy(dx: 1440, dy: 0)), "another display")
        XCTAssertNil(path(from: CGRect(x: 100, y: 5_000, width: 800, height: 600), to: button), "outside each display")
    }
}

@MainActor
final class ScreenshotFlightTests: MeetingNotesTestCase {
    private let screens = FakeScreens(
        all: [ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                             visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875))],
        mainIndex: 0)
    private let thumbnail = CGRect(x: 1200, y: 16, width: 200, height: 100)
    private var reduceMotion = false
    private var save: (NSImage) throws -> Bool = { _ in false }
    private var settings: Settings!
    /// When true, a motion of the meeting panel waits in `panelMotions`.
    private var panelMoves = false
    private let panelMotions = HeldMotions()
    private var controls: MeetingControlsPanel!
    private var flights: ScreenshotFlights!
    private var started: [(flight: WeakFlight, complete: @MainActor () -> Void)] = []

    @MainActor
    private struct WeakFlight {
        weak var panel: FlightPanel?
        weak var picture: NSView?
        var isShown: Bool { panel?.isVisible == true && picture?.window != nil }
    }

    override class func setUp() {
        super.setUp()
        do { try MainActor.assumeIsolated { try loadMeetingPanelViews() } } catch { XCTFail("\(error)") }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        settings = Settings(defaults: UserDefaults(suiteName: UUID().uuidString)!, loginItem: FakeLoginItem())
        controls = MeetingControlsPanel(recorder: recorder, settings: settings, screens: screens,
                                        liveTranslator: FixedLiveTranslator.sample, announce: { _, _ in },
                                        displayOptions: { [unowned self] in (!panelMoves, true) }, constrainFrame: { $0 },
                                        runMotion: { [panelMotions] in panelMotions.run($0, $1, $2) })
        controls.bindRecorder()
        save = { [unowned self] in try sut.attachScreenshotToActiveMeeting($0) }
        flights = ScreenshotFlights(
            controls: controls, recorder: recorder, save: { [unowned self] in try save($0) }, screens: screens,
            reduceMotion: { [unowned self] in reduceMotion },
            run: { [unowned self] flight, completion in
                started.append((WeakFlight(panel: flight, picture: flight.picture), completion))
            })
    }

    override func tearDown() {
        // The run loop in `super` would draw a panel that is still open.
        recorder.onControlsChange = nil
        controls.close()
        super.tearDown()
        flights = nil
        controls = nil
    }

    private let image = NSImage(cgImage: MockScreenCapture.makeImage(width: 400, height: 200),
                                size: NSSize(width: 400, height: 200))

    private func attach(from source: CGRect?) throws {
        XCTAssertTrue(try flights.attach(image, from: source))
    }

    private func openNotes() throws -> MeetingTypedNotesSession {
        let meeting = try XCTUnwrap(recorder.activeMeeting)
        let session = try sut.typedNotes(for: meeting)
        controls.attachNotes(MeetingTypedNotesView(session: session, requestUpdate: {}))
        return session
    }

    private var notesButton: NSButton? {
        func buttons(_ view: NSView) -> [NSButton] { view.subviews.flatMap { [$0 as? NSButton].compactMap { $0 } + buttons($0) } }
        return controls.contentView.map(buttons)?.first { $0.accessibilityLabel() == MeetingPanelCopy.notesButton.label }
    }

    private var number: String? { notesButton?.title }

    func testThePanelKeepsItsWidthUntilThePictureArrives() async throws {
        await recorder.toggleRecording()
        _ = try openNotes()
        try XCTUnwrap(notesButton).performClick(nil)
        XCTAssertEqual(controls.frame.height, 42, "the notes are folded away")
        // A long time leaves no free room in the pill, so a number on the button makes the pill wider.
        hostTime = hostTime + 45_296
        recorder.pause()
        let widthWithoutNumber = controls.frame.width
        let resizes = expectation(forNotification: NSWindow.didResizeNotification, object: controls)
        resizes.isInverted = true

        try attach(from: thumbnail)

        await fulfillment(of: [resizes], timeout: 0)
        started[0].complete()
        XCTAssertGreaterThan(controls.frame.width, widthWithoutNumber)
    }

    func testTheNumberChangesWhenThePictureArrives() async throws {
        await recorder.toggleRecording()

        try attach(from: thumbnail)

        let flight = try XCTUnwrap(started.first?.flight.panel)
        let button = try XCTUnwrap(controls.notesButtonScreenFrame)
        XCTAssertTrue(flight.frame.contains(thumbnail) && flight.frame.contains(button))
        XCTAssertGreaterThan(flight.level.rawValue, controls.level.rawValue)
        XCTAssertEqual(number, "")

        started[0].complete()
        XCTAssertEqual(number, "1")
    }

    func testTheNumberChangesAtOnceWhenNoFlightRuns() async throws {
        await recorder.toggleRecording()

        try attach(from: nil)
        XCTAssertEqual(number, "1")

        reduceMotion = true
        try attach(from: thumbnail)
        XCTAssertEqual(number, "2")

        reduceMotion = false
        recorder.dismissControls()
        try attach(from: thumbnail)
        XCTAssertEqual(number, "3")
        XCTAssertTrue(started.isEmpty)
    }

    func testAnAttachThatIsNotSavedKeepsTheNumberAndStartsNoFlight() async throws {
        await recorder.toggleRecording()
        let realSave = save
        let failures: [(NSImage) throws -> Bool] = [{ _ in false }, { _ in throw MeetingStepError("Disk full") }]

        for before in ["", "1"] {
            for failure in failures {
                save = failure
                XCTAssertNotEqual(try? flights.attach(image, from: thumbnail), true)
                XCTAssertEqual(number, before)
            }
            XCTAssertTrue(started.isEmpty)
            save = realSave
            try attach(from: nil)
        }
        XCTAssertEqual(number, "2", "a failed attach leaves nothing behind")
    }

    func testWithOpenNotesAnAttachThatIsNotSavedKeepsTheNumber() async throws {
        await recorder.toggleRecording()
        let session = try openNotes()
        session.appendPinnedMoment()
        save = { _ in throw MeetingStepError("Disk full") }

        XCTAssertThrowsError(try flights.attach(image, from: thumbnail))
        XCTAssertEqual(number, "1")

        session.appendPinnedMoment()
        XCTAssertEqual(number, "2")
        XCTAssertTrue(started.isEmpty)
    }

    func testWithOpenNotesTheNumberWaitsForThePictureAlsoWhileTheUserTypes() async throws {
        await recorder.toggleRecording()
        let session = try openNotes()

        try attach(from: thumbnail)
        XCTAssertEqual(number, "")

        session.appendPinnedMoment()
        XCTAssertEqual(number, "1", "the new note only")

        started[0].complete()
        XCTAssertEqual(number, "2")
    }

    func testOpeningTheNotesDuringAFlightDoesNotShowTheNumberEarly() async throws {
        await recorder.toggleRecording()

        try attach(from: thumbnail)
        _ = try openNotes()
        XCTAssertEqual(number, "")

        started[0].complete()
        XCTAssertEqual(number, "1")
    }

    func testNotesThatLeaveThePanelDuringAFlightLeaveNoNumber() async throws {
        await recorder.toggleRecording()
        _ = try openNotes()

        try attach(from: thumbnail)
        controls.detachNotes()
        started[0].complete()
        XCTAssertEqual(number, "", "as without a flight")

        try attach(from: nil)
        XCTAssertEqual(number, "1")
    }

    func testAShareThatStartsDuringAFlightRemovesThePictureAtOnce() async throws {
        await recorder.toggleRecording()
        try attach(from: thumbnail)
        XCTAssertTrue(started[0].flight.isShown)

        recorder.setScreenSharing(true)

        XCTAssertFalse(started[0].flight.isShown)
        XCTAssertEqual(number, "1")

        started[0].complete()
        XCTAssertEqual(number, "1")
    }

    func testThePictureGoesWhenTheNotesButtonGoes() async throws {
        await recorder.toggleRecording()
        try attach(from: thumbnail)
        recorder.dismissControls()
        XCTAssertFalse(started[0].flight.isShown, "the user hid the panel")

        recorder.showControls()
        try attach(from: thumbnail)
        XCTAssertTrue(started[1].flight.isShown)
        recorder.stopRecording()
        XCTAssertFalse(started[1].flight.isShown, "the recording stopped")
    }

    /// The notes are wider than the pill, so near the left edge of the screen they move the pill.
    private let cornerNearTheLeftEdge = CGPoint(x: 300, y: 800)

    private func assertAFlightEndsWhereTheButtonComesToRest(after change: () throws -> Void) throws {
        let button = try XCTUnwrap(notesButton)
        func buttonOnScreen() -> CGRect { controls.convertToScreen(button.convert(button.bounds, to: nil)) }
        let before = buttonOnScreen()
        panelMoves = true

        try change()
        try attach(from: thumbnail)
        let end = try XCTUnwrap(started.last?.flight.panel?.path.target)
        XCTAssertEqual(panelMotions.count, 1)
        panelMotions.finish()

        XCTAssertNotEqual(buttonOnScreen(), before, "the button moves")
        XCTAssertEqual(end, buttonOnScreen())
    }

    func testAFlightWhileTheNotesOpenEndsWhereTheButtonComesToRest() async throws {
        settings.meetingControlsTopRight = cornerNearTheLeftEdge
        await recorder.toggleRecording()
        try assertAFlightEndsWhereTheButtonComesToRest { _ = try openNotes() }
    }

    func testAFlightWhileTheNotesCloseEndsWhereTheButtonComesToRest() async throws {
        settings.meetingControlsTopRight = cornerNearTheLeftEdge
        await recorder.toggleRecording()
        _ = try openNotes()
        try assertAFlightEndsWhereTheButtonComesToRest { notesButton?.performClick(nil) }
    }

    func testAPanelThatFadesOutGetsNoFlight() async throws {
        await recorder.toggleRecording()
        panelMoves = true
        recorder.dismissControls()
        XCTAssertTrue(controls.isVisible, "the fade still runs")

        try attach(from: thumbnail)

        XCTAssertTrue(started.isEmpty)
        XCTAssertEqual(number, "1")
    }

    func testAFlightEndsWhenThePanelStartsToFadeOut() async throws {
        await recorder.toggleRecording()
        panelMoves = true
        try attach(from: thumbnail)
        XCTAssertTrue(started[0].flight.isShown)

        recorder.dismissControls()

        XCTAssertTrue(controls.isVisible, "the fade still runs")
        XCTAssertFalse(started[0].flight.isShown)
        XCTAssertEqual(number, "1")
    }

    func testTwoQuickAttachesEndWithTheRightNumberInEachOrder() async throws {
        await recorder.toggleRecording()

        try attach(from: thumbnail)
        try attach(from: thumbnail)
        started[0].complete()
        XCTAssertEqual(number, "1")
        started[1].complete()
        XCTAssertEqual(number, "2")

        try attach(from: thumbnail)
        try attach(from: thumbnail)
        started[3].complete()
        XCTAssertEqual(number, "3")
        started[2].complete()
        XCTAssertEqual(number, "4")
    }

    func testOneFlightTooManyFinishesOnlyTheOldest() async throws {
        await recorder.toggleRecording()

        for _ in 0...ScreenshotFlights.limit { try attach(from: thumbnail) }

        XCTAssertEqual(started.map(\.flight.isShown), [false, true, true, true])
        XCTAssertEqual(number, "1")

        for flight in started { flight.complete() }
        XCTAssertEqual(number, "4")
    }

    func testTheWindowAndThePictureAreReleasedAfterTheFlight() async throws {
        await recorder.toggleRecording()
        try autoreleasepool {
            try attach(from: thumbnail)
            XCTAssertTrue(started[0].flight.isShown)
            started[0].complete()
        }

        XCTAssertNil(started[0].flight.panel)
        XCTAssertNil(started[0].flight.picture)
    }
}
