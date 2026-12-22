import Carbon.HIToolbox
import XCTest
@testable import Mysli

/// A screen layout a test can change, for display changes.
private final class TestScreens: Screens {
    var all: [ScreenGeometry]
    var mainIndex: Int? = 0

    init(_ all: [ScreenGeometry]) { self.all = all }
}

private final class InertRemoteRecognizer: LiveRemoteRecognizing, @unchecked Sendable {
    func isAvailable() async -> Bool { false }
    func loadSession() async throws -> any LiveRemoteSession {
        throw MeetingStepError("Unused in test")
    }
}

private final class ImmediateWhisperLiveTranscriber: AutomaticLiveTranscribing, @unchecked Sendable {
    func updates(audio: [MeetingTrack: AsyncStream<WrittenAudio>],
                 languageOverride: @escaping @Sendable () -> String?) -> AsyncStream<LiveUpdate> {
        AsyncStream { continuation in
            continuation.yield(.started)
        }
    }
}

/// Holds each motion until the test ends it. In a separate program on macOS 27.3, `animator().setFrame` returned
/// at once with the frame unchanged, a new animation or one without a duration ended the old one and called its
/// completion, and the window had its target frame at the completion.
@MainActor
private final class HeldMotions {
    private var held: [(changes: () -> Void, completion: () -> Void)] = []
    var count: Int { held.count }

    func run(_ duration: TimeInterval, _ changes: @escaping () -> Void, _ completion: @escaping () -> Void) {
        held.append((changes, completion))
    }

    /// The newest motion reaches its target.
    func finish() {
        guard let motion = held.last else { return XCTFail("no motion runs") }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            motion.changes()
        }
        motion.completion()
    }

    /// The completion of a motion that another one, or a stop, replaced.
    func completeLate(_ index: Int) { held[index].completion() }
}

private final class EventRecorderView: NSView {
    private(set) var received: [NSEvent.EventType] = []
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
    override func mouseDown(with event: NSEvent) { received.append(event.type) }
    override func keyDown(with event: NSEvent) { received.append(event.type) }
}

@MainActor
final class MeetingControlsPanelTests: XCTestCase {
    private static let suite = "MeetingControlsPanelTests"
    private let primary = ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                         visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875))
    private let right = ScreenGeometry(frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
                                       visibleFrame: CGRect(x: 1440, y: 0, width: 1920, height: 1055))
    /// The pill's height in every state without a note.
    private let pillHeight: CGFloat = 42

    private var root: URL!
    private var capture: FakeMeetingAudioCapture!
    private var liveTranscriber: FakeLiveTranscriber!
    private var liveTranslator: FakeLiveTranslator!
    private var microphone = MicrophoneAccess.granted
    private var answerMicrophonePrompt: () async -> Bool = { true }
    private var hostTime = HostTime(seconds: 1_000)
    private var defaults: UserDefaults!
    private var settings: Settings!
    private var screens: TestScreens!
    private var announcements: [(text: String, priority: NSAccessibilityPriorityLevel)] = []
    private var reduceMotion = true
    private var reduceTransparency = false
    private let motions = HeldMotions()
    /// The pointer the panel's drags read, in screen coordinates.
    private var mouseLocation = CGPoint.zero
    private var recorder: MeetingRecorder!
    private var sut: MeetingControlsPanel!

    override func setUpWithError() throws {
        root = try makeTemporaryDirectory().appendingPathComponent("Meetings", isDirectory: true)
        capture = FakeMeetingAudioCapture()
        liveTranscriber = FakeLiveTranscriber()
        liveTranslator = FakeLiveTranslator()
        defaults = UserDefaults(suiteName: Self.suite)!
        defaults.removePersistentDomain(forName: Self.suite)
        settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        screens = TestScreens([primary])
        recorder = MeetingRecorder(
            permissions: PermissionsManager(
                accessibilityTrust: { .wholeMac },
                hasScreenCaptureAccess: { true },
                microphoneAccess: { [unowned self] in microphone },
                requestMicrophoneAccess: { [unowned self] in await answerMicrophonePrompt() }),
            root: { [unowned self] in root },
            capture: capture,
            liveTranscriber: liveTranscriber,
            notifier: FakeNotifier(),
            sleepPreventer: FakeSleepPreventer(),
            alertStartFailure: { _, _ in .dismiss },
            hostNow: { [unowned self] in hostTime },
            closeSavedNoticeLater: { _ in })
        sut = MeetingControlsPanel(
            recorder: recorder, settings: settings, screens: screens, liveTranslator: liveTranslator,
            announce: { [unowned self] in announcements.append(($0, $1)) },
            displayOptions: { [unowned self] in (reduceMotion, reduceTransparency) },
            mouseLocation: { [unowned self] in mouseLocation },
            constrainFrame: { $0 },
            runMotion: { [motions] in motions.run($0, $1, $2) })
        sut.bindRecorder()
    }

    override func tearDown() {
        sut.close()
        recorder.shutDown()
        defaults.removePersistentDomain(forName: Self.suite)
    }

    private func startMeeting() async {
        await recorder.toggleRecording()
    }

    /// Sends one live result and waits until the recorder applied it. The host time is set
    /// half a second after the result, so it is never behind.
    private func deliver(_ track: MeetingTrack, _ text: String, from start: TimeInterval, to end: TimeInterval,
                         isFinal: Bool = true, at host: HostTime? = nil) async {
        hostTime = host ?? HostTime(seconds: 1_000 + end + 0.5)
        let before = recorder.livePreview
        liveTranscriber.send(.result(LiveResult(track: track, start: start, end: end, text: text, isFinal: isFinal,
                                                finalizedThrough: isFinal ? end : start)))
        await waitUntil { recorder.livePreview != before }
    }

    private func views(in view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { views(in: $0) }
    }

    private var allViews: [NSView] { views(in: sut.contentView!) }

    private func button(_ label: String) -> NSButton? {
        allViews.compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == label && !$0.isHiddenOrHasHiddenAncestor }
    }

    private var transcript: NSTextView {
        let text = allViews.compactMap { $0 as? NSTextView }.first { $0.accessibilityLabel() == "Live transcript draft" }
        XCTAssertNotNil(text, "the panel has a transcript")
        return text ?? NSTextView()
    }

    private var transcriptIsShown: Bool { !transcript.isHiddenOrHasHiddenAncestor }

    private var returnToLiveTitle: String? {
        allViews.compactMap { $0 as? NSButton }
            .first { $0.title.hasPrefix("Return to live") && !$0.isHiddenOrHasHiddenAncestor }?.title
    }

    private func rowTexts() -> [String] {
        transcript.string.components(separatedBy: "\n")
    }

    private var lastRowIsVisible: Bool {
        transcript.visibleRect.maxY >= transcript.bounds.maxY - 4
    }

    /// The pill's top-right corner while the drawer is closed.
    private var pillTopRight: CGPoint { CGPoint(x: sut.frame.maxX, y: sut.frame.maxY) }

    /// The event's window location only picks the view under the pointer.
    private func mouse(_ type: NSEvent.EventType, at screenPoint: CGPoint) {
        mouseLocation = screenPoint
        sut.sendEvent(mouseEvent(type, at: screenPoint))
    }

    private func mouseEvent(_ type: NSEvent.EventType, at screenPoint: CGPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: sut.convertPoint(fromScreen: screenPoint),
                           modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: sut.windowNumber, context: nil, eventNumber: 0,
                           clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
    }

    private func key(_ keyCode: Int, _ characters: String) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                         windowNumber: sut.windowNumber, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(keyCode))!
    }

    func testThePanelIsOnScreenWhileRecordingAndOffScreenWhenIdleOrDismissed() async {
        XCTAssertFalse(sut.isVisible)

        await startMeeting()
        XCTAssertTrue(sut.isVisible)

        recorder.dismissControls()
        XCTAssertFalse(sut.isVisible)

        recorder.showControls()
        XCTAssertTrue(sut.isVisible)

        recorder.stopRecording()
        XCTAssertTrue(sut.isVisible, "the saved notice")

        recorder.dismissControls()
        XCTAssertFalse(sut.isVisible)
    }

    func testShowingItDoesNotMakeItTheKeyWindow() async {
        await startMeeting()

        XCTAssertTrue(sut.isVisible)
        XCTAssertFalse(sut.isKeyWindow)
    }

    func testThePauseButtonReadsResumeWithATextLabelWhilePaused() async throws {
        await startMeeting()
        let pause = try XCTUnwrap(button("Pause recording"))
        XCTAssertEqual(pause.title, "")

        hostTime = hostTime + 10
        recorder.pause()

        XCTAssertNil(button("Pause recording"))
        XCTAssertEqual(button("Resume recording")?.title, "Resume")
    }

    func testThePauseButtonAsksTheRecorderToToggleAndDecidesNothingFromWhatItShows() async throws {
        await startMeeting()
        let pause = try XCTUnwrap(button("Pause recording"))

        hostTime = hostTime + 10
        pause.performClick(nil)
        XCTAssertEqual(recorder.phase, .paused)

        // The menu resumes while the panel does not redraw, so the button still shows Resume.
        recorder.onControlsChange = nil
        hostTime = hostTime + 10
        recorder.resume()
        hostTime = hostTime + 10
        pause.performClick(nil)

        XCTAssertEqual(recorder.phase, .paused)
    }

    func testTheStopButtonStopsTheRecording() async throws {
        await startMeeting()

        try XCTUnwrap(button("Stop recording")).performClick(nil)

        XCTAssertEqual(recorder.phase, .idle)
    }

    func testWriteNotesHasItsOwnActionAndLeavesTheTranscriptAvailable() async throws {
        var requests = 0
        sut.onWriteNotes = { requests += 1 }
        await startMeeting()
        try XCTUnwrap(button("Write meeting notes")).performClick(nil)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(recorder.phase, .recording)
        try XCTUnwrap(button("Show live transcript")).performClick(nil)
        XCTAssertTrue(transcriptIsShown)
    }

    func testPauseAndStopAreOffWhileStarting() async throws {
        microphone = .notDetermined
        var prompt: CheckedContinuation<Bool, Never>?
        answerMicrophonePrompt = { await withCheckedContinuation { prompt = $0 } }
        let start = Task { await recorder.toggleRecording() }
        await waitUntil { prompt != nil }

        XCTAssertTrue(sut.isVisible)
        XCTAssertEqual(button("Pause recording")?.isEnabled, false)
        XCTAssertEqual(button("Stop recording")?.isEnabled, false)
        XCTAssertEqual(button("Hide panel")?.isEnabled, false)
        XCTAssertEqual(sut.frame.width, MeetingControlsPanel.Layout.startingWidth)

        microphone = .granted
        prompt?.resume(returning: true)
        await start.value
        XCTAssertEqual(button("Pause recording")?.isEnabled, true)
        XCTAssertEqual(button("Hide panel")?.isEnabled, true)
        XCTAssertEqual(sut.frame.width, MeetingControlsPanel.Layout.recordingWidth)
    }

    func testCompactPillHideButtonHidesWithoutOpeningDrawerAndFitsAllLabelsWithoutTruncation() async throws {
        func assertPillLabelsFit() throws {
            let root = try XCTUnwrap(sut.contentView)
            root.layoutSubtreeIfNeeded()
            let labels = allViews.compactMap { $0 as? NSTextField }
                .filter { !$0.isHiddenOrHasHiddenAncestor && !$0.stringValue.isEmpty }
            XCTAssertFalse(labels.isEmpty)
            for label in labels {
                XCTAssertGreaterThanOrEqual(label.frame.width + 0.5, label.intrinsicContentSize.width,
                                            "Truncated pill label: \(label.stringValue)")
            }
        }

        microphone = .notDetermined
        var prompt: CheckedContinuation<Bool, Never>?
        answerMicrophonePrompt = { await withCheckedContinuation { prompt = $0 } }
        let start = Task { await recorder.toggleRecording() }
        await waitUntil { prompt != nil }
        try assertPillLabelsFit()

        microphone = .granted
        prompt?.resume(returning: true)
        await start.value
        hostTime = hostTime + 245 // 4:05
        recorder.onControlsChange?()
        XCTAssertFalse(transcriptIsShown)
        XCTAssertEqual(sut.frame.width, 292)
        try assertPillLabelsFit()

        recorder.pause()
        XCTAssertEqual(sut.frame.width, 360)
        try assertPillLabelsFit()

        // Multi-hour timers also fit without truncating "Paused".
        recorder.resume()
        hostTime = hostTime + 45_296
        recorder.pause()
        XCTAssertGreaterThanOrEqual(sut.frame.width, 360)
        try assertPillLabelsFit()

        let compactHide = try XCTUnwrap(button("Hide panel"))
        XCTAssertEqual(compactHide.title, "")
        XCTAssertEqual(compactHide.frame.size, NSSize(width: 28, height: 28))
        compactHide.performClick(nil)
        XCTAssertFalse(sut.isVisible)
        XCTAssertEqual(recorder.phase, .paused)
    }

    func testTheNoticesHaveACloseButtonThatClosesThePanel() async throws {
        await startMeeting()
        XCTAssertNil(button("Close"))

        recorder.stopRecording()
        XCTAssertNil(button("Pause recording"))
        XCTAssertNil(button("Stop recording"))
        try XCTUnwrap(button("Close")).performClick(nil)

        XCTAssertFalse(sut.isVisible)
        XCTAssertNil(recorder.controls)
    }

    func testTheTimeHasAVoiceOverLabel() async throws {
        await startMeeting()
        hostTime = hostTime + 245

        recorder.onControlsChange?()

        let time = try XCTUnwrap(allViews.compactMap { $0 as? NSTextField }.first { $0.stringValue == RecordedTime.format(245) })
        XCTAssertFalse(time.accessibilityLabel()?.isEmpty ?? true)
    }

    func testTranscriptTextIsSelectableAndOtherLabelsAreReadOnly() async {
        await startMeeting()
        sut.openTranscript()
        await deliver(.system, "Let's ship on Friday.", from: 0, to: 2)
        await deliver(.microphone, "Sounds good to me", from: 4, to: 6, isFinal: false)

        XCTAssertTrue(rowTexts().contains("Let's ship on Friday."))
        XCTAssertTrue(rowTexts().contains("Sounds good to me…"))
        let fields = allViews.compactMap { $0 as? NSTextField }
        XCTAssertFalse(fields.isEmpty)
        XCTAssertTrue(fields.allSatisfy { !$0.isSelectable && !$0.isEditable })
        XCTAssertTrue(transcript.isSelectable)
        XCTAssertFalse(transcript.isEditable)
    }

    func testTheDrawerIsClosedAtTheStartOfAMeeting() async {
        await startMeeting()
        XCTAssertFalse(transcriptIsShown)
        XCTAssertEqual(sut.frame.height, pillHeight)

        sut.openTranscript()
        XCTAssertTrue(transcriptIsShown)
        XCTAssertEqual(sut.frame.height, pillHeight + 280)

        recorder.stopRecording()
        recorder.dismissControls()
        await startMeeting()

        XCTAssertFalse(transcriptIsShown)
        XCTAssertEqual(sut.frame.height, pillHeight)
    }

    func testTheTranscriptButtonOpensAndClosesTheDrawer() async throws {
        await startMeeting()

        try XCTUnwrap(button("Show live transcript")).performClick(nil)
        XCTAssertTrue(transcriptIsShown)

        try XCTUnwrap(button("Hide live transcript")).performClick(nil)
        XCTAssertFalse(transcriptIsShown)
    }

    func testContentCommandsLeaveRecorderStateAloneAndSurviveHideAndShow() async throws {
        await startMeeting()
        let controls = recorder.controls
        let session = recorder.activeSessionID
        sut.openTranscript()
        XCTAssertTrue(transcriptIsShown)
        XCTAssertEqual(recorder.controls, controls)
        recorder.dismissControls()
        XCTAssertFalse(sut.isVisible)
        recorder.showControls()
        XCTAssertTrue(sut.isVisible)
        XCTAssertTrue(transcriptIsShown)
        sut.cancelOperation(nil)
        XCTAssertFalse(transcriptIsShown)
        XCTAssertEqual(recorder.controls, controls)
        XCTAssertEqual(recorder.activeSessionID, session)
    }

    func testHidePanelHidesItAndRecordingGoesOn() async throws {
        await startMeeting()
        sut.openTranscript()

        try XCTUnwrap(button("Hide panel")).performClick(nil)

        XCTAssertFalse(sut.isVisible)
        XCTAssertEqual(recorder.phase, .recording)
    }

    func testHideInTheTranscriptHeaderClosesOnlyTheTranscript() async throws {
        await startMeeting()
        sut.openTranscript()

        try XCTUnwrap(allViews.compactMap { $0 as? NSButton }.first { $0.title == "Hide" && !$0.isHiddenOrHasHiddenAncestor })
            .performClick(nil)

        XCTAssertTrue(sut.isVisible)
        XCTAssertFalse(transcriptIsShown)
        XCTAssertEqual(sut.frame.height, pillHeight)
    }

    func testTheMicrophoneWarningMakesRoomInThePillAndGoesAway() async throws {
        await startMeeting()
        let recording = try XCTUnwrap(capture.recordings.last)
        recording.activity = MicrophoneActivity()
        hostTime = hostTime + 10
        recorder.onControlsChange?()
        let warning = try XCTUnwrap(allViews.first {
            ($0 as? NSTextField)?.stringValue == MeetingPanelCopy.silentMicrophone && !$0.isHiddenOrHasHiddenAncestor
        })
        XCTAssertGreaterThan(sut.frame.height, pillHeight)
        XCTAssertTrue(sut.contentView!.bounds.contains(warning.convert(warning.bounds, to: sut.contentView)))

        recording.activity = MicrophoneActivity(lastBuffer: hostTime, lastSound: hostTime)
        recorder.onControlsChange?()
        XCTAssertTrue(warning.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(sut.frame.height, pillHeight)
    }

    func testRecordTheRestInTheInterruptionNoticeStartsANewRecording() async throws {
        await startMeeting()
        capture.interrupt(reason: "The microphone was disconnected.")
        let rest = try XCTUnwrap(button("Record the rest of the meeting"))
        XCTAssertTrue(sut.contentView!.bounds.contains(rest.convert(rest.bounds, to: sut.contentView)))

        rest.performClick(nil)

        await waitUntil { recorder.phase == .recording }
        XCTAssertEqual(capture.recordings.count, 2)
    }

    func testTheSavedNoticeOpensNotesThatAreNotSaved() async throws {
        var opened: [MeetingFolder] = []
        sut.onOpenUnsavedNotes = { opened.append($0) }
        recorder.hasUnsavedNotes = { _ in true }
        await startMeeting()
        let meeting = try XCTUnwrap(recorder.activeMeeting)
        recorder.stopRecording()

        try XCTUnwrap(button("Open the notes that are not saved")).performClick(nil)

        XCTAssertEqual(opened, [meeting])
    }

    func testTheDrawerSaysWhyThereIsNoTextAndShowsTheLag() async {
        await startMeeting()
        sut.openTranscript()
        XCTAssertTrue(allViews.contains { ($0 as? NSTextField)?.stringValue == "Preparing live transcript" && !$0.isHiddenOrHasHiddenAncestor })

        await deliver(.system, "Late words", from: 0, to: 2, at: HostTime(seconds: 1_008))

        XCTAssertFalse(allViews.contains { ($0 as? NSTextField)?.stringValue == "Preparing live transcript" && !$0.isHiddenOrHasHiddenAncestor })
        XCTAssertTrue(allViews.contains { ($0 as? NSTextField)?.stringValue == "6 s behind" && !$0.isHiddenOrHasHiddenAncestor })
    }

    func testScrollingBackStopsFollowingAndEndReturnsToLive() async throws {
        await startMeeting()
        sut.openTranscript()
        for row in 0..<16 {
            let start = TimeInterval(row * 4)
            await deliver(row.isMultiple(of: 2) ? .system : .microphone,
                          "Row \(row) has enough words to wrap onto a second line in the drawer.",
                          from: start, to: start + 2)
        }
        XCTAssertTrue(lastRowIsVisible)
        XCTAssertNil(returnToLiveTitle)

        let clip = try XCTUnwrap(transcript.enclosingScrollView?.contentView)
        clip.scroll(to: .zero)
        transcript.enclosingScrollView?.reflectScrolledClipView(clip)
        XCTAssertEqual(returnToLiveTitle, "Return to live")

        await deliver(.system, "One more.", from: 64, to: 66)
        await deliver(.microphone, "And another.", from: 68, to: 70)
        XCTAssertEqual(returnToLiveTitle, "Return to live · 2 new")
        XCTAssertFalse(lastRowIsVisible)

        sut.keyDown(with: key(kVK_End, "\u{F72B}"))

        XCTAssertNil(returnToLiveTitle)
        XCTAssertTrue(lastRowIsVisible)
    }

    func testStateChangesAreAnnouncedAndTranscriptRowsAreNot() async {
        await startMeeting()
        XCTAssertEqual(announcements.count, 1, "start")
        announcements = []

        hostTime = hostTime + 10
        recorder.pause()
        XCTAssertEqual(announcements.count, 1, "pause")

        hostTime = hostTime + 10
        recorder.resume()
        XCTAssertEqual(announcements.count, 2, "resume")
        announcements = []
        sut.openTranscript()
        await deliver(.system, "Let's ship on Friday.", from: 0, to: 2)
        hostTime = hostTime + 1
        recorder.onControlsChange?()
        XCTAssertTrue(announcements.isEmpty)

        capture.interrupt(reason: "The microphone was disconnected.")
        XCTAssertEqual(announcements.count, 1, "interruption")
    }

    func testWithReduceMotionTheDrawerOpensWithoutAFrameAnimation() async {
        reduceMotion = true
        await startMeeting()
        let closed = sut.frame

        let start = Date()
        sut.openTranscript()

        XCTAssertLessThan(Date().timeIntervalSince(start), 0.1)
        XCTAssertEqual(motions.count, 0)
        XCTAssertEqual(sut.frame.height, closed.height + 280)
        XCTAssertEqual(sut.frame.maxY, closed.maxY)
    }

    func testWithReduceTransparencyThePillHasNoGlass() async {
        await startMeeting()
        XCTAssertTrue(allViews.contains { $0 is NSGlassEffectView })

        reduceTransparency = true
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                   object: NSWorkspace.shared)

        XCTAssertFalse(allViews.contains { $0 is NSGlassEffectView })
        XCTAssertNotNil(button("Pause recording"))
    }

    func testShowingAndOpeningTheDrawerWriteNothingToSettings() async {
        await startMeeting()
        sut.openTranscript()
        sut.cancelOperation(nil)

        XCTAssertEqual(pillTopRight, CGPoint(x: 1424, y: 859))
        XCTAssertNil(defaults.object(forKey: "meetingControlsTopRight"))
        XCTAssertNil(defaults.object(forKey: "meetingTranscriptHeight"))
        XCTAssertNil(defaults.object(forKey: "liveTranslationTarget"))
    }

    func testAScreenChangeMovesThePillOnScreenAndKeepsTheSavedPosition() async {
        settings.meetingControlsTopRight = CGPoint(x: 2000, y: 600)
        screens.all = [primary, right]
        await startMeeting()
        XCTAssertEqual(pillTopRight, CGPoint(x: 2000, y: 600))

        screens.all = [primary]
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)

        XCTAssertEqual(pillTopRight, CGPoint(x: 1424, y: 859))
        XCTAssertEqual(settings.meetingControlsTopRight, CGPoint(x: 2000, y: 600))
        XCTAssertNil(defaults.object(forKey: "meetingTranscriptHeight"))
    }

    func testTheEndOfADragWritesThePositionOnce() async {
        await startMeeting()
        let grab = CGPoint(x: sut.frame.minX + 4, y: sut.frame.maxY - 4)

        mouse(.leftMouseDown, at: grab)
        mouse(.leftMouseDragged, at: CGPoint(x: grab.x - 100, y: grab.y - 50))
        XCTAssertEqual(pillTopRight, CGPoint(x: 1324, y: 809))
        XCTAssertNil(settings.meetingControlsTopRight, "nothing is written while dragging")
        mouse(.leftMouseDragged, at: CGPoint(x: grab.x - 200, y: grab.y - 100))
        mouse(.leftMouseUp, at: CGPoint(x: grab.x - 200, y: grab.y - 100))

        XCTAssertEqual(pillTopRight, CGPoint(x: 1224, y: 759))
        XCTAssertEqual(settings.meetingControlsTopRight, CGPoint(x: 1224, y: 759))
    }

    func testADragOffTheScreenSavesThePositionClampedOnScreen() async {
        await startMeeting()
        let grab = CGPoint(x: sut.frame.minX + 4, y: sut.frame.maxY - 4)

        mouse(.leftMouseDown, at: grab)
        mouse(.leftMouseDragged, at: CGPoint(x: grab.x + 100, y: grab.y))
        mouse(.leftMouseUp, at: CGPoint(x: grab.x + 100, y: grab.y))

        XCTAssertEqual(settings.meetingControlsTopRight, CGPoint(x: 1440, y: 859))
        XCTAssertEqual(pillTopRight, CGPoint(x: 1440, y: 859))
    }

    func testAClickOnThePillWritesNothing() async {
        await startMeeting()
        let grab = CGPoint(x: sut.frame.minX + 4, y: sut.frame.maxY - 4)

        mouse(.leftMouseDown, at: grab)
        mouse(.leftMouseUp, at: grab)

        XCTAssertNil(defaults.object(forKey: "meetingControlsTopRight"))
    }

    func testTheEndOfAResizeWritesTheHeightOnce() async {
        await startMeeting()
        sut.openTranscript()
        let grip = CGPoint(x: sut.frame.midX, y: sut.frame.minY + 4)

        mouse(.leftMouseDown, at: grip)
        mouse(.leftMouseDragged, at: CGPoint(x: grip.x, y: grip.y - 40))
        XCTAssertEqual(sut.frame.height, pillHeight + 320)
        XCTAssertNil(defaults.object(forKey: "meetingTranscriptHeight"), "nothing is written while resizing")
        mouse(.leftMouseDragged, at: CGPoint(x: grip.x, y: grip.y - 60))
        mouse(.leftMouseUp, at: CGPoint(x: grip.x, y: grip.y - 60))

        XCTAssertEqual(sut.frame.height, pillHeight + 340)
        XCTAssertEqual(settings.meetingTranscriptHeight, 340)
    }

    func testTheSavedHeightIsUsed() async {
        settings.meetingTranscriptHeight = 350
        await startMeeting()

        sut.openTranscript()

        XCTAssertEqual(sut.frame.height, pillHeight + 350)
    }

    func testRestoreDefaultPositionMovesThePillBackAndForgetsTheSavedOne() async {
        settings.meetingControlsTopRight = CGPoint(x: 1000, y: 500)
        await startMeeting()
        XCTAssertEqual(pillTopRight, CGPoint(x: 1000, y: 500))

        recorder.onControlsRequest?(.restoreDefaultPosition)

        XCTAssertEqual(pillTopRight, CGPoint(x: 1424, y: 859))
        XCTAssertNil(settings.meetingControlsTopRight)
    }

    /// Writes one PNG per state, in light and dark, when MYSLI_PANEL_SNAPSHOTS names a folder:
    ///
    ///     TEST_RUNNER_MYSLI_PANEL_SNAPSHOTS="$HOME/panel-snapshots" xcodebuild -project Mysli.xcodeproj \
    ///         -scheme Mysli test -only-testing:MysliTests/MeetingControlsPanelTests/testWritesAPictureOfEachState
    func testWritesAPictureOfEachState() async throws {
        let folder = try pictureFolder("MYSLI_PANEL_SNAPSHOTS",
                                       skipMessage: "Set MYSLI_PANEL_SNAPSHOTS to a folder to write pictures of the panel.")
        // The margin of desktop around the panel keeps text on a transparent background readable.
        func snap(_ name: String) throws {
            let view = try XCTUnwrap(sut.contentView)
            let margin: CGFloat = 24
            try writePictures(of: [(view, NSPoint(x: margin, y: margin))],
                              size: NSSize(width: view.bounds.width + 2 * margin, height: view.bounds.height + 2 * margin),
                              backdrop: pictureDesktop, named: name, in: folder)
        }

        microphone = .notDetermined
        var prompt: CheckedContinuation<Bool, Never>?
        answerMicrophonePrompt = { await withCheckedContinuation { prompt = $0 } }
        let start = Task { await recorder.toggleRecording() }
        await waitUntil { prompt != nil }
        try snap("01-starting")
        microphone = .granted
        prompt?.resume(returning: true)
        await start.value

        hostTime = HostTime(seconds: 1_000 + 636)
        recorder.onControlsChange?()
        try snap("02-recording")

        sut.openTranscript()
        try snap("03-preview-loading")

        liveTranscriber.send(.unavailable("Live text is not available for Finnish (Finland)."))
        await waitUntil { recorder.livePreview?.status != .preparing }
        try snap("04-unavailable")

        recorder.stopRecording()
        try snap("05-saved")
        recorder.dismissControls()

        hostTime = HostTime(seconds: 1_000)
        await startMeeting()
        sut.openTranscript()
        await deliver(.system, "Okay, I think everyone's here. Let's start with the release date for 2.4.", from: 1, to: 5)
        await deliver(.microphone, "Sure. The plan is still to cut the release branch on Thursday.", from: 6, to: 10)
        await deliver(.system, "Is QA comfortable with Thursday, or do they need the extra week?", from: 11, to: 15)
        await deliver(.microphone, "They asked for two more days for the sync tests.", from: 16, to: 19)
        hostTime = HostTime(seconds: 1_020)
        recorder.pause()
        hostTime = HostTime(seconds: 1_050)
        recorder.resume()
        // File positions after the resume are 3 s later than the recorded time.
        await deliver(.system, "Two days is fine. What about the onboarding changes?", from: 24, to: 27,
                      at: HostTime(seconds: 1_054.5))
        await deliver(.system, "Can we ship onboarding behind a flag if legal is late?", from: 28, to: 31,
                      at: HostTime(seconds: 1_058.5))
        await deliver(.microphone, "We can. The flag already exists, it just defaults to", from: 33, to: 36,
                      isFinal: false, at: HostTime(seconds: 1_063.5))
        try snap("06-recording-open")

        await deliver(.system, "Good, then let's keep the date.", from: 37, to: 39, at: HostTime(seconds: 1_072))
        try snap("07-behind")

        recorder.pause()
        try snap("08-paused-open")
        sut.cancelOperation(nil)
        try snap("09-paused")
        hostTime = HostTime(seconds: 1_073)
        recorder.resume()
        sut.openTranscript()

        let clip = try XCTUnwrap(transcript.enclosingScrollView?.contentView)
        clip.scroll(to: .zero)
        transcript.enclosingScrollView?.reflectScrolledClipView(clip)
        // After the second resume, file positions are 6 s later than the recorded time.
        await deliver(.system, "Agreed, Thursday it is.", from: 48, to: 48.4, at: HostTime(seconds: 1_073.5))
        try snap("10-scrolled-back")

        capture.interrupt(reason: "The microphone was disconnected.")
        try snap("11-interrupted")

        recorder.hasUnsavedNotes = { _ in true }
        sut.reload()
        try snap("12-interrupted-unsaved-notes")

        await startMeeting()
        capture.recordings.last?.activity = MicrophoneActivity()
        hostTime = hostTime + 10
        recorder.onControlsChange?()
        try snap("13-no-microphone")
        sut.openTranscript()
        try snap("14-no-microphone-open")

        recorder.stopRecording()
        try snap("15-saved-unsaved-notes")
    }

    func testChoosingATranslationTargetTranslatesRemoteRowsInlineAndNextMeetingStartsClosed() async throws {
        liveTranslator.detected["잠깐만요, 확인해 볼게요."] = Locale.Language(identifier: "ko")
        liveTranslator.translations["잠깐만요, 확인해 볼게요."] = "Wait a moment, let me check."
        await startMeeting()
        sut.openTranscript()
        await deliver(.system, "잠깐만요, 확인해 볼게요.", from: 0, to: 2)

        let popUp = try XCTUnwrap(allViews.compactMap { $0 as? NSPopUpButton }
            .first { $0.accessibilityLabel() == "Live translation" && !$0.isHiddenOrHasHiddenAncestor })
        await waitUntil { popUp.itemArray.contains { ($0.representedObject as? String) == "en" } }
        let englishItem = try XCTUnwrap(popUp.itemArray.first { ($0.representedObject as? String) == "en" })
        popUp.select(englishItem)
        popUp.sendAction(popUp.action, to: popUp.target)

        await waitUntil { self.rowTexts().contains("→ Wait a moment, let me check.") }
        XCTAssertEqual(settings.liveTranslationTarget?.languageCode?.identifier, "en")

        recorder.stopRecording()
        recorder.dismissControls()
        await startMeeting()
        XCTAssertFalse(transcriptIsShown)
    }

    func testLiveRemoteWhisperWorkerRunsOnlyWhenAppleDrivesTheLiveTranscript() async {
        func runCase(appleHasModel: Bool) async -> Int {
            var workerStarts = 0
            let worker = LiveRemoteWhisperWorker(
                recognizer: InertRemoteRecognizer(),
                frameCount: { _ in
                    workerStarts += 1
                    return 0
                },
                readSamples: { _, _ in [] },
                wait: {}
            )
            let localRecorder = MeetingRecorder(
                permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                                microphoneAccess: { .granted }),
                root: { [unowned self] in root },
                language: { .locale(Locale(identifier: "fi")) },
                capture: FakeMeetingAudioCapture(),
                liveTranscriber: FixedLanguageLiveTranscriber(apple: FakeLiveTranscriber(),
                                                              whisper: ImmediateWhisperLiveTranscriber(),
                                                              appleHasModel: { _ in appleHasModel }),
                notifier: FakeNotifier(),
                sleepPreventer: FakeSleepPreventer(),
                alertStartFailure: { _, _ in .dismiss },
                hostNow: { [unowned self] in hostTime },
                closeSavedNoticeLater: { _ in })
            settings.liveTranslationTarget = Locale.Language(identifier: "en")
            let panel = MeetingControlsPanel(
                recorder: localRecorder, settings: settings, screens: screens, liveTranslator: FakeLiveTranslator(),
                liveRemoteWorker: worker,
                announce: { _, _ in },
                displayOptions: { (true, false) },
                mouseLocation: { .zero },
                constrainFrame: { $0 })
            panel.bindRecorder()
            defer {
                panel.close()
                localRecorder.shutDown()
            }

            await localRecorder.toggleRecording()
            panel.openTranscript()
            if appleHasModel {
                await waitUntil { localRecorder.usesAppleLiveTranscript }
            } else {
                await waitUntil { localRecorder.livePreview?.status == .live }
                panel.reload()
            }
            return workerStarts
        }

        let whisperDrivenStarts = await runCase(appleHasModel: false)
        let appleDrivenStarts = await runCase(appleHasModel: true)

        XCTAssertEqual(whisperDrivenStarts, 0)
        XCTAssertEqual(appleDrivenStarts, 1)
    }

    private var drawer: MeetingTranscriptDrawer { allViews.lazy.compactMap { $0 as? MeetingTranscriptDrawer }.first! }
    private var pictures: [MeetingPanelPicture] { allViews.compactMap { $0 as? MeetingPanelPicture } }
    private var picturesOfNotes: [NSView] { pictures.filter { $0.source is MeetingTypedNotesView } }
    private var cover: NSView? { allViews.first { $0 is MeetingPanelCover } }

    /// The opacity that the user sees, with every view around it.
    private func opacity(of view: NSView) -> CGFloat {
        sequence(first: view, next: \.superview).reduce(1) { $1.isHidden ? 0 : $0 * $1.alphaValue }
    }

    /// A recording with one live row and a compact panel, from where every open and close is a motion.
    private func startMeetingWithMotion() async {
        await startMeeting()
        await deliver(.system, "Let's ship on Friday.", from: 0, to: 2)
        reduceMotion = false
    }

    private func attachNotes() throws -> MeetingTypedNotesView {
        let session = try MeetingTypedNotesSession(meeting: XCTUnwrap(recorder.activeMeeting))
        let notes = MeetingTypedNotesView(session: session, requestUpdate: {})
        sut.attachNotes(notes)
        return notes
    }

    /// The window at one step of a motion.
    private func moveWindow(to frame: CGRect) {
        sut.setFrame(frame, display: false)
        sut.contentView?.layoutSubtreeIfNeeded()
    }

    func testTheTranscriptOpensWithItsRowsAndKeepsThemUntilTheCloseEnds() async {
        await startMeetingWithMotion()
        await deliver(.microphone, String(repeating: "Many words fill the drawer. ", count: 60), from: 3, to: 5)

        sut.openTranscript()
        XCTAssertEqual(motions.count, 1)
        XCTAssertEqual(sut.frame.height, pillHeight, "the open returns before the window grows")
        XCTAssertTrue(transcriptIsShown)
        XCTAssertTrue(rowTexts().contains("Let's ship on Friday."))
        let clip = transcript.enclosingScrollView!.contentView.bounds
        XCTAssertGreaterThan(transcript.bounds.height, clip.height)
        XCTAssertGreaterThanOrEqual(clip.maxY, transcript.bounds.maxY - 4, "it opens at the newest row")
        motions.finish()
        XCTAssertEqual(sut.frame.height, pillHeight + 280)
        func aClickReachesTheDrawer() -> Bool {
            let middle = drawer.convert(CGPoint(x: drawer.bounds.midX, y: drawer.bounds.midY), to: nil)
            return sut.contentView!.hitTest(middle)?.isDescendant(of: drawer) == true
        }
        XCTAssertTrue(aClickReachesTheDrawer())

        sut.cancelOperation(nil)
        XCTAssertEqual(motions.count, 2)
        XCTAssertEqual(sut.frame.height, pillHeight + 280)
        XCTAssertTrue(transcriptIsShown)
        XCTAssertTrue(rowTexts().contains("Let's ship on Friday."))
        XCTAssertFalse(aClickReachesTheDrawer())
        motions.finish()
        XCTAssertFalse(transcriptIsShown)
        XCTAssertEqual(transcript.string, "")
        XCTAssertEqual(sut.frame.height, pillHeight)
    }

    func testClosingTheNotesKeepsThemUntilTheEndButTakesTheirKeyboardFocusAtOnce() async throws {
        await startMeetingWithMotion()
        let notes = try attachNotes()
        XCTAssertTrue((sut.firstResponder as? NSView)?.isDescendant(of: notes) == true)
        motions.finish()

        sut.cancelOperation(nil)
        XCTAssertFalse(notes.isHidden)
        XCTAssertFalse((sut.firstResponder as? NSView)?.isDescendant(of: notes) == true)
        motions.finish()

        XCTAssertTrue(notes.isHidden)
        XCTAssertEqual(sut.frame.height, pillHeight)
    }

    func testOpeningAgainInTheMiddleOfACloseEndsOpen() async {
        await startMeetingWithMotion()
        sut.openTranscript()
        motions.finish()
        let open = sut.frame
        sut.cancelOperation(nil)
        moveWindow(to: CGRect(x: open.minX, y: open.maxY - 150, width: open.width, height: 150))

        sut.openTranscript()
        XCTAssertEqual(sut.frame.height, 150, "the new motion starts where the window is")
        motions.completeLate(1)
        XCTAssertTrue(transcriptIsShown)
        XCTAssertEqual(sut.frame.height, 150)
        motions.finish()

        XCTAssertTrue(transcriptIsShown)
        XCTAssertEqual(sut.frame, open)
    }

    func testATickInTheMiddleOfAMotionStartsNoOther() async {
        await startMeetingWithMotion()
        for change in [{ self.sut.openTranscript() }, { self.sut.cancelOperation(nil) }] {
            change()
            let running = motions.count
            let frame = sut.frame
            hostTime = hostTime + 1
            recorder.onControlsChange?()
            XCTAssertEqual(motions.count, running)
            XCTAssertEqual(sut.frame, frame)
            motions.finish()
        }
        XCTAssertEqual(motions.count, 2)
    }

    func testScreenSharingTakesTheMeetingTextAwayInTheMiddleOfAClose() async throws {
        await startMeetingWithMotion()
        sut.openTranscript()
        let notes = try attachNotes()
        motions.finish()

        capture.interrupt(reason: "The microphone was disconnected.")
        XCTAssertFalse(notes.isHidden)
        XCTAssertTrue(rowTexts().contains("Let's ship on Friday."))
        recorder.setScreenSharing(true)

        XCTAssertTrue(sut.isVisible, "the notice stays")
        XCTAssertFalse(transcriptIsShown)
        XCTAssertEqual(transcript.string, "")
        XCTAssertTrue(notes.isHidden)
        XCTAssertLessThan(sut.frame.height, 200)
    }

    func testAnInterruptionNoticeDuringAShareShowsNoMeetingText() async throws {
        await startMeetingWithMotion()
        sut.openTranscript()
        let notes = try attachNotes()
        recorder.setScreenSharing(true)
        XCTAssertFalse(sut.isVisible)
        XCTAssertEqual(transcript.string, "")
        let running = motions.count

        capture.interrupt(reason: "The microphone was disconnected.")

        XCTAssertTrue(sut.isVisible)
        XCTAssertEqual(motions.count, running)
        XCTAssertFalse(transcriptIsShown)
        XCTAssertTrue(notes.isHidden)
        XCTAssertTrue(picturesOfNotes.isEmpty)
    }

    func testDetachedNotesAreFreeAtOnceAndAPictureLeavesInTheirPlace() async throws {
        await startMeetingWithMotion()
        let notes = try attachNotes()
        motions.finish()
        let place = notes.frame

        for closesFirst in [false, true] {
            if closesFirst { sut.cancelOperation(nil) }
            sut.detachNotes()
            XCTAssertNil(notes.superview)
            XCTAssertFalse(notes.isHidden)
            XCTAssertEqual(notes.alphaValue, 1)
            XCTAssertEqual(picturesOfNotes.map(\.frame), [place])
            motions.finish()
            sut.contentView?.layoutSubtreeIfNeeded()
            if closesFirst { break }
            XCTAssertTrue(picturesOfNotes.isEmpty)
            XCTAssertEqual(sut.frame.height, pillHeight)

            sut.attachNotes(notes)
            motions.finish()
            XCTAssertFalse(notes.isHiddenOrHasHiddenAncestor)
            XCTAssertEqual(notes.frame, place)
        }

        recorder.setScreenSharing(true)
        XCTAssertTrue(picturesOfNotes.isEmpty)
    }

    /// A recording with the transcript and the notes open, below the pill or above it.
    private func openTranscriptAndNotes(above: Bool = false) async throws -> MeetingTypedNotesView {
        settings.meetingControlsTopRight = above ? CGPoint(x: 1424, y: 80) : nil
        await startMeetingWithMotion()
        sut.openTranscript()
        let notes = try attachNotes()
        motions.finish()
        XCTAssertTrue(nothingIsLeftOfAMotion)
        return notes
    }

    private var nothingIsLeftOfAMotion: Bool { pictures.isEmpty && cover == nil && opacity(of: transcript) == (transcriptIsShown ? 1 : 0) }

    func testNotesThatCloseAreGoneBeforeTheTranscriptShowsInTheirPlace() async throws {
        try await notesLeaveBeforeTheTranscriptShows(above: false) {
            try XCTUnwrap(self.button("Write meeting notes")).performClick(nil)
        }
    }

    func testDetachedNotesAreGoneBeforeATranscriptAboveThePillShowsInTheirPlace() async throws {
        try await notesLeaveBeforeTheTranscriptShows(above: true) { self.sut.detachNotes() }
    }

    private func notesLeaveBeforeTheTranscriptShows(above: Bool, close: () throws -> Void) async throws {
        let notes = try await openTranscriptAndNotes(above: above)
        let place = notes.frame
        try close()

        let leaving = try XCTUnwrap(picturesOfNotes.first ?? notes)
        XCTAssertEqual(opacity(of: leaving), 1)
        XCTAssertEqual(opacity(of: transcript), 0)
        let cover = try XCTUnwrap(cover)
        XCTAssertTrue(cover.frame.contains(place))
        XCTAssertEqual(opacity(of: cover), 1)
        let order = try XCTUnwrap(sut.contentView).subviews
        XCTAssertLessThan(order.firstIndex(of: drawer)!, order.firstIndex(of: cover)!)
        XCTAssertLessThan(order.firstIndex(of: cover)!, order.firstIndex(of: leaving)!)
        motions.finish()

        XCTAssertEqual(opacity(of: transcript), 1)
        XCTAssertTrue(nothingIsLeftOfAMotion)
    }

    func testATranscriptThatClosesIsGoneBeforeTheNotesShowInItsPlace() async throws {
        try await theTranscriptLeavesBeforeTheNotesShow(above: false)
    }

    func testATranscriptAboveThePillThatClosesIsGoneBeforeTheNotesShowInItsPlace() async throws {
        try await theTranscriptLeavesBeforeTheNotesShow(above: true)
    }

    private func theTranscriptLeavesBeforeTheNotesShow(above: Bool) async throws {
        let notes = try await openTranscriptAndNotes(above: above)
        let place = notes.frame
        try XCTUnwrap(button("Hide live transcript")).performClick(nil)

        XCTAssertEqual(opacity(of: transcript), 1)
        XCTAssertEqual(opacity(of: notes), 0)
        XCTAssertEqual(picturesOfNotes.map(\.frame), [place], "the notes stay readable in their old place")
        motions.finish()

        XCTAssertEqual(opacity(of: notes), 1)
        XCTAssertTrue(nothingIsLeftOfAMotion)
    }

    func testNotesThatOpenWaitUntilTheOldTranscriptTextIsGone() async throws {
        await startMeetingWithMotion()
        sut.openTranscript()
        motions.finish()
        let notes = try attachNotes()
        XCTAssertEqual(opacity(of: notes), 0)
        XCTAssertEqual(opacity(of: transcript), 0)
        XCTAssertFalse(pictures.isEmpty, "the old text stays readable in its old place")
        motions.finish()
        XCTAssertEqual(opacity(of: notes), 1)
        XCTAssertTrue(nothingIsLeftOfAMotion)
    }

    func testATranscriptThatOpensWaitsUntilTheOldNotesTextIsGone() async throws {
        await startMeetingWithMotion()
        let notes = try attachNotes()
        motions.finish()
        sut.openTranscript()
        XCTAssertEqual(opacity(of: notes), 0)
        XCTAssertEqual(opacity(of: transcript), 0)
        XCTAssertEqual(picturesOfNotes.count, 1)
        motions.finish()
        XCTAssertEqual(opacity(of: notes), 1)
        XCTAssertTrue(nothingIsLeftOfAMotion)
    }

    func testNothingOfTheCoverIsLeftAfterAReversalOrAPrivacyHide() async throws {
        let notes = try await openTranscriptAndNotes()
        let open = sut.frame
        try XCTUnwrap(button("Write meeting notes")).performClick(nil)
        XCTAssertNotNil(cover)
        sut.attachNotes(notes)
        motions.finish()
        XCTAssertEqual(opacity(of: notes), 1)
        XCTAssertEqual(sut.frame, open)
        XCTAssertTrue(nothingIsLeftOfAMotion)

        try XCTUnwrap(button("Write meeting notes")).performClick(nil)
        XCTAssertFalse(pictures.isEmpty)
        recorder.setScreenSharing(true)
        XCTAssertTrue(pictures.isEmpty)
        XCTAssertNil(cover)
        XCTAssertEqual(transcript.string, "")
    }

    func testTheContentKeepsItsFinalSizeWhileTheWindowUncoversIt() async throws {
        for corner in [CGPoint(x: 1424, y: 859), CGPoint(x: 1424, y: 80)] {
            settings.meetingControlsTopRight = corner
            reduceMotion = true
            await startMeetingWithMotion()
            let pill = sut.frame
            sut.openTranscript()
            let notes = try attachNotes()
            let grows = corner.y == 80
            moveWindow(to: CGRect(x: pill.maxX - 400, y: grows ? pill.minY : pill.maxY - 200, width: 400, height: 200))
            func placesOnScreen() -> [CGRect] { [drawer, notes].map { sut.convertToScreen($0.convert($0.bounds, to: nil)) } }
            let opening = placesOnScreen()

            motions.finish()
            XCTAssertEqual(placesOnScreen(), opening)
            let closed = motions.count
            sut.cancelOperation(nil)
            XCTAssertEqual(motions.count, closed + 1)
            moveWindow(to: CGRect(x: pill.maxX - 400, y: grows ? pill.minY : pill.maxY - 200, width: 400, height: 200))
            XCTAssertEqual(placesOnScreen(), opening)
            motions.finish()

            XCTAssertEqual(sut.frame, pill)
            sut.detachNotes()
            reduceMotion = true
            recorder.stopRecording()
            recorder.dismissControls()
        }
    }

    /// The saved notice is taller than the pill of a recording, and it grows down from its top right corner.
    func testThePillStaysInPlaceWhenItAlsoGetsTallerUnderADrawer() async throws {
        settings.meetingControlsTopRight = CGPoint(x: 1424, y: 80)
        await startMeetingWithMotion()
        _ = try attachNotes()
        motions.finish()
        recorder.stopRecording()
        motions.finish()
        let close = try XCTUnwrap(button("Close"))
        func place() -> CGRect { sut.convertToScreen(close.convert(close.bounds, to: nil)) }
        let before = place()

        sut.cancelOperation(nil)
        XCTAssertEqual(place(), before)
        moveWindow(to: CGRect(x: 1424 - 380, y: 20, width: 380, height: 260))
        XCTAssertEqual(place(), before)
        motions.finish()
        XCTAssertEqual(place(), before)
    }

    func testADragInTheMiddleStopsTheMotion() async {
        await startMeetingWithMotion()
        sut.openTranscript()
        motions.finish()
        sut.cancelOperation(nil)
        let grab = CGPoint(x: sut.frame.minX + 4, y: sut.frame.maxY - 4)

        mouse(.leftMouseDown, at: grab)
        mouse(.leftMouseDragged, at: CGPoint(x: grab.x - 100, y: grab.y - 50))
        XCTAssertFalse(transcriptIsShown)
        let dragged = CGRect(x: 1324 - 292, y: 809 - pillHeight, width: 292, height: pillHeight)
        XCTAssertEqual(sut.frame, dragged)
        motions.completeLate(1)

        XCTAssertEqual(sut.frame, dragged)
        XCTAssertFalse(transcriptIsShown)
        mouse(.leftMouseUp, at: CGPoint(x: grab.x - 100, y: grab.y - 50))
    }

    func testRowsThatCameWhileThePanelWasHiddenDoNotFadeIn() async throws {
        await startMeetingWithMotion()
        sut.openTranscript()
        motions.finish()
        func fades() -> Bool {
            let end = (transcript.string as NSString).length - 1
            return transcript.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: end, effectiveRange: nil) != nil
        }
        await deliver(.microphone, "I will tell the team.", from: 3, to: 5)
        XCTAssertTrue(fades())
        recorder.dismissControls()
        motions.finish()
        XCTAssertFalse(fades())

        await deliver(.system, "Thank you.", from: 6, to: 7)
        recorder.onControlsRequest = nil
        recorder.showControls()
        XCTAssertTrue(rowTexts().contains("Thank you."))
        XCTAssertFalse(fades())
    }

    func testOnlyARealChangeBetweenPauseAndResumeAnimatesTheSymbol() async throws {
        await startMeetingWithMotion()
        let pause = try XCTUnwrap(button("Pause recording") as? MeetingPanelButton)
        let height = pause.frame.height
        var replaced: [String?] = []
        pause.replaceSymbol = { [unowned pause] view, image in
            replaced.append(pause.symbol?.name)
            view.image = image
        }
        recorder.onControlsChange?()
        XCTAssertEqual(replaced, [])

        hostTime = hostTime + 10
        recorder.pause()
        recorder.onControlsChange?()
        XCTAssertEqual(replaced, ["circle.fill"])
        XCTAssertEqual(pause.accessibilityLabel(), "Resume recording")
        XCTAssertEqual(pause.frame.height, height)
        XCTAssertFalse(pause.symbolView.isAccessibilityElement())

        reduceMotion = true
        hostTime = hostTime + 10
        recorder.resume()
        XCTAssertEqual(replaced, ["circle.fill"], "Reduce Motion")
        XCTAssertEqual(pause.symbol?.name, "pause.fill")
        XCTAssertEqual(pause.symbolView.image, pause.image)

        recorder.dismissControls()
        hostTime = hostTime + 10
        recorder.pause()
        reduceMotion = false
        recorder.showControls()
        XCTAssertEqual(replaced, ["circle.fill"], "a panel that comes back")
        XCTAssertEqual(pause.symbol?.name, "circle.fill")
    }

    func testTheTranscriptArrowTurnsWithTheMotionAndEndsAsThePlainSymbol() async throws {
        await startMeetingWithMotion()
        let arrow = try XCTUnwrap(button("Show live transcript") as? MeetingPanelButton)
        func turns() -> Bool { arrow.symbolView.layer?.animationKeys()?.isEmpty == false }
        XCTAssertEqual(arrow.symbol?.name, "chevron.down")
        recorder.onControlsChange?()
        XCTAssertFalse(turns())

        sut.openTranscript()
        XCTAssertTrue(turns())
        XCTAssertEqual(arrow.symbol?.name, "chevron.up")
        XCTAssertTrue(CATransform3DIsIdentity(try XCTUnwrap(arrow.symbolView.layer).transform))

        reduceMotion = true
        sut.cancelOperation(nil)
        XCTAssertFalse(turns())
        XCTAssertEqual(arrow.symbol?.name, "chevron.down")
    }

    func testHideKeepsThePanelUntilItsFadeEnds() async {
        await startMeetingWithMotion()
        recorder.dismissControls()
        XCTAssertTrue(sut.isVisible)
        recorder.onControlsChange?()
        XCTAssertEqual(motions.count, 1, "a tick does not start the fade again")
        motions.finish()

        XCTAssertFalse(sut.isVisible)
        XCTAssertEqual(sut.alphaValue, 1)
    }

    func testAPanelThatFadesOutTakesNoClickAndNoKey() async throws {
        await startMeetingWithMotion()
        let pause = try XCTUnwrap(button("Pause recording"))
        // In this test host, a real button does not finish a click, and a text view gets a key only later.
        let events = EventRecorderView(frame: pause.convert(pause.bounds, to: sut.contentView))
        sut.contentView?.addSubview(events)
        sut.makeFirstResponder(events)
        let middle = sut.convertPoint(toScreen: events.convert(CGPoint(x: events.bounds.midX, y: events.bounds.midY), to: nil))
        func clickAndType() {
            mouse(.leftMouseDown, at: middle)
            mouse(.leftMouseUp, at: middle)
            sut.sendEvent(key(kVK_ANSI_A, "a"))
        }
        // Without the request for the keyboard, which costs up to 0.4 s here.
        recorder.onControlsRequest = nil
        recorder.dismissControls()

        clickAndType()
        XCTAssertEqual(events.received, [])

        recorder.showControls()
        clickAndType()
        XCTAssertEqual(events.received, [.leftMouseDown, .keyDown])
    }

    func testShowingTheControlsAgainInTheMiddleOfTheFadeKeepsThePanel() async {
        await startMeetingWithMotion()
        sut.openTranscript()
        motions.finish()
        recorder.dismissControls()
        XCTAssertEqual(motions.count, 2)

        recorder.showControls()
        motions.completeLate(1)

        XCTAssertTrue(sut.isVisible)
        XCTAssertTrue(transcriptIsShown)
        XCTAssertTrue(rowTexts().contains("Let's ship on Friday."))
    }

    func testANewMeetingInTheMiddleOfTheFadeStartsCompact() async {
        await startMeetingWithMotion()
        sut.openTranscript()
        motions.finish()
        recorder.stopRecording()
        recorder.dismissControls()
        XCTAssertTrue(rowTexts().contains("Let's ship on Friday."))
        let old = motions.count
        XCTAssertEqual(old, 3, "the open, the close, and the fade")

        await startMeeting()
        for motion in 0..<old { motions.completeLate(motion) }

        XCTAssertTrue(sut.isVisible)
        XCTAssertFalse(transcriptIsShown)
        XCTAssertEqual(transcript.string, "")
        XCTAssertEqual(sut.frame.height, pillHeight)
    }

    func testScreenSharingEndsTheFadeAtOnce() async {
        await startMeetingWithMotion()
        sut.openTranscript()
        motions.finish()
        recorder.dismissControls()
        XCTAssertTrue(sut.isVisible)

        recorder.setScreenSharing(true)

        XCTAssertFalse(sut.isVisible)
        XCTAssertEqual(transcript.string, "")
    }

    func testDrawerAbovePlacesNotesGripAtTopEdgeAndHidesDuplicateDrawerGripInSplitMode() async throws {
        settings.meetingControlsTopRight = CGPoint(x: 1424, y: 80)
        await startMeeting()
        let meeting = try XCTUnwrap(recorder.activeMeeting)
        let session = try MeetingTypedNotesSession(meeting: meeting)
        let notesView = MeetingTypedNotesView(session: session, requestUpdate: {})

        sut.openTranscript()
        sut.attachNotes(notesView)
        let rootView = try XCTUnwrap(sut.contentView)
        rootView.layoutSubtreeIfNeeded()

        let drawer = try XCTUnwrap(allViews.compactMap { $0 as? MeetingTranscriptDrawer }.first)
        let drawerInternalGrip = try XCTUnwrap(drawer.subviews.compactMap { $0 as? MeetingDrawerGrip }.first)
        let notesGrip = try XCTUnwrap(allViews.compactMap { $0 as? MeetingDrawerGrip }
            .first { $0.accessibilityLabel() == "Resize meeting notes" })
        let splitDivider = try XCTUnwrap(allViews.compactMap { $0 as? MeetingDrawerGrip }
            .first { $0.accessibilityLabel() == "Resize transcript and notes split" })

        XCTAssertEqual(drawer.frame.minY, pillHeight, accuracy: 0.5)
        XCTAssertEqual(splitDivider.frame.minY, drawer.frame.maxY, accuracy: 0.5)
        XCTAssertEqual(notesView.frame.minY, splitDivider.frame.maxY, accuracy: 0.5)
        XCTAssertEqual(notesGrip.frame.maxY, rootView.bounds.height, accuracy: 0.5)
        XCTAssertFalse(splitDivider.isHidden)
        XCTAssertTrue(drawerInternalGrip.isHidden)

        try XCTUnwrap(button("Write meeting notes")).performClick(nil)
        rootView.layoutSubtreeIfNeeded()
        XCTAssertTrue(splitDivider.isHidden)
        XCTAssertFalse(drawerInternalGrip.isHidden)
    }
}
