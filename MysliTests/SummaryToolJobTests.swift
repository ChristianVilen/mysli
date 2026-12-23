import XCTest
@testable import Mysli

@MainActor
final class SummaryToolJobTests: MeetingNotesTestCase {
    private var tool = SummaryTool.antigravity
    private var style = SummaryStyle.automatic

    private func installController(transcriber: Transcribing) {
        sut.shutDown()
        sut = MeetingNotesController(
            recorder: recorder,
            root: { [unowned self] in root },
            processor: makeMeetingProcessor(transcribers: [transcriber], runner: runner),
            wordsToCheck: { _ in 0 },
            listMeetings: MeetingListing.atOnce(),
            summaryEngines: { [unowned self] in tool.defaultEngines },
            summaryStyle: { [unowned self] in style },
            isScreenShared: { false },
            notifier: notifier,
            sleepPreventer: FakeSleepPreventer(),
            openURL: { _ in })
        menu = NSMenu()
        sut.buildMenuSection(into: menu)
        runner.results["claude"] = .reply(defaultNotes)
    }

    private var toolsRun: [String] { runner.calls.map { $0.executable.lastPathComponent } }

    func testRunningTranscriptionKeepsItsToolAndNextQueuedJobReadsTheNewTool() async throws {
        let held = HeldTranscriber()
        installController(transcriber: held)
        let first = try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))
        let second = try leftoverMeeting(at: localDate(2026, 10, 22, 10, 0))
        sut.resumeUnfinished()
        await waitUntil { held.waiting }
        XCTAssertTrue(held.waiting)
        tool = .claude
        held.release()
        await sut.waitUntilIdle()
        XCTAssertEqual(toolsRun, ["agy", "claude"])
        XCTAssertEqual(first.stage(), .done)
        XCTAssertEqual(second.stage(), .done)
    }

    func testRetryAndUpdateNotesReadTheLatestChoiceWhenTheyStart() async throws {
        installController(transcriber: transcriber)
        let meeting = try leftoverMeeting(at: clock, failure: "failed", transcript: true)
        tool = .claude
        sut.menuWillOpen()
        let retry = try XCTUnwrap(item(titled: "Retry Failed Meeting"))
        _ = (retry.target as? NSObject)?.perform(retry.action, with: retry)
        await sut.waitUntilIdle()
        XCTAssertEqual(meeting.stage(), .done)
        tool = .antigravity
        sut.updateNotes(meeting)
        await sut.waitUntilIdle()
        XCTAssertEqual(toolsRun, ["claude", "agy"])
    }

    func testSummaryStyleReadsLatestDefaultAndUpdateSummaryOverrideDoesNotChangeDefault() async throws {
        installController(transcriber: transcriber)
        let meeting = try leftoverMeeting(at: clock, transcript: true)
        try meeting.write("# Meeting\n\n## Summary\nOld.\n", to: .summary)
        tool = .claude

        style = .brief
        XCTAssertTrue(sut.updateSummary(meeting))
        await sut.waitUntilIdle()
        XCTAssertTrue(try XCTUnwrap(runner.calls.last?.input).contains(SummaryStyle.brief.formatInstructions))

        XCTAssertTrue(sut.updateSummary(meeting, style: .oneOnOne))
        await sut.waitUntilIdle()
        XCTAssertTrue(try XCTUnwrap(runner.calls.last?.input).contains(SummaryStyle.oneOnOne.formatInstructions))
        XCTAssertEqual(style, .brief)

        XCTAssertTrue(sut.updateSummary(meeting))
        await sut.waitUntilIdle()
        XCTAssertTrue(try XCTUnwrap(runner.calls.last?.input).contains(SummaryStyle.brief.formatInstructions))

        style = .talk
        sut.updateNotes(meeting)
        await sut.waitUntilIdle()
        XCTAssertTrue(try XCTUnwrap(runner.calls.last?.input).contains(SummaryStyle.talk.formatInstructions))
    }
}

@MainActor
final class MeetingJobStatusTests: MeetingNotesTestCase {
    private func doneMeeting(at date: Date) throws -> MeetingFolder {
        let meeting = try leftoverMeeting(at: date, transcript: true)
        try meeting.write("# Meeting\n\n## Summary\nOld.\n", to: .summary)
        return meeting
    }

    func testTheMacStaysAwakeWhileJobsRunAndTheStatusFollowsTheQueue() async throws {
        let held = HeldTranscriber()
        transcriber = held
        sut = makeController()
        let first = try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))
        let second = try doneMeeting(at: localDate(2026, 10, 22, 10, 0))
        XCTAssertNil(sut.jobStatus(for: first))
        var changes = 0
        sut.onMeetingsChanged = { changes += 1 }

        sut.resumeUnfinished()
        sut.updateSummary(second)
        await waitUntil { held.waiting }

        XCTAssertTrue(jobSleepPreventer.isPreventing)
        XCTAssertEqual(jobSleepPreventer.lastKeepDisplayAwake, false)
        XCTAssertEqual(sut.jobStatus(for: first), .running("Transcribing"))
        XCTAssertEqual(sut.jobStatus(for: second), .waiting)
        XCTAssertGreaterThan(changes, 2, "a new step also counts as a change")

        held.release()
        await sut.waitUntilIdle()

        XCTAssertFalse(jobSleepPreventer.isPreventing)
        XCTAssertEqual(jobSleepPreventer.beginCount, 1)
        XCTAssertNil(sut.jobStatus(for: first))
        XCTAssertNil(sut.jobStatus(for: second))
    }

    func testAFailedUpdateSummaryPostsANotificationAndItsReasonStaysForAnOldMeeting() async throws {
        let old = try doneMeeting(at: localDate(2026, 10, 1, 9, 0))
        for day in 2...8 { _ = try doneMeeting(at: localDate(2026, 10, day, 9, 0)) }
        runner.results["agy"] = .reply("I cannot help with that.")
        runner.results["claude"] = .success(CommandResult(termination: .timedOut, stdout: "", stderr: ""))

        sut.updateSummary(old)
        await sut.waitUntilIdle()
        sut.menuWillOpen()

        XCTAssertEqual(notifier.posted.map(\.title), ["Summary Not Updated"])
        XCTAssertEqual(notifier.posted.map(\.click), [.viewMeeting(old)])
        guard case .failed(let reason) = sut.jobStatus(for: old) else { return XCTFail("the reason is gone") }
        XCTAssertFalse(reason.isEmpty)

        runner.results["agy"] = .reply(defaultNotes)
        sut.updateSummary(old)
        await sut.waitUntilIdle()
        XCTAssertNil(sut.jobStatus(for: old))
        XCTAssertEqual(notifier.posted.count, 1, "a success posts nothing")
    }

    func testAFailureThatCannotBeWrittenShowsAndCanBeTriedAgainInThisRun() async throws {
        let meeting = try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: meeting.url.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: meeting.url.path) }

        sut.resumeUnfinished()
        await sut.waitUntilIdle()

        XCTAssertEqual(meeting.stage(), .pending(.transcribe), "no error.md")
        guard case .failed = sut.jobStatus(for: meeting) else { return XCTFail("the failure does not show") }
        let retry = try XCTUnwrap(visibleTitles.contains("Retry Failed Meeting") ? item(titled: "Retry Failed Meeting") : nil)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: meeting.url.path)
        _ = (retry.target as? NSObject)?.perform(retry.action, with: retry)
        await sut.waitUntilIdle()

        XCTAssertEqual(meeting.stage(), .done)
        XCTAssertNil(sut.jobStatus(for: meeting))
        XCTAssertFalse(visibleTitles.contains("Retry Failed Meeting"))
    }
}

@MainActor
private final class HeldTranscriber: FakeTranscriber {
    private var continuation: CheckedContinuation<Void, Never>?
    private var held = false
    var waiting: Bool { continuation != nil }

    func release() {
        continuation?.resume()
        continuation = nil
    }

    override func transcribe(_ audio: URL) async throws -> TrackTranscript {
        if !held {
            held = true
            await withCheckedContinuation { continuation = $0 }
        }
        return TrackTranscript(segments: [TranscriptSegment(start: 1, end: 3, text: "Ship Friday")], duration: 60)
    }
}
