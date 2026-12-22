import XCTest
@testable import Mysli

@MainActor
final class MeetingNotesControllerTests: MeetingNotesTestCase {
    func testCalendarTitleAppearsInRecordingStatus() async {
        _ = await recorder.startRecording(title: "Planning")
        sut.menuWillOpen()
        XCTAssertTrue(visibleTitles.contains("● Recording · 0:00 · Planning"), "\(visibleTitles)")
        hostTime = HostTime(seconds: 1_010)
        recorder.pause()
        sut.menuWillOpen()
        XCTAssertTrue(visibleTitles.contains("Paused · 0:10 · Planning"), "\(visibleTitles)")
    }

    func testLongCalendarTitleDoesNotStretchMenu() async throws {
        let title = String(repeating: "A", count: 120)
        _ = await recorder.startRecording(title: title)
        sut.menuWillOpen()
        let status = try XCTUnwrap(item(titled: "● Recording · 0:00 · \(String(repeating: "A", count: 47))…"))
        XCTAssertEqual(status.toolTip, title)
        XCTAssertEqual(status.accessibilityLabel(), "● Recording · 0:00 · \(title)")
    }

    private func changeFolder(to folder: URL) {
        root = folder
        sut.meetingsFolderChanged()
    }

    func testChangingTheFolderImmediatelyChangesOpenAndTheNextRecording() async throws {
        let previous = try XCTUnwrap(root)
        let newFolder = previous.deletingLastPathComponent().appendingPathComponent("New notes", isDirectory: true)
        try leftoverMeeting(at: clock, failure: "Failed")
        sut.menuWillOpen()
        let retry = try XCTUnwrap(item(titled: "Retry Failed Meeting"))

        changeFolder(to: newFolder)

        XCTAssertFalse(FileManager.default.fileExists(atPath: newFolder.path))
        XCTAssertTrue(retry.isHidden)
        let open = try XCTUnwrap(item(titled: "Open Meetings Folder"))
        _ = (open.target as? NSObject)?.perform(open.action, with: open)
        XCTAssertEqual(opened, [newFolder])
        await recorder.toggleRecording()
        XCTAssertEqual(MeetingFolder.all(in: newFolder).count, 1)
        XCTAssertEqual(MeetingFolder.all(in: previous).count, 1)
    }

    func testChangingTheFolderKeepsTheActiveAndQueuedMeetingsAtTheirOriginalPaths() async throws {
        let previous = try XCTUnwrap(root)
        let queued = try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))
        let nextQueued = try leftoverMeeting(at: localDate(2026, 10, 22, 10, 0))
        await recorder.toggleRecording()
        let active = try XCTUnwrap(MeetingFolder.all(in: previous).last?.0)
        sut.resumeUnfinished()
        let newFolder = previous.deletingLastPathComponent().appendingPathComponent("Other notes")

        changeFolder(to: newFolder)
        recorder.stopRecording()
        await sut.waitUntilIdle()

        XCTAssertEqual(queued.stage(), .done)
        XCTAssertEqual(nextQueued.stage(), .done)
        XCTAssertEqual(active.stage(), .done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: newFolder.path))
        XCTAssertEqual(notifier.posted.compactMap(\.click), [queued, nextQueued, active].map { .viewMeeting($0) })
    }

    func testRecentNotesShowTheNewFolderAndKeepOnlyTheRecordingFromTheOldOne() async throws {
        for hour in 8...13 { try leftoverMeeting(at: localDate(2026, 10, 22, hour, 0), transcript: true) }
        await recorder.toggleRecording()
        let active = try XCTUnwrap(recorder.activeMeeting)
        sut.menuWillOpen()
        XCTAssertEqual(sut.recentNotesMeetings.count, 5)
        let newFolder = root.deletingLastPathComponent().appendingPathComponent("New notes", isDirectory: true)
        let earlier = try MeetingFolder.create(in: newFolder, startingAt: localDate(2026, 10, 20, 9, 0))
        let later = try MeetingFolder.create(in: newFolder, startingAt: localDate(2026, 10, 21, 9, 0))
        for meeting in [earlier, later] { try meeting.write("**[00:00:01] Them:** Hello", to: .transcript) }

        changeFolder(to: newFolder)

        XCTAssertEqual(sut.recentNotesMeetings, [active, later, earlier])
    }

    func testADeletedMeetingLeavesRecentNotesWhenTheMenuOpensAgain() throws {
        let kept = try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0), transcript: true)
        let deleted = try leftoverMeeting(at: localDate(2026, 10, 22, 10, 0), transcript: true)
        sut.menuWillOpen()
        XCTAssertEqual(sut.recentNotesMeetings, [deleted, kept])

        try FileManager.default.removeItem(at: deleted.url)
        sut.menuWillOpen()

        XCTAssertEqual(sut.recentNotesMeetings, [kept])
    }

    func testAListingThatEndsAfterANewerOneChangesNothing() throws {
        var deliveries: [@MainActor (MeetingListing) -> Void] = []
        listMeetings = { _, deliver in deliveries.append(deliver) }
        sut = makeController()
        sut.menuWillOpen()
        sut.menuWillOpen()
        XCTAssertEqual(deliveries.count, 3, "one when the menu is made, then one at each opening")

        deliveries[2](MeetingListing(newest: [], failedCount: 2, openQuestionCount: 0))
        deliveries[1](MeetingListing(newest: [], failedCount: 1, openQuestionCount: 4))

        XCTAssertEqual(visibleTitles.filter { $0.hasPrefix("Retry") || $0.hasPrefix("Check Words") }, ["Retry 2 Failed Meetings"])
    }

    private func meetingNames() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted()
    }

    func testTheIdleMenuOffersToStartRecording() {
        XCTAssertEqual(visibleTitles, ["Meeting Notes", "Start Recording Meeting", "Meetings…", "Open Meetings Folder", ""])
        XCTAssertEqual(recorder.phase, .idle)
    }

    func testHiddenControlsKeepRecordingAndShowMeetingControlsBringsThemBackWithFocus() async throws {
        await recorder.toggleRecording()
        let controlsItem = try XCTUnwrap(item(titled: "Hide Meeting Controls"))
        XCTAssertTrue(sut.validateMenuItem(controlsItem))
        XCTAssertEqual(controlsItem.title, "Hide Meeting Controls")
        _ = (controlsItem.target as? NSObject)?.perform(controlsItem.action, with: controlsItem)
        XCTAssertNil(recorder.controls)
        XCTAssertEqual(recorder.phase, .recording)

        XCTAssertTrue(sut.validateMenuItem(controlsItem))
        XCTAssertEqual(controlsItem.title, "Show Meeting Controls")
        _ = (controlsItem.target as? NSObject)?.perform(controlsItem.action, with: controlsItem)

        XCTAssertEqual(recorder.controls, MeetingControls(status: .recording, recordedTime: 0))
        XCTAssertEqual(controlsRequests, [.focus])
        XCTAssertTrue(sut.validateMenuItem(controlsItem))
        XCTAssertEqual(controlsItem.title, "Hide Meeting Controls")

        recorder.setScreenSharing(true)
        XCTAssertTrue(sut.validateMenuItem(controlsItem))
        XCTAssertEqual(controlsItem.title, "Show Meeting Controls")
        recorder.pause()
        XCTAssertTrue(sut.validateMenuItem(controlsItem))
        XCTAssertEqual(controlsItem.title, "Show Meeting Controls")
        recorder.setScreenSharing(false)
        XCTAssertTrue(sut.validateMenuItem(controlsItem))
        XCTAssertEqual(controlsItem.title, "Hide Meeting Controls")
    }

    func testRestoreDefaultPositionAsksThePanelToMoveBack() async throws {
        await recorder.toggleRecording()

        let restore = try XCTUnwrap(item(titled: "Restore Default Position"))
        _ = (restore.target as? NSObject)?.perform(restore.action, with: restore)

        XCTAssertEqual(controlsRequests, [.restoreDefaultPosition])
    }

    func testAMenuTickShowsTheRecordedTime() async {
        await recorder.toggleRecording()
        hostTime = hostTime + 245

        sut.menuTick()

        XCTAssertTrue(visibleTitles.contains("● Recording · 4:05"), "\(visibleTitles)")
    }

    func testRecordingCommandsWhileIdleDoNothingAndStartNothing() {
        recorder.pause()
        recorder.resume()
        recorder.togglePause()
        recorder.stopRecording()

        XCTAssertEqual(recorder.phase, .idle)
        XCTAssertEqual(stateChanges, 0)
        XCTAssertEqual(capture.recordings.count, 0)
        XCTAssertEqual(meetingNames(), [])
    }

    func testTheMenuOffersPauseWhileRecordingAndResumeWhilePaused() async throws {
        await recorder.toggleRecording()
        XCTAssertEqual(visibleTitles, ["Meeting Notes", "● Recording · 0:00", "Stop Recording Meeting", "Pause Recording",
                                       "Write Meeting Notes…", "Hide Meeting Controls", "Restore Default Position", "Meetings…", "Recent Meeting Notes", "Open Meetings Folder", ""])

        hostTime = HostTime(seconds: 1_010)
        let pause = try XCTUnwrap(item(titled: "Pause Recording"))
        _ = (pause.target as? NSObject)?.perform(pause.action, with: pause)

        XCTAssertEqual(recorder.phase, .paused)
        XCTAssertEqual(visibleTitles, ["Meeting Notes", "Paused · 0:10", "Stop Recording Meeting", "Resume Recording",
                                       "Write Meeting Notes…", "Hide Meeting Controls", "Restore Default Position", "Meetings…", "Recent Meeting Notes", "Open Meetings Folder", ""])

        hostTime = HostTime(seconds: 1_040)
        let resume = try XCTUnwrap(item(titled: "Resume Recording"))
        _ = (resume.target as? NSObject)?.perform(resume.action, with: resume)

        XCTAssertEqual(recorder.phase, .recording)
    }

    func testStoppingAndRestartingCannotShowThePreviousRecordingLevels() async throws {
        await recorder.toggleRecording()
        try XCTUnwrap(capture.recordings.last).levels = RecordingAudioLevels(microphone: 1, system: 0.5)
        sut.menuWillOpen()
        let meterItem = try XCTUnwrap(menu.items.first { $0.view is RecordingAudioMeterView })
        XCTAssertEqual(levelIndicators(in: try XCTUnwrap(meterItem.view)).map(\.doubleValue), [1, 0.5])

        await recorder.toggleRecording()
        await sut.waitUntilIdle()
        XCTAssertTrue(meterItem.isHidden)

        await recorder.toggleRecording()
        XCTAssertFalse(meterItem.isHidden)
        XCTAssertEqual(levelIndicators(in: try XCTUnwrap(meterItem.view)).map(\.doubleValue), [0, 0])
    }

    func testStatusMenuCloseStopsMeterUpdatesAndReopenReadsCurrentLevels() async throws {
        let interval: TimeInterval = 0.005
        meterInterval = interval
        sut = makeController()
        await recorder.toggleRecording()
        let handle = try XCTUnwrap(capture.recordings.last)
        handle.levels = RecordingAudioLevels(microphone: 0.2, system: 0.8)
        menu.removeAllItems()
        let statusMenu = StatusMenu(sections: [sut])
        statusMenu.menuWillOpen(statusMenu.menu)
        defer { statusMenu.menuDidClose(statusMenu.menu) }
        let meterItem = try XCTUnwrap(statusMenu.menu.items.first { $0.view is RecordingAudioMeterView })
        let indicators = levelIndicators(in: try XCTUnwrap(meterItem.view))
        XCTAssertEqual(indicators.map(\.doubleValue), [0.2, 0.8])

        handle.levels = RecordingAudioLevels(microphone: 0.7, system: 0.3)
        runMenuLoop(for: 1) { indicators.map(\.doubleValue) == [0.7, 0.3] }
        XCTAssertEqual(indicators.map(\.doubleValue), [0.7, 0.3])

        statusMenu.menuDidClose(statusMenu.menu)
        handle.levels = RecordingAudioLevels(microphone: 0.1, system: 0.9)
        runMenuLoop(for: 4 * interval)
        XCTAssertEqual(indicators.map(\.doubleValue), [0.7, 0.3])

        statusMenu.menuWillOpen(statusMenu.menu)
        XCTAssertEqual(indicators.map(\.doubleValue), [0.1, 0.9])
        sut.shutDown()
        XCTAssertTrue(meterItem.isHidden)
    }

    private func levelIndicators(in view: NSView) -> [NSLevelIndicator] {
        if let indicator = view as? NSLevelIndicator { return [indicator] }
        return view.subviews.flatMap { levelIndicators(in: $0) }
    }

    /// Runs the run loop as an open menu does, for `duration` or until `done`.
    private func runMenuLoop(for duration: TimeInterval, until done: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(duration)
        while !done(), Date() < deadline {
            RunLoop.current.run(mode: .eventTracking, before: min(deadline, Date().addingTimeInterval(0.001)))
        }
    }

    func testStopProcessesTheMeetingAndSaysTheNotesAreReady() async throws {
        await recorder.toggleRecording()

        await recorder.toggleRecording()
        await sut.waitUntilIdle()

        XCTAssertEqual(recorder.phase, .idle)
        XCTAssertEqual(stateChanges, 3, "starting, recording, then idle")
        XCTAssertEqual(capture.recordings.first?.stopCount, 1)
        XCTAssertEqual(notifications, ["Meeting Notes Ready: Meeting on 2026-10-23 at 14:02. Click to open the summary."])
        let meeting = try XCTUnwrap(MeetingFolder.all(in: root).first?.0)
        XCTAssertEqual(meeting.stage(), .done)
        XCTAssertEqual(notifier.posted.last?.click, .viewMeeting(meeting), "a click shows the meeting in the viewer")
        XCTAssertEqual(notifier.permissionRequests, 1, "asked at Start, not at the first notice")
        XCTAssertEqual(visibleTitles, ["Meeting Notes", "Start Recording Meeting", "Meetings…", "Recent Meeting Notes", "Open Meetings Folder", ""])
    }

    func testCaptureEndingOnItsOwnSaysSoAtOnceAndProcessesWhatWasRecorded() async throws {
        await recorder.toggleRecording()

        capture.interrupt(reason: "The display was disconnected.")

        XCTAssertEqual(recorder.phase, .idle)
        XCTAssertEqual(notifications, ["Recording Stopped: The display was disconnected. Mysli makes notes from what it recorded. To record the rest, click Record the Rest in the meeting controls."])
        await sut.waitUntilIdle()
        XCTAssertEqual(notifications.last, "Meeting Notes Ready: Meeting on 2026-10-23 at 14:02. Click to open the summary.")
    }

    func testACaptureThatEndsWhileStartingIsReportedAndProcessed() async throws {
        capture.endsWhileStarting = "The microphone stopped."

        await recorder.toggleRecording()

        XCTAssertEqual(recorder.phase, .idle)
        XCTAssertEqual(notifications, ["Recording Stopped: The microphone stopped. Mysli makes notes from what it recorded. To record the rest, click Record the Rest in the meeting controls."])
        XCTAssertEqual(liveTranscriber.starts.count, 0)
        await sut.waitUntilIdle()
        XCTAssertEqual(notifications.last, "Meeting Notes Ready: Meeting on 2026-10-23 at 14:02. Click to open the summary.")
    }

    func testCaptureThatCannotStartLeavesNoFolderAndSaysWhy() async {
        capture.startError = TestError(errorDescription: "No display is available to capture audio from.")

        await recorder.toggleRecording()

        XCTAssertEqual(recorder.phase, .idle)
        XCTAssertEqual(meetingNames(), [])
        XCTAssertEqual(alerts, ["No display is available to capture audio from."])
        XCTAssertEqual(permissionWindows, 0)
        XCTAssertEqual(notifications, [])
    }

    func testCaptureThatFailsAfterMakingItsFilesLeavesNoFolder() async {
        capture.startError = TestError(errorDescription: "The stream did not start.")
        capture.startErrorAfterFiles = true

        await recorder.toggleRecording()

        XCTAssertEqual(recorder.phase, .idle)
        XCTAssertEqual(meetingNames(), [])
        XCTAssertEqual(alerts, ["The stream did not start."])
    }

    func testMissingScreenRecordingSaysWhyAndOffersThePermissionsWindow() async {
        screenRecording = false

        await recorder.toggleRecording()

        XCTAssertEqual(alerts, ["Mysli needs Screen Recording permission to record the other people on the call."])
        XCTAssertEqual(permissionWindows, 1)
        XCTAssertEqual(capture.recordings.count, 0)
        XCTAssertEqual(meetingNames(), [])
    }

    func testASecondClickWhileTheMicrophonePromptIsUpStartsNothing() async {
        microphone = .notDetermined
        var prompt: CheckedContinuation<Bool, Never>?
        answerMicrophonePrompt = { await withCheckedContinuation { prompt = $0 } }
        let firstClick = Task { await recorder.toggleRecording() }
        await waitUntil { prompt != nil }
        XCTAssertTrue(visibleTitles.contains("Starting Recording"))
        XCTAssertEqual(item(titled: "Start Recording Meeting").map(sut.validateMenuItem), false, "the record item is disabled while starting")

        await recorder.toggleRecording()
        microphone = .granted
        prompt?.resume(returning: true)
        await firstClick.value

        XCTAssertEqual(capture.recordings.count, 1)
        XCTAssertEqual(recorder.phase, .recording)
    }

    func testLaunchFinishesUnfinishedMeetingsOnceAndLeavesFailedOnesForRetry() async throws {
        try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))
        let failed = try leftoverMeeting(at: localDate(2026, 10, 22, 10, 0), failure: "Speech model missing")

        sut.resumeUnfinished()
        sut.resumeUnfinished()
        await sut.waitUntilIdle()

        XCTAssertEqual(notifications, ["Meeting Notes Ready: Meeting on 2026-10-22 at 09:00. Click to open the summary."])
        XCTAssertEqual(failed.stage(), .failed(.transcribe))
    }

    func testRecoveryLeavesAFolderThatMysliDidNotName() async throws {
        let meeting = try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))
        let foreign = MeetingFolder(url: root.appendingPathComponent("Imported workshop", isDirectory: true))
        try FileManager.default.createDirectory(at: foreign.url.appendingPathComponent("audio"), withIntermediateDirectories: true)
        try foreign.write("**[00:00:01] Them:** Hello", to: .transcript)
        let audio = foreign.url.appendingPathComponent("audio/custom.wav")
        FileManager.default.createFile(atPath: audio.path, contents: Data())

        sut.resumeUnfinished()
        await sut.waitUntilIdle()

        XCTAssertEqual(runner.calls.count, 1)
        XCTAssertEqual(meeting.stage(), .done)
        for file in [".lock", MeetingDocument.heardTranscript.rawValue, MeetingDocument.summary.rawValue] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: foreign.url.appendingPathComponent(file).path), file)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
    }

    func testRecoveryWhileARecordingStartsLeavesItsFolderToTheRecorder() async throws {
        var release: CheckedContinuation<Void, Never>?
        capture.holdAfterFiles = { await withCheckedContinuation { release = $0 } }
        let start = Task { await recorder.toggleRecording() }
        await waitUntil { release != nil }
        XCTAssertEqual(recorder.phase, .starting)
        let meeting = try XCTUnwrap(MeetingFolder.all(in: root).first?.0)

        sut.resumeUnfinished()
        XCTAssertFalse(sut.hasJob(for: meeting))
        await sut.waitUntilIdle()

        release?.resume()
        await start.value
        XCTAssertEqual(recorder.activeMeeting, meeting)
        recorder.stopRecording()
        await sut.waitUntilIdle()
        XCTAssertEqual(meeting.stage(), .done)
        XCTAssertEqual(notifications, ["Meeting Notes Ready: Meeting on 2026-10-23 at 14:02. Click to open the summary."])
    }

    func testRetryRunsFailedMeetingsFromTheStepThatFailed() async throws {
        let failed = try leftoverMeeting(at: localDate(2026, 10, 22, 10, 0), failure: "agy exited with status 1", transcript: true)
        sut.menuWillOpen()
        XCTAssertEqual(visibleTitles, ["Meeting Notes", "Start Recording Meeting", "Retry Failed Meeting", "Meetings…", "Recent Meeting Notes", "Open Meetings Folder", ""])

        let retry = try XCTUnwrap(item(titled: "Retry Failed Meeting"))
        _ = (retry.target as? NSObject)?.perform(retry.action, with: retry)
        await sut.waitUntilIdle()

        XCTAssertEqual(failed.stage(), .done)
        XCTAssertEqual(notifications, ["Meeting Notes Ready: Meeting on 2026-10-22 at 10:00. Click to open the summary."])
        XCTAssertEqual(visibleTitles, ["Meeting Notes", "Start Recording Meeting", "Meetings…", "Recent Meeting Notes", "Open Meetings Folder", ""])
    }

    /// Recovery leaves a folder with another name, so only Retry can process it.
    func testRetryRunsAWaitingMeetingThatNothingHandlesOnce() async throws {
        let imported = MeetingFolder(url: root.appendingPathComponent("Imported", isDirectory: true))
        try FileManager.default.createDirectory(at: imported.url, withIntermediateDirectories: true)
        try imported.write("**[00:00:01] Them:** Hello", to: .transcript)
        XCTAssertEqual(imported.stage(), .pending(.summarize))
        XCTAssertTrue(sut.canRetry(imported))

        sut.retry(imported)
        XCTAssertFalse(sut.canRetry(imported))
        sut.retry(imported)
        await sut.waitUntilIdle()

        XCTAssertEqual(runner.calls.count, 1)
        XCTAssertEqual(imported.stage(), .done)
    }

    func testRetryIsNotOfferedForTheMeetingThatIsRecording() async throws {
        await recorder.toggleRecording()
        let active = try XCTUnwrap(recorder.activeMeeting)
        XCTAssertEqual(active.stage(), .pending(.transcribe))

        XCTAssertFalse(sut.canRetry(active))
    }

    func testTheRetryItemCountsTheFailedMeetings() throws {
        try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0), failure: "Speech model missing")
        try leftoverMeeting(at: localDate(2026, 10, 22, 10, 0), failure: "agy exited with status 1", transcript: true)

        sut.menuWillOpen()

        XCTAssertNotNil(item(titled: "Retry 2 Failed Meetings"))
    }

    func testAFailedTranscriptionIsReportedWithTheRetryHint() async throws {
        (transcriber as? FakeTranscriber)?.byFileName["them.caf"] = .failure(TestError(errorDescription: "The audio file could not be read."))
        try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))

        sut.resumeUnfinished()
        await sut.waitUntilIdle()

        XCTAssertEqual(notifications, ["Transcription Failed: Meeting on 2026-10-22 at 09:00. Choose Retry Failed Meeting in the Mysli menu to try again. Click to see what went wrong."])
    }

    func testTheProgressItemNamesTheStepAndTheWaitingMeetings() async throws {
        transcriber = SuspendedTranscriber()
        sut = makeController()
        try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))
        try leftoverMeeting(at: localDate(2026, 10, 22, 10, 0))

        sut.resumeUnfinished()
        await waitUntil { visibleTitles.contains("Transcribing: Meeting on 2026-10-22 at 09:00") }

        XCTAssertEqual(visibleTitles, ["Meeting Notes", "Start Recording Meeting",
                                       "Transcribing: Meeting on 2026-10-22 at 09:00", "1 more meeting waiting",
                                       "Meetings…", "Open Meetings Folder", ""])
    }

    func testQuittingWhileRecordingClosesTheFilesAndLeavesTheMeetingForTheNextLaunch() async throws {
        await recorder.toggleRecording()

        sut.shutDown()
        await sut.waitUntilIdle()

        XCTAssertEqual(capture.recordings.first?.stopCount, 1)
        XCTAssertEqual(MeetingFolder.all(in: root).map { $0.1 }, [.pending(.transcribe)])
        XCTAssertEqual(notifications, [])
    }

    func testQuittingWhileProcessingMarksNothingFailed() async throws {
        transcriber = SuspendedTranscriber()
        sut = makeController()
        let meeting = try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))
        FileManager.default.createFile(atPath: meeting.url.appendingPathComponent(".room-labels-started").path,
                                       contents: Data())
        sut.resumeUnfinished()
        await waitUntil { visibleTitles.contains("Transcribing: Meeting on 2026-10-22 at 09:00") }
        XCTAssertNotNil(item(titled: "Transcribing: Meeting on 2026-10-22 at 09:00"))

        sut.shutDown()
        await sut.waitUntilIdle()

        XCTAssertEqual(meeting.stage(), .pending(.transcribe))
        XCTAssertEqual(notifications, [])
        XCTAssertTrue(meeting.roomLabelsStarted, "the marker that a crash left, so the next run still skips room labels")
    }

    func testQuittingWhileLabellingRoomsRemovesTheMarkerSoTheNextRunLabelsTheMeeting() async throws {
        try XCTUnwrap(transcriber as? FakeTranscriber).byFileName["me.caf"] = .success(TrackTranscript(
            segments: [TranscriptSegment(start: 4, end: 5, text: "Sounds good")], duration: 59))
        roomLabeller = WaitingRoomLabeller()
        sut = makeController()
        let meeting = try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))
        FileManager.default.createFile(atPath: meeting.audioURL(.microphone).path, contents: Data())
        sut.resumeUnfinished()
        await waitUntil { [unowned self] in roomLabeller.calls == ["label me.caf"] }
        XCTAssertTrue(meeting.roomLabelsStarted)

        sut.shutDown()

        XCTAssertFalse(meeting.roomLabelsStarted, "the process ends before the processor removes the marker")
        await sut.waitUntilIdle()
        roomLabeller = FakeRoomLabeller()
        sut = makeController()
        sut.resumeUnfinished()
        await sut.waitUntilIdle()
        XCTAssertEqual(roomLabeller.calls, ["label me.caf"])
        XCTAssertFalse(try meeting.read(.transcript).contains("There are no room labels"))
    }

    func testOpenMeetingsFolderCreatesAndOpensTheConfiguredFolder() throws {
        let open = try XCTUnwrap(item(titled: "Open Meetings Folder"))

        _ = (open.target as? NSObject)?.perform(open.action, with: open)

        XCTAssertEqual(opened, [root])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
    }
}

/// `label` waits until its task is cancelled.
private final class WaitingRoomLabeller: FakeRoomLabeller {
    override func label(_ microphone: URL) async -> RoomLabels {
        let result = await super.label(microphone)
        try? await Task.sleep(for: .seconds(60))
        return result
    }
}
