import AVFAudio
import os
import XCTest
@testable import Mysli

@MainActor
final class MeetingRecorderTests: XCTestCase {
    func testShutdownDuringCaptureStopsLateHandleAndPreservesANewerSession() async throws {
        let delayed = DelayedCapture()
        let recorder = MeetingRecorder(
            permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                            microphoneAccess: { .granted }),
            root: { self.root }, capture: delayed, liveTranscriber: FakeLiveTranscriber(),
            notifier: FakeNotifier(), sleepPreventer: FakeSleepPreventer())
        let first = Task { await recorder.startRecording(title: "First") }
        await waitUntil { delayed.release != nil }
        let firstID = recorder.activeSessionID
        XCTAssertNotNil(firstID)
        XCTAssertEqual(recorder.displayTitle, "First")
        XCTAssertEqual(delayed.titles, ["First"])
        recorder.shutDown()
        let secondID = await recorder.startRecording(title: "Second")
        XCTAssertNotNil(secondID)
        XCTAssertNotEqual(firstID, secondID)
        delayed.release?.resume()
        let staleResult = await first.value
        XCTAssertNil(staleResult)
        XCTAssertEqual(recorder.phase, .recording)
        XCTAssertEqual(recorder.activeSessionID, secondID)
        XCTAssertEqual(delayed.recordings[0].stopCount, 1)
        XCTAssertEqual(delayed.recordings[1].stopCount, 0)
        XCTAssertEqual(MeetingFolder.all(in: root).count, 2)
        recorder.shutDown()
    }

    func testShutdownDuringPermissionPromptCannotStartCaptureAfterTheAnswer() async {
        microphone = .notDetermined
        var prompt: CheckedContinuation<Bool, Never>?
        answerMicrophonePrompt = { await withCheckedContinuation { prompt = $0 } }
        let start = Task { await sut.toggleRecording() }
        await waitUntil { prompt != nil }
        sut.shutDown()
        microphone = .granted
        prompt?.resume(returning: true)
        await start.value
        XCTAssertEqual(sut.phase, .idle)
        XCTAssertTrue(capture.recordings.isEmpty)
    }

    func testExplicitStartDoesNotStopABusyOrPausedSessionAndStaleStopDoesNothing() async throws {
        let result = await sut.startRecording(title: "Planning")
        let first = try XCTUnwrap(result)
        XCTAssertEqual(sut.activeSessionID, first)
        XCTAssertEqual(sut.displayTitle, "Planning")
        let busy = await sut.startRecording(title: "Other")
        XCTAssertNil(busy)
        hostTime = hostTime + 10
        sut.pause()
        XCTAssertEqual(sut.activeSessionID, first)
        let paused = await sut.startRecording()
        XCTAssertNil(paused)
        sut.stopRecording(ifSession: UUID())
        XCTAssertEqual(sut.phase, .paused)
        sut.stopRecording(ifSession: first)
        XCTAssertEqual(sut.phase, .idle)
        let next = await sut.startRecording()
        XCTAssertNotNil(next)
        XCTAssertNotEqual(next, first)
        sut.stopRecording(ifSession: first)
        XCTAssertEqual(sut.phase, .recording)
    }

    func testStartRecordingSavesSeriesIDOnlyWhenProvided() async throws {
        let session = await sut.startRecording(title: "Weekly sync", seriesID: "series-ext-1")
        XCTAssertNotNil(session)
        let recurringFolder = try XCTUnwrap(sut.activeMeeting)
        XCTAssertEqual(recurringFolder.title, "Weekly sync")
        XCTAssertEqual(recurringFolder.seriesID, "series-ext-1")
        sut.stopRecording()

        let manual = await sut.startRecording()
        XCTAssertNotNil(manual)
        let manualFolder = try XCTUnwrap(sut.activeMeeting)
        XCTAssertNil(manualFolder.seriesID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manualFolder.url.appendingPathComponent("meeting.json").path))
    }

    func testStartRecordingSeedsValidatedInitialNotesOnlyWhenNonBlankAndCleansUpOnFailure() async throws {
        let seededSession = await sut.startRecording(title: "Prep sync", initialNotes: "  Agenda\0:\n- Ship v1  \n")
        XCTAssertNotNil(seededSession)
        let seededFolder = try XCTUnwrap(sut.activeMeeting)
        let rawNotes = try MeetingTypedNotesFile.read(in: seededFolder)
        let entries = MeetingNoteDocument.parse(rawNotes)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.time, .recording(0))
        XCTAssertEqual(entries.first?.text, "Agenda:\n- Ship v1")
        sut.stopRecording()

        let hugeNotes = String(repeating: "a", count: MeetingTypedNotesFile.maximumBytes + 1_024)
        let hugeSession = await sut.startRecording(title: "Huge prep", initialNotes: hugeNotes)
        XCTAssertNotNil(hugeSession)
        let hugeFolder = try XCTUnwrap(sut.activeMeeting)
        let boundedNotes = try MeetingTypedNotesFile.read(in: hugeFolder)
        XCTAssertLessThanOrEqual(boundedNotes.utf8.count, MeetingTypedNotesFile.maximumBytes)
        sut.stopRecording()

        let blankSession = await sut.startRecording(initialNotes: "   \n\t  ")
        XCTAssertNotNil(blankSession)
        let blankFolder = try XCTUnwrap(sut.activeMeeting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: blankFolder.url(for: .notes).path))
        sut.stopRecording()

        let nilSession = await sut.startRecording(initialNotes: nil)
        XCTAssertNotNil(nilSession)
        let nilFolder = try XCTUnwrap(sut.activeMeeting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: nilFolder.url(for: .notes).path))
        sut.stopRecording()

        let beforeFolders = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
        capture.startError = NSError(domain: "Test", code: 1)
        let failedSession = await sut.startRecording(title: "Failed", initialNotes: "Should clean up")
        XCTAssertNil(failedSession)
        let afterFolders = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
        XCTAssertEqual(afterFolders, beforeFolders, "Failed capture must remove newly created folder even when initialNotes wrote notes.md")
    }

    private var root: URL!
    private var microphone = MicrophoneAccess.granted
    private var answerMicrophonePrompt: () async -> Bool = { false }
    private var capture: FakeMeetingAudioCapture!
    private var meetingLanguage = MeetingLanguage.default
    private var liveTranscriber: FakeLiveTranscriber!
    private var sleepPreventer: FakeSleepPreventer!
    private var hostTime = HostTime(seconds: 1_000)
    private var microphones = TestMicrophones()
    private var isLidClosed = false
    private var alerts: [String] = []
    private var startFailureAction = MeetingRecorder.StartFailureAction.dismiss
    private var permissionWindows = 0
    private var stateChanges = 0
    private var controlsChanges = 0
    /// Each saved notice's delayed close, in order. A test runs one to end its delay.
    private var noticeCloses: [@MainActor () -> Void] = []
    private var startLimits: [@MainActor () -> Void] = []
    private var sut: MeetingRecorder!

    override func setUpWithError() throws {
        root = try makeTemporaryDirectory().appendingPathComponent("Meetings", isDirectory: true)
        capture = FakeMeetingAudioCapture()
        liveTranscriber = FakeLiveTranscriber()
        sleepPreventer = FakeSleepPreventer()
        sut = makeRecorder()
    }

    override func tearDown() {
        sut.shutDown()
    }

    private func makeRecorder(displayTickInterval: TimeInterval = 1) -> MeetingRecorder {
        let recorder = MeetingRecorder(
            permissions: PermissionsManager(
                accessibilityTrust: { .wholeMac },
                hasScreenCaptureAccess: { true },
                microphoneAccess: { [unowned self] in microphone },
                requestMicrophoneAccess: { [unowned self] in await answerMicrophonePrompt() }),
            root: { [unowned self] in root },
            language: { [unowned self] in meetingLanguage },
            microphone: { [unowned self] in MicrophoneChoice(selected: nil, devices: microphones.inputDevices()) },
            isLidClosed: { [unowned self] in isLidClosed },
            capture: capture,
            liveTranscriber: liveTranscriber,
            notifier: FakeNotifier(),
            sleepPreventer: sleepPreventer,
            alertStartFailure: { [unowned self] reason, offersPermissions in
                alerts.append(reason)
                return offersPermissions ? .openPermissions : startFailureAction
            },
            now: { localDate(2026, 10, 23, 14, 2) },
            hostNow: { [unowned self] in hostTime },
            closeSavedNoticeLater: { [unowned self] in noticeCloses.append($0) },
            limitStart: { [unowned self] in startLimits.append($0) },
            displayTickInterval: displayTickInterval)
        recorder.onShowPermissions = { [unowned self] in permissionWindows += 1 }
        recorder.onChange = { [unowned self] in stateChanges += 1 }
        recorder.onControlsChange = { [unowned self] in controlsChanges += 1 }
        return recorder
    }

    /// Runs the run loop as an open menu does, for `duration` or until `done`.
    private func runMenuLoop(for duration: TimeInterval, until done: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(duration)
        while !done(), Date() < deadline {
            RunLoop.current.run(mode: .eventTracking, before: min(deadline, Date().addingTimeInterval(0.001)))
        }
    }

    func testTheControlsShowStartingThenTheRecordedTimeAndNothingWhileIdle() async {
        XCTAssertNil(sut.controls)
        microphone = .notDetermined
        var prompt: CheckedContinuation<Bool, Never>?
        answerMicrophonePrompt = { await withCheckedContinuation { prompt = $0 } }
        let start = Task { await sut.toggleRecording() }
        await waitUntil { prompt != nil }

        XCTAssertEqual(sut.controls, MeetingControls(status: .starting, recordedTime: nil))
        sut.dismissControls()
        XCTAssertEqual(sut.controls?.status, .starting, "Starting cannot be hidden")

        microphone = .granted
        prompt?.resume(returning: true)
        await start.value
        hostTime = hostTime + 245
        XCTAssertEqual(sut.controls, MeetingControls(status: .recording, recordedTime: 245))

        sut.pause()
        hostTime = hostTime + 30
        XCTAssertEqual(sut.controls, MeetingControls(status: .paused, recordedTime: 245))
    }

    func testLivePreviewRemainsAvailableWhenControlsAreHiddenAndEndsAtStop() async {
        await sut.toggleRecording()
        XCTAssertEqual(sut.livePreview, LivePreview(status: .preparing, rows: [], behind: nil))
        sut.dismissControls()
        XCTAssertNil(sut.controls)
        XCTAssertEqual(sut.livePreview, LivePreview(status: .preparing, rows: [], behind: nil))
        sut.stopRecording()
        XCTAssertNil(sut.livePreview)
    }

    func testEveryMeetingStartsWithTheControlsShown() async {
        await sut.toggleRecording()
        sut.dismissControls()

        await sut.toggleRecording()
        await sut.toggleRecording()

        XCTAssertEqual(sut.phase, .recording)
        XCTAssertEqual(sut.controls, MeetingControls(status: .recording, recordedTime: 0))
    }

    func testADelayFromAnEarlierMeetingDoesNotCloseALaterNotice() async {
        await sut.toggleRecording()
        await sut.toggleRecording()
        await sut.toggleRecording()
        XCTAssertEqual(sut.controls, MeetingControls(status: .recording, recordedTime: 0),
                       "Start replaces the notice")
        await sut.toggleRecording()
        XCTAssertEqual(noticeCloses.count, 2)

        noticeCloses[0]()
        XCTAssertEqual(sut.controls?.status, .saved)

        noticeCloses[1]()
        XCTAssertNil(sut.controls)
    }

    func testAnInterruptionLeavesItsReasonOnScreenUntilTheUserClosesIt() async {
        await sut.toggleRecording()
        await sut.toggleRecording()
        await sut.toggleRecording()

        capture.interrupt(reason: "The display was disconnected.")

        let stopped = MeetingControls(status: .interrupted(reason: "The display was disconnected."),
                                      recordedTime: nil)
        XCTAssertEqual(sut.controls, stopped)
        XCTAssertEqual(noticeCloses.count, 1, "only the first meeting's saved notice has a delay")
        noticeCloses[0]()
        XCTAssertEqual(sut.controls, stopped)

        sut.dismissControls()
        XCTAssertNil(sut.controls)
    }

    func testAnInterruptionIsTheLastProblem() async {
        await sut.toggleRecording()
        let code = SafeProblemCode(error: MeetingCaptureError.unsupportedAudioFormat)

        capture.interrupt(reason: "The audio format changed.", safeCode: code)

        XCTAssertEqual(sut.lastProblem, ReportedProblem(kind: .recordingInterrupted, code: code,
                                                        date: localDate(2026, 10, 23, 14, 2)))
    }

    func testReportProblemInTheStartAlertReportsTheOriginalError() async {
        capture.startError = NSError(domain: "Test", code: 7)
        startFailureAction = .reportProblem
        var reported: [ReportedProblem?] = []
        sut.onReportProblem = { [unowned self] in reported.append(sut.lastProblem) }

        await sut.toggleRecording()

        XCTAssertEqual(reported, [ReportedProblem(kind: .recordingStartFailed,
                                                  code: SafeProblemCode(error: NSError(domain: "Test", code: 7)),
                                                  date: localDate(2026, 10, 23, 14, 2))])
    }

    func testThePanelHearsOfStartPauseResumeStopAndTheNoticeClosing() async {
        await sut.toggleRecording()
        XCTAssertEqual(controlsChanges, 2, "starting, then recording")

        hostTime = HostTime(seconds: 1_010)
        sut.pause()
        XCTAssertEqual(controlsChanges, 3)
        hostTime = HostTime(seconds: 1_020)
        sut.resume()
        XCTAssertEqual(controlsChanges, 4)
        sut.stopRecording()
        XCTAssertEqual(controlsChanges, 5)
        noticeCloses[0]()
        XCTAssertEqual(controlsChanges, 6)
    }

    func testThePanelTicksOnlyWhileRecordingAlsoWhileAMenuIsOpen() async {
        let tick: TimeInterval = 0.005
        sut = makeRecorder(displayTickInterval: tick)
        await sut.toggleRecording()
        var before = controlsChanges
        runMenuLoop(for: 1) { controlsChanges > before }
        XCTAssertEqual(controlsChanges, before + 1)

        hostTime = HostTime(seconds: 1_010)
        sut.pause()
        before = controlsChanges
        runMenuLoop(for: 4 * tick)
        XCTAssertEqual(controlsChanges, before, "the time stands still while paused")

        hostTime = HostTime(seconds: 1_020)
        sut.resume()
        sut.stopRecording()
        before = controlsChanges
        runMenuLoop(for: 4 * tick)
        XCTAssertEqual(controlsChanges, before, "no tick after the meeting")
    }

    func testStartBeginsOneLiveTranscriptInTheMeetingLocaleOfTheAudioTheRecordingWrites() async throws {
        meetingLanguage = .locale(Locale(identifier: "fi-FI"))

        await sut.toggleRecording()
        hostTime = HostTime(seconds: 1_010)
        sut.pause()
        hostTime = HostTime(seconds: 1_020)
        sut.resume()

        XCTAssertEqual(liveTranscriber.starts.map(\.locale), ["fi-FI"])
        let audio = try XCTUnwrap(liveTranscriber.starts.first?.audio)
        XCTAssertEqual(Set(audio.keys), Set(MeetingTrack.allCases))
        let handle = try XCTUnwrap(capture.recordings.last)
        for (track, position) in [(MeetingTrack.microphone, 4.0), (.system, 7.0)] {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: AudioTrackWriter.fileFormat, frameCapacity: 160))
            handle.feeds[track]?.offer(WrittenAudio(buffer: buffer, filePosition: position, rms: 0.5))
            var written = try XCTUnwrap(audio[track]).makeAsyncIterator()
            let first = await written.next()
            XCTAssertEqual(first?.filePosition, position)
        }
    }

    func testAutomaticLanguageSkipsLiveTranscriberAndReportsWhisperFallback() async {
        meetingLanguage = .automatic

        await sut.toggleRecording()

        XCTAssertTrue(liveTranscriber.starts.isEmpty)
        guard case .unavailable(let reason) = sut.livePreview?.status else {
            return XCTFail("Expected unavailable live status, got \(String(describing: sut.livePreview?.status))")
        }
        XCTAssertTrue(reason.contains("Whisper"))
    }

    func testAutomaticLanguageRoutesToAutomaticLiveTranscriberWhenProvided() async {
        let autoLive = FakeAutomaticLiveTranscriber()
        let recorder = MeetingRecorder(
            permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                            microphoneAccess: { .granted }),
            root: { self.root }, language: { .automatic }, capture: capture,
            liveTranscriber: liveTranscriber, automaticLiveTranscriber: autoLive,
            notifier: FakeNotifier(), sleepPreventer: FakeSleepPreventer())

        await recorder.toggleRecording()
        XCTAssertTrue(liveTranscriber.starts.isEmpty)
        XCTAssertEqual(autoLive.starts, 1)

        autoLive.send(.started)
        autoLive.send(.result(LiveResult(track: .microphone, start: 1, end: 2, text: "Moro",
                                         isFinal: true, finalizedThrough: 2)))
        await waitUntil { recorder.livePreview?.rows.isEmpty == false }

        XCTAssertEqual(recorder.livePreview, LivePreview(
            status: .live, rows: [LiveRow(at: 1, content: .speech(.me, text: "Moro", isFinal: true))],
            behind: nil))
        recorder.shutDown()
    }

    func testUsesAppleLiveTranscriptReflectsTheChosenLiveEngine() async {
        func makeFixedRecorder(language: MeetingLanguage, appleHasModel: Bool,
                               whisper: FakeAutomaticLiveTranscriber) -> MeetingRecorder {
            MeetingRecorder(
                permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                                microphoneAccess: { .granted }),
                root: { self.root }, language: { language }, capture: capture,
                liveTranscriber: FixedLanguageLiveTranscriber(apple: FakeLiveTranscriber(),
                                                              whisper: whisper,
                                                              appleHasModel: { _ in appleHasModel }),
                automaticLiveTranscriber: whisper,
                notifier: FakeNotifier(), sleepPreventer: FakeSleepPreventer())
        }

        let appleRecorder = makeFixedRecorder(language: .locale(Locale(identifier: "en-US")),
                                              appleHasModel: true, whisper: FakeAutomaticLiveTranscriber())
        await appleRecorder.toggleRecording()
        await waitUntil { appleRecorder.usesAppleLiveTranscript }
        XCTAssertTrue(appleRecorder.usesAppleLiveTranscript)
        appleRecorder.stopRecording()
        XCTAssertFalse(appleRecorder.usesAppleLiveTranscript)

        let fallbackWhisper = FakeAutomaticLiveTranscriber()
        let whisperRecorder = makeFixedRecorder(language: .locale(Locale(identifier: "fi")),
                                                appleHasModel: false, whisper: fallbackWhisper)
        await whisperRecorder.toggleRecording()
        await waitUntil { fallbackWhisper.starts == 1 }
        fallbackWhisper.send(.started)
        await waitUntil { whisperRecorder.livePreview?.status == .live }
        XCTAssertFalse(whisperRecorder.usesAppleLiveTranscript)
        whisperRecorder.shutDown()

        let autoRecorder = makeFixedRecorder(language: .automatic,
                                             appleHasModel: true, whisper: FakeAutomaticLiveTranscriber())
        await autoRecorder.toggleRecording()
        XCTAssertFalse(autoRecorder.usesAppleLiveTranscript)
        autoRecorder.shutDown()
    }

    func testLiveTextReachesThePreview() async {
        await sut.toggleRecording()
        XCTAssertEqual(sut.livePreview, LivePreview(status: .preparing, rows: [], behind: nil))
        let changes = controlsChanges

        liveTranscriber.send(.started)
        liveTranscriber.send(.result(LiveResult(track: .system, start: 1, end: 2, text: "Let's ship on Friday",
                                                isFinal: true, finalizedThrough: 2)))
        await waitUntil { sut.livePreview?.rows.isEmpty == false }

        XCTAssertEqual(sut.livePreview, LivePreview(
            status: .live, rows: [LiveRow(at: 1, content: .speech(.them, text: "Let's ship on Friday", isFinal: true))],
            behind: nil))
        XCTAssertEqual(controlsChanges, changes + 2, "the panel hears of each update")
    }

    func testALiveTranscriptThatIsUnavailableOrFailsLeavesTheRecordingAlone() async throws {
        await sut.toggleRecording()
        liveTranscriber.send(.unavailable("Live transcript is not available for Finnish on this Mac."))
        await waitUntil { sut.livePreview?.status != .preparing }

        XCTAssertEqual(sut.livePreview?.status, .unavailable("Live transcript is not available for Finnish on this Mac."))
        XCTAssertEqual(sut.phase, .recording)
        XCTAssertEqual(capture.recordings.last?.stopCount, 0)

        await sut.toggleRecording()
        await sut.toggleRecording()
        liveTranscriber.send(.started)
        liveTranscriber.send(.failed("The speech model stopped."))
        await waitUntil { sut.livePreview?.status == .failed("The speech model stopped.") }

        XCTAssertEqual(sut.livePreview?.status, .failed("The speech model stopped."))
        XCTAssertEqual(sut.phase, .recording)
        XCTAssertEqual(capture.recordings.last?.stopCount, 0)
    }

    func testStopAnInterruptionAndQuitEachEndTheLiveTranscript() async {
        await sut.toggleRecording()
        sut.stopRecording()
        await waitUntil { liveTranscriber.terminations == 1 }
        XCTAssertEqual(liveTranscriber.terminations, 1)

        await sut.toggleRecording()
        capture.interrupt(reason: "The display was disconnected.")
        await waitUntil { liveTranscriber.terminations == 2 }
        XCTAssertEqual(liveTranscriber.terminations, 2)

        await sut.toggleRecording()
        sut.shutDown()
        await waitUntil { liveTranscriber.terminations == 3 }
        XCTAssertEqual(liveTranscriber.terminations, 3)
    }

    func testALiveUpdateFromTheFirstMeetingDoesNotShowInTheSecond() async {
        await sut.toggleRecording()
        liveTranscriber.send(.started)
        await waitUntil { sut.livePreview?.status == .live }
        liveTranscriber.send(.result(LiveResult(track: .system, start: 1, end: 2, text: "From the first meeting",
                                                isFinal: true, finalizedThrough: 2)))

        sut.stopRecording()
        await sut.toggleRecording()
        liveTranscriber.send(.started)
        await waitUntil { sut.livePreview?.status == .live }

        XCTAssertEqual(sut.livePreview?.rows, [])
    }

    func testPauseShowsTheUnfinishedLiveTextAsFinal() async {
        await sut.toggleRecording()
        liveTranscriber.send(.result(LiveResult(track: .system, start: 1, end: 2, text: "So the plan",
                                                isFinal: false, finalizedThrough: 0)))
        await waitUntil { sut.livePreview?.rows.isEmpty == false }
        XCTAssertEqual(sut.livePreview?.rows, [LiveRow(at: 1, content: .speech(.them, text: "So the plan", isFinal: false))])

        hostTime = HostTime(seconds: 1_010)
        sut.pause()

        XCTAssertEqual(sut.livePreview?.rows, [LiveRow(at: 1, content: .speech(.them, text: "So the plan", isFinal: true)),
                                                     LiveRow(at: 10, content: .pause(duration: nil))])
    }

    func testOnlyRecordingAndPausedAreCapturingAndEachSaysWhatTheStatusItemShows() {
        let phases: [RecorderPhase] = [.idle, .starting, .recording, .paused]

        XCTAssertEqual(phases.map(\.isCapturing), [false, false, true, true])
        XCTAssertEqual(phases.map(\.recordingMark), [nil, nil, .recording, .paused])
    }

    func testTheCaptureStartsWithAClockFromTheHostTimeJustBeforeIt() async {
        microphone = .notDetermined
        answerMicrophonePrompt = { [unowned self] in
            hostTime = HostTime(seconds: 1_007)
            microphone = .granted
            return true
        }

        await sut.toggleRecording()

        XCTAssertEqual(capture.clocks, [RecordingClock(origin: HostTime(seconds: 1_007))])
    }

    /// The clock the recorder makes at host time 1 000, with these boundaries applied.
    private func clock(pausedAt pause: TimeInterval, resumedAt resume: TimeInterval? = nil) -> RecordingClock {
        var clock = RecordingClock(origin: HostTime(seconds: 1_000))
        clock.pause(at: HostTime(seconds: pause))
        if let resume { clock.resume(at: HostTime(seconds: resume)) }
        return clock
    }

    func testPauseKeepsTheCaptureAndTheFolderLock() async throws {
        await sut.toggleRecording()
        hostTime = HostTime(seconds: 1_010)

        sut.pause()

        XCTAssertEqual(sut.phase, .paused)
        XCTAssertEqual(capture.recordings.count, 1)
        XCTAssertEqual(capture.recordings.first?.stopCount, 0)
        let meeting = try XCTUnwrap(MeetingFolder.all(in: root).first?.0)
        XCTAssertThrowsError(try meeting.lock()) { error in
            XCTAssertEqual(error as? MeetingLockError, .held(meeting))
        }
    }

    func testResumeHandsTheRecordingTheResumedClock() async throws {
        await sut.toggleRecording()
        let handle = try XCTUnwrap(capture.recordings.last)
        let changesBeforePause = stateChanges
        hostTime = HostTime(seconds: 1_010)

        sut.pause()

        XCTAssertEqual(sut.phase, .paused)
        XCTAssertEqual(stateChanges, changesBeforePause + 1)
        hostTime = HostTime(seconds: 1_040)

        sut.resume()

        XCTAssertEqual(handle.appliedClocks, [clock(pausedAt: 1_010), clock(pausedAt: 1_010, resumedAt: 1_040)])
        XCTAssertEqual(sut.phase, .recording)
        XCTAssertEqual(stateChanges, changesBeforePause + 2)
    }

    func testTogglePausePausesWhileRecordingAndResumesWhilePaused() async {
        await sut.toggleRecording()
        hostTime = HostTime(seconds: 1_010)

        sut.togglePause()
        XCTAssertEqual(sut.phase, .paused)

        hostTime = HostTime(seconds: 1_040)
        sut.togglePause()
        XCTAssertEqual(sut.phase, .recording)
    }

    func testPauseWhilePausedAndResumeWhileRecordingChangeNothingAndTellNoOne() async throws {
        await sut.toggleRecording()
        let handle = try XCTUnwrap(capture.recordings.last)
        let controlsChangesWhileRecording = controlsChanges
        hostTime = HostTime(seconds: 1_010)
        sut.resume()
        XCTAssertEqual(handle.appliedClocks, [])
        XCTAssertEqual(sut.phase, .recording)
        XCTAssertEqual(controlsChanges, controlsChangesWhileRecording)

        sut.pause()
        let changesAfterPause = stateChanges
        let controlsChangesAfterPause = controlsChanges
        hostTime = HostTime(seconds: 1_020)
        sut.pause()

        XCTAssertEqual(handle.appliedClocks, [clock(pausedAt: 1_010)])
        XCTAssertEqual(sut.phase, .paused)
        XCTAssertEqual(stateChanges, changesAfterPause)
        XCTAssertEqual(controlsChanges, controlsChangesAfterPause)
    }

    func testRecordingCommandsWhileStartingDoNothing() async throws {
        microphone = .notDetermined
        var prompt: CheckedContinuation<Bool, Never>?
        answerMicrophonePrompt = { await withCheckedContinuation { prompt = $0 } }
        let firstClick = Task { await sut.toggleRecording() }
        await waitUntil { prompt != nil }

        sut.pause()
        sut.resume()
        sut.togglePause()
        sut.stopRecording()
        XCTAssertEqual(sut.phase, .starting)

        microphone = .granted
        prompt?.resume(returning: true)
        await firstClick.value

        let handle = try XCTUnwrap(capture.recordings.first)
        XCTAssertEqual(capture.recordings.count, 1)
        XCTAssertEqual(sut.phase, .recording)
        XCTAssertEqual(handle.appliedClocks, [])
        XCTAssertEqual(handle.stopCount, 0)
    }

    func testADeniedMicrophoneSaysWhyAndOffersThePermissionsWindow() async {
        microphone = .denied

        await sut.toggleRecording()

        XCTAssertEqual(alerts, ["Mysli needs Microphone permission to record your side of the call."])
        XCTAssertEqual(permissionWindows, 1)
        XCTAssertEqual(sut.phase, .idle)
    }

    func testAllowingTheMicrophonePromptStartsTheRecording() async {
        microphone = .notDetermined
        answerMicrophonePrompt = { [unowned self] in microphone = .granted; return true }

        await sut.toggleRecording()

        XCTAssertEqual(sut.phase, .recording)
        XCTAssertEqual(alerts, [])
        XCTAssertEqual(permissionWindows, 0)
    }

    func testRefusingTheMicrophonePromptRecordsNothingAndSaysWhy() async {
        microphone = .notDetermined
        var prompts = 0
        answerMicrophonePrompt = { [unowned self] in prompts += 1; microphone = .denied; return false }

        await sut.toggleRecording()

        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(sut.phase, .idle)
        XCTAssertEqual(capture.recordings.count, 0)
        XCTAssertEqual(alerts, ["Mysli needs Microphone permission to record your side of the call."])
    }

    func testRecordingHoldsSystemSleepAssertionUntilPauseOrStop() async {
        XCTAssertFalse(sleepPreventer.isPreventing)
        microphone = .notDetermined
        var prompt: CheckedContinuation<Bool, Never>?
        answerMicrophonePrompt = { await withCheckedContinuation { prompt = $0 } }
        let start = Task { await sut.toggleRecording() }
        await waitUntil { prompt != nil }

        XCTAssertFalse(sleepPreventer.isPreventing, "no sleep assertion while starting")
        XCTAssertEqual(sleepPreventer.beginCount, 0)

        microphone = .granted
        prompt?.resume(returning: true)
        await start.value

        XCTAssertTrue(sleepPreventer.isPreventing)
        XCTAssertEqual(sleepPreventer.beginCount, 1)
        XCTAssertEqual(sleepPreventer.lastKeepDisplayAwake, false)
        XCTAssertEqual(sleepPreventer.lastReason, "Mysli Meeting Recording")

        sut.dismissControls()
        XCTAssertTrue(sleepPreventer.isPreventing)
        XCTAssertEqual(sleepPreventer.beginCount, 1)
        XCTAssertEqual(sleepPreventer.endCount, 0)

        hostTime = hostTime + 10
        sut.pause()
        XCTAssertFalse(sleepPreventer.isPreventing)
        XCTAssertEqual(sleepPreventer.endCount, 1)

        hostTime = hostTime + 20
        sut.resume()
        XCTAssertTrue(sleepPreventer.isPreventing)
        XCTAssertEqual(sleepPreventer.beginCount, 2)
        XCTAssertEqual(sleepPreventer.lastKeepDisplayAwake, false)

        sut.stopRecording()
        XCTAssertFalse(sleepPreventer.isPreventing)
        XCTAssertEqual(sleepPreventer.endCount, 2)
    }

    func testInterruptionShutdownAndDeinitReleaseSleepAssertion() async {
        await sut.toggleRecording()
        XCTAssertTrue(sleepPreventer.isPreventing)

        capture.interrupt(reason: "The display was disconnected.")
        XCTAssertFalse(sleepPreventer.isPreventing)

        await sut.toggleRecording()
        XCTAssertTrue(sleepPreventer.isPreventing)

        sut.shutDown()
        XCTAssertFalse(sleepPreventer.isPreventing)

        let deinitPreventer = FakeSleepPreventer()
        var ephemeral: MeetingRecorder? = MeetingRecorder(
            permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                            microphoneAccess: { .granted }),
            root: { [unowned self] in root },
            capture: FakeMeetingAudioCapture(),
            liveTranscriber: FakeLiveTranscriber(),
            notifier: FakeNotifier(),
            sleepPreventer: deinitPreventer,
            closeSavedNoticeLater: { _ in })
        _ = await ephemeral?.startRecording()
        XCTAssertTrue(deinitPreventer.isPreventing)

        ephemeral = nil
        XCTAssertFalse(deinitPreventer.isPreventing)
    }

    func testFailedSleepAssertionOrFailedStartDoesNotLeakOrBlockRecording() async {
        microphone = .denied
        await sut.toggleRecording()
        XCTAssertFalse(sleepPreventer.isPreventing)
        XCTAssertEqual(sleepPreventer.beginCount, 0)

        microphone = .granted
        sleepPreventer.failNextBegin = true
        await sut.toggleRecording()
        XCTAssertEqual(sut.phase, .recording)
        XCTAssertFalse(sleepPreventer.isPreventing)
        XCTAssertEqual(sleepPreventer.beginCount, 0)

        // Same-phase updates (such as live transcript rows) do not retry begin.
        liveTranscriber.send(.started)
        await waitUntil { sut.livePreview?.status == .live }
        XCTAssertFalse(sleepPreventer.isPreventing)
        XCTAssertEqual(sleepPreventer.beginCount, 0)
    }

    func testScreenSharingAutoHidesAndRestoresWhileManualHideAndOverrideBehaveIndependently() async {
        var requests: [MeetingControlsRequest] = []
        sut.onControlsRequest = { requests.append($0) }

        await sut.toggleRecording()
        XCTAssertNotNil(sut.controls)
        XCTAssertFalse(sut.isControlsHidden)

        // Screen sharing auto-hides, then restores automatically when sharing stops.
        sut.setScreenSharing(true)
        XCTAssertNil(sut.controls)
        XCTAssertTrue(sut.isControlsHidden)

        sut.setScreenSharing(false)
        XCTAssertNotNil(sut.controls)
        XCTAssertFalse(sut.isControlsHidden)

        // Show Meeting Controls during active screen sharing keeps controls visible for the rest of that share.
        sut.setScreenSharing(true)
        XCTAssertNil(sut.controls)
        sut.showControls()
        XCTAssertNotNil(sut.controls)
        XCTAssertFalse(sut.isControlsHidden)
        XCTAssertEqual(requests, [.focus])

        // Ending that share resets sharingOverride so the next share auto-hides again.
        sut.setScreenSharing(false)
        XCTAssertNotNil(sut.controls)
        sut.setScreenSharing(true)
        XCTAssertNil(sut.controls)

        // Manual hide during an override clears the override and stays hidden after screen sharing ends.
        sut.showControls()
        XCTAssertNotNil(sut.controls)
        sut.dismissControls()
        XCTAssertNil(sut.controls)
        sut.setScreenSharing(false)
        XCTAssertNil(sut.controls)
        XCTAssertTrue(sut.isControlsHidden)

        // Manual hide begun before screen sharing also stays hidden after screen sharing ends.
        sut.setScreenSharing(true)
        XCTAssertNil(sut.controls)
        sut.setScreenSharing(false)
        XCTAssertNil(sut.controls)

        // Next recording resets visibility state cleanly.
        sut.stopRecording()
        noticeCloses.last?()
        await sut.toggleRecording()
        XCTAssertNotNil(sut.controls)
        XCTAssertFalse(sut.isControlsHidden)
    }

    func testAShareThatGoesOnAfterTheEndHidesTheSavedNoticeButNotAnInterruption() async {
        await sut.toggleRecording()
        sut.setScreenSharing(true)
        sut.stopRecording()
        XCTAssertNil(sut.controls)

        sut.setScreenSharing(false)
        XCTAssertEqual(sut.controls?.status, .saved)

        await sut.toggleRecording()
        sut.setScreenSharing(true)
        capture.interrupt(reason: "The display was disconnected.")
        XCTAssertEqual(sut.controls?.status, .interrupted(reason: "The display was disconnected."))
    }

    func testControlsThatTheUserShowsDuringAShareStayShownAfterTheEnd() async {
        await sut.toggleRecording()
        sut.setScreenSharing(true)
        sut.showControls()
        sut.stopRecording()
        XCTAssertEqual(sut.controls?.status, .saved)
    }

    func testStartingIsNotShownOnAScreenThatIsAlreadyShared() async {
        microphone = .notDetermined
        var prompt: CheckedContinuation<Bool, Never>?
        answerMicrophonePrompt = { await withCheckedContinuation { prompt = $0 } }
        sut.onChange = { [unowned self] in if sut.phase == .starting { sut.setScreenSharing(true) } }
        let start = Task { await sut.toggleRecording() }
        await waitUntil { prompt != nil }
        XCTAssertNil(sut.controls)

        microphone = .granted
        prompt?.resume(returning: true)
        await start.value
        XCTAssertNil(sut.controls)
        sut.setScreenSharing(false)
        XCTAssertEqual(sut.controls?.status, .recording)
    }

    func testACaptureThatNeverStartsEndsWithAnAlertAndALateStreamIsStopped() async {
        var release: CheckedContinuation<Void, Never>?
        capture.holdAfterFiles = { await withCheckedContinuation { release = $0 } }
        let start = Task { await sut.toggleRecording() }
        await waitUntil { release != nil }

        startLimits.last?()
        await start.value
        XCTAssertEqual(sut.phase, .idle)
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(permissionWindows, 0)
        XCTAssertTrue(MeetingFolder.all(in: root).isEmpty)

        release?.resume()
        await waitUntil { capture.recordings.first?.stopCount == 1 }
        XCTAssertEqual(capture.recordings.first?.stopCount, 1)
        XCTAssertEqual(sut.phase, .idle)
    }

    func testAScreenRecordingRefusalAtTheStartOffersPermissions() async {
        capture.startError = MeetingCaptureError.screenRecordingDeclined
        await sut.toggleRecording()
        XCTAssertEqual(permissionWindows, 1)
    }

    func testRecordTheRestStartsAgainWithTheSameTitleAndSeries() async throws {
        _ = await sut.startRecording(title: "Weekly sync", seriesID: "series-1")
        capture.interrupt(reason: "The display was disconnected.")

        await sut.recordRest()

        XCTAssertEqual(sut.phase, .recording)
        XCTAssertEqual(sut.displayTitle, "Weekly sync")
        XCTAssertEqual(sut.activeMeeting?.seriesID, "series-1")
        XCTAssertEqual(MeetingFolder.all(in: root).count, 2)
    }

    func testTheSavedNoticeStaysWhileTheNotesAreNotSaved() async {
        var unsaved = true
        sut.hasUnsavedNotes = { _ in unsaved }
        await sut.toggleRecording()
        sut.stopRecording()

        noticeCloses.last?()
        XCTAssertEqual(sut.controls, MeetingControls(status: .saved, recordedTime: nil, hasUnsavedNotes: true))

        unsaved = false
        noticeCloses.last?()
        XCTAssertNil(sut.controls)
    }

    func testAMicrophoneWithoutBuffersIsReportedAfterTenSecondsAndNotWhilePaused() async throws {
        await sut.toggleRecording()
        let recording = try XCTUnwrap(capture.recordings.last)
        recording.activity = MicrophoneActivity()
        hostTime = hostTime + 9
        XCTAssertNil(sut.controls?.microphoneWarning)
        hostTime = hostTime + 1
        XCTAssertNotNil(sut.controls?.microphoneWarning)

        sut.pause()
        XCTAssertNil(sut.controls?.microphoneWarning)
        hostTime = hostTime + 60
        sut.resume()
        hostTime = hostTime + 9
        XCTAssertNil(sut.controls?.microphoneWarning, "The time starts again at a resume")

        hostTime = hostTime + 1
        XCTAssertNotNil(sut.controls?.microphoneWarning)
        recording.activity = MicrophoneActivity(lastBuffer: hostTime, lastSound: hostTime)
        XCTAssertNil(sut.controls?.microphoneWarning)
    }

    func testAMicrophoneAtDigitalSilenceIsReportedAfterThirtySeconds() async throws {
        await sut.toggleRecording()
        let recording = try XCTUnwrap(capture.recordings.last)
        recording.activity = MicrophoneActivity(lastBuffer: HostTime(seconds: .infinity), lastSound: hostTime + 5)
        hostTime = hostTime + 34
        XCTAssertNil(sut.controls?.microphoneWarning)
        hostTime = hostTime + 1
        XCTAssertNotNil(sut.controls?.microphoneWarning)
    }

    func testTheWarningTextShowsForTenSecondsAndDoesNotComeBackWhenTheFaultChangesKind() async throws {
        await sut.toggleRecording()
        let recording = try XCTUnwrap(capture.recordings.last)
        let start = hostTime
        recording.activity = MicrophoneActivity(lastBuffer: HostTime(seconds: .infinity), lastSound: start)
        hostTime = start + 39
        XCTAssertEqual(sut.controls?.microphoneWarning?.showsText, true)
        hostTime = start + 40
        XCTAssertEqual(sut.controls?.microphoneWarning?.showsText, false)

        recording.activity = MicrophoneActivity(lastBuffer: hostTime, lastSound: start)
        hostTime = hostTime + 10
        XCTAssertEqual(sut.controls?.microphoneWarning?.showsText, false)
    }

    func testTheWarningNamesTheMicrophoneInUseAndOnlyAChangeOfItRestartsTheTime() async throws {
        await sut.toggleRecording()
        let recording = try XCTUnwrap(capture.recordings.last)
        recording.activity = MicrophoneActivity()
        hostTime = hostTime + 10
        XCTAssertEqual(sut.controls?.microphoneWarning?.microphone, TestMicrophones.builtIn.name)

        microphones.devices.all.append(MicrophoneDevice(uid: "other", name: "Other Mic"))
        sut.microphoneMayHaveChanged()
        XCTAssertNotNil(sut.controls?.microphoneWarning, "another device is not the one in use")

        sut.pause()
        microphones.devices.systemDefault = TestMicrophones.desk
        sut.microphoneMayHaveChanged()
        hostTime = hostTime + 1
        sut.resume()
        hostTime = hostTime + 10
        XCTAssertEqual(sut.controls?.microphoneWarning?.microphone, TestMicrophones.desk.name)

        microphones.devices.systemDefault = TestMicrophones.builtIn
        sut.microphoneMayHaveChanged()
        hostTime = hostTime + 9
        XCTAssertNil(sut.controls?.microphoneWarning)
    }

    func testAClosedLidIsReportedOnlyForTheBuiltInMicrophone() async throws {
        microphones.devices.systemDefault = MicrophoneDevice(uid: "BuiltInMicrophoneDevice", name: "Built-in")
        await sut.toggleRecording()
        let recording = try XCTUnwrap(capture.recordings.last)
        recording.activity = MicrophoneActivity()
        hostTime = hostTime + 10
        XCTAssertEqual(sut.controls?.microphoneWarning?.isLidClosed, false)
        isLidClosed = true
        XCTAssertEqual(sut.controls?.microphoneWarning?.isLidClosed, true)

        microphones.devices.systemDefault = TestMicrophones.desk
        sut.microphoneMayHaveChanged()
        hostTime = hostTime + 10
        XCTAssertEqual(sut.controls?.microphoneWarning?.isLidClosed, false)
    }

    func testAnIgnoredWarningComesBackInTheNextMeeting() async throws {
        await sut.toggleRecording()
        try XCTUnwrap(capture.recordings.last).activity = MicrophoneActivity()
        hostTime = hostTime + 10
        sut.ignoreMicrophoneWarning()
        XCTAssertNil(sut.controls?.microphoneWarning)

        sut.stopRecording()
        await sut.toggleRecording()
        try XCTUnwrap(capture.recordings.last).activity = MicrophoneActivity()
        hostTime = hostTime + 10
        XCTAssertNotNil(sut.controls?.microphoneWarning)
    }

    /// The wiring only: `MicrophoneChoiceTests` has the rule for a microphone that is not connected.
    func testARecordingFollowsTheMicrophoneChoiceAndTheConnectedDevicesAlsoWhilePaused() async throws {
        let microphones = TestMicrophones()
        var selected: MicrophoneDevice? = TestMicrophones.desk
        let recorder = MeetingRecorder(
            permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                            microphoneAccess: { .granted }),
            root: { self.root },
            microphone: { MicrophoneChoice(selected: selected, devices: microphones.inputDevices()) },
            capture: capture, liveTranscriber: liveTranscriber,
            notifier: FakeNotifier(), sleepPreventer: sleepPreventer, hostNow: { self.hostTime },
            closeSavedNoticeLater: { _ in })
        defer { recorder.shutDown() }
        // The choice changes while the capture starts, when the recorder has no recording to tell yet.
        capture.holdAfterFiles = {
            selected = nil
            recorder.microphoneMayHaveChanged()
        }
        await recorder.toggleRecording()
        let recording = try XCTUnwrap(capture.recordings.last)
        XCTAssertEqual(capture.startMicrophones, ["desk"])
        XCTAssertEqual(recording.requestedMicrophones, [nil], "the check when the recording becomes active")

        selected = TestMicrophones.desk
        recorder.microphoneMayHaveChanged()
        hostTime = hostTime + 1
        recorder.pause()
        microphones.devices.all = [TestMicrophones.builtIn]
        recorder.microphoneMayHaveChanged()
        microphones.devices.all.append(TestMicrophones.desk)
        recorder.microphoneMayHaveChanged()
        XCTAssertEqual(recording.requestedMicrophones, [nil, "desk", nil, "desk"])

        recorder.stopRecording()
        recorder.microphoneMayHaveChanged()
        XCTAssertEqual(recording.requestedMicrophones.count, 4, "nothing after Stop")
    }

    func testLogsLiveTranscriptReadinessUnavailableAndFailureWithoutLeakingText() async {
        let recorded = OSAllocatedUnfairLock(initialState: [(LogLevel, String)]())
        let log = Log(category: "meeting", output: LogOutput(unified: { line in
            recorded.withLock { $0.append((line.level, line.message)) }
        }))
        let recorder = MeetingRecorder(
            permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                            microphoneAccess: { .granted }),
            root: { self.root }, capture: capture, liveTranscriber: liveTranscriber,
            notifier: FakeNotifier(), sleepPreventer: sleepPreventer,
            now: { localDate(2026, 10, 23, 14, 2) },
            hostNow: { self.hostTime },
            closeSavedNoticeLater: { self.noticeCloses.append($0) },
            log: log)
        defer { recorder.shutDown() }

        await recorder.toggleRecording()
        liveTranscriber.send(.started)
        await waitUntil { recorder.livePreview?.status == .live }
        liveTranscriber.send(.failed("secret error text"))
        await waitUntil {
            if case .failed = recorder.livePreview?.status { return true }
            return false
        }
        recorder.stopRecording()

        await recorder.toggleRecording()
        liveTranscriber.send(.unavailable("secret unavailable text"))
        await waitUntil {
            if case .unavailable = recorder.livePreview?.status { return true }
            return false
        }
        recorder.stopRecording()

        let entries = recorded.withLock { $0 }
        XCTAssertTrue(entries.contains { $0.0 == .notice && $0.1 == "Live transcript ready: engine=apple" })
        XCTAssertTrue(entries.contains { $0.0 == .error && $0.1 == "Live transcript failed: engine=apple" })
        XCTAssertTrue(entries.contains { $0.0 == .notice && $0.1 == "Live transcript unavailable: engine=apple" })
        XCTAssertFalse(entries.contains { $0.1.contains("secret") })
    }
}

private final class DelayedCapture: FakeMeetingAudioCapture {
    var release: CheckedContinuation<Void, Never>?
    var titles: [String] = []

    @MainActor
    override func start(into meeting: MeetingFolder, clock: RecordingClock, microphoneID: String?,
                        onInterrupted: @escaping @MainActor (RecordingInterruption) -> Void) async throws -> ActiveRecording {
        titles.append(MeetingFolder(url: meeting.url).title)
        let handle = try await super.start(into: meeting, clock: clock, microphoneID: microphoneID, onInterrupted: onInterrupted)
        if recordings.count == 1 { await withCheckedContinuation { release = $0 } }
        return handle
    }
}

private final class FakeAutomaticLiveTranscriber: AutomaticLiveTranscribing, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (starts: 0, continuation: nil as AsyncStream<LiveUpdate>.Continuation?))

    var starts: Int { state.withLock { $0.starts } }

    func updates(audio: [MeetingTrack: AsyncStream<WrittenAudio>],
                 languageOverride: @escaping @Sendable () -> String?) -> AsyncStream<LiveUpdate> {
        let (stream, continuation) = AsyncStream.makeStream(of: LiveUpdate.self)
        state.withLock {
            $0.starts += 1
            $0.continuation = continuation
        }
        return stream
    }

    func send(_ update: LiveUpdate) {
        let continuation = state.withLock { $0.continuation }
        continuation?.yield(update)
    }
}
