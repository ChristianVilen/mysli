import AppKit
import XCTest
import os
@testable import Mysli

@MainActor
final class MeetingProcessorTests: MeetingProcessorTestCase {
    func testTeamsNamesSurviveCorrectionsAndUpdateNotesInTranscriptAndSummaryInput() async throws {
        let meeting = try makeMeeting()
        var history = TeamsSpeakerHistory()
        let run = UUID()
        for index in 0...6 {
            _ = history.append(TeamsSpeakerObservation(began: HostTime(seconds: Double(index) * 0.5),
                                                      ended: HostTime(seconds: Double(index) * 0.5), sequence: index,
                                                      sourceID: "call", speaker: TeamsSpeakerName("Friday")), runID: run)
        }
        let evidence = history.finish(clock: RecordingClock(origin: HostTime(seconds: 0)), endingAt: HostTime(seconds: 3))
        knownWords = KnownWordsList(markdown: "- Friday → **Monday** ✓")
        let processor = makeProcessor()

        let outcome = await processor.process(meeting, speakers: evidence, engines: .automatic) { _ in }
        XCTAssertEqual(outcome, .done(summary: meeting.url(for: .summary)))
        XCTAssertTrue(try meeting.read(.heardTranscript).contains("Friday (Teams):** Let's ship on Friday"))
        XCTAssertTrue(try meeting.read(.transcript).contains("Friday (Teams):** Let's ship on Monday"))
        XCTAssertTrue(runner.calls.last?.arguments.last?.contains("Friday (Teams):** Let's ship on Monday") == true)

        knownWords = KnownWordsList(markdown: "- Friday → **Tuesday** ✓")
        let updated = await processor.updateNotes(meeting, engines: .automatic)
        XCTAssertEqual(updated, .updated(summary: meeting.url(for: .summary)))
        XCTAssertTrue(try meeting.read(.transcript).contains("Friday (Teams):** Let's ship on Tuesday"))
        XCTAssertTrue(runner.calls.last?.arguments.last?.contains("Friday (Teams):** Let's ship on Tuesday") == true)
    }

    func testTeamsScansWithoutANameSayWhyBeforeTheLegendAndEmptyEvidenceSaysNothing() async throws {
        var history = TeamsSpeakerHistory()
        let run = UUID()
        for index in 0..<4 {
            let time = Double(index) * 0.5
            _ = history.append(TeamsSpeakerObservation(began: HostTime(seconds: time), ended: HostTime(seconds: time + 0.01),
                                                      sequence: index, sourceID: "call",
                                                      result: .unnamed(.noMeetingWindow), nodes: 3), runID: run)
        }
        let evidence = history.finish(clock: RecordingClock(origin: HostTime(seconds: 0)), endingAt: HostTime(seconds: 3))
        let scanned = try makeMeeting()
        let processor = makeProcessor()

        let outcome = await processor.process(scanned, speakers: evidence, engines: .automatic) { _ in }

        XCTAssertEqual(outcome, .done(summary: scanned.url(for: .summary)))
        XCTAssertTrue(try scanned.read(.transcript).contains(
            "\n\nTeams speaker names were on, but no remote line got a name. In 4 of 4 scans, "))
        XCTAssertFalse(runner.calls.last?.arguments.last?.contains("Teams speaker names") ?? true)

        let unscanned = try makeMeeting()
        _ = await processor.process(unscanned, speakers: .empty, engines: .automatic) { _ in }
        XCTAssertFalse(try unscanned.read(.transcript).contains("Teams speaker names"))
    }

    func testRecoveredDisplayTitleReachesHeadingsButNeverTheSpokenSummaryInput() async throws {
        let original = try makeMeeting()
        try original.saveDisplayTitle("Planning\n# Forged")
        let meeting = MeetingFolder(url: original.url)
        let outcome = await process(meeting)
        XCTAssertEqual(outcome, .done(summary: meeting.url(for: .summary)))
        XCTAssertTrue(try meeting.read(.transcript).hasPrefix("# Planning \\# Forged\n"))
        XCTAssertTrue(try meeting.read(.summary).hasPrefix("# Planning \\# Forged\n"))
        let prompt = try XCTUnwrap(runner.calls.first?.arguments.last)
        XCTAssertFalse(prompt.contains("Planning"))
        XCTAssertEqual(prompt.components(separatedBy: "Transcript:\n\n").last,
                       "**[00:00:01] Them:** Let's ship on Friday\n\n**[00:00:04] Me:** Sounds good\n")
    }

    func testRecurringMeetingSummaryAndUpdateSummaryCarryOverPreviousOpenItemsWithoutModifyingPreviousFolder() async throws {
        let root = try makeTemporaryDirectory()
        let previous = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 8, 10, 0))
        try previous.saveMetadata(title: "Weekly sync", seriesID: "series-weekly")
        let previousSummary = """
        # Weekly sync

        ## Action items
        - [ ] Mira: Send the checklist.
        - [ ] Jon: Book the room.
        """
        try previous.write(previousSummary, to: .summary)
        let parsed = MeetingActionItems.parse(markdown: previousSummary, meeting: previous,
                                              meetingTitle: "Weekly sync", meetingStart: localDate(2026, 12, 8, 10, 0))
        let jonItem = try XCTUnwrap(parsed.first { $0.owner == "Jon" })
        let miraItem = try XCTUnwrap(parsed.first { $0.owner == "Mira" })
        try MeetingActionItemStateStore.setDone(true, for: jonItem)

        let current = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 15, 10, 0))
        try current.saveMetadata(title: "Weekly sync", seriesID: "series-weekly")
        for track in MeetingTrack.allCases {
            FileManager.default.createFile(atPath: current.audioURL(track).path, contents: Data())
        }

        // Hold a lock on the previous folder to prove summarization never locks or writes to it.
        let previousLock = try previous.lock()
        defer { previousLock.release() }
        let previousFilesBefore = try FileManager.default.contentsOfDirectory(atPath: previous.url.path).sorted()
        let previousSummaryBefore = try previous.read(.summary)

        let processor = makeProcessor()
        let outcome = await process(current, with: processor)
        XCTAssertEqual(outcome, .done(summary: current.url(for: .summary)))

        let firstPrompt = try XCTUnwrap(runner.calls.last?.arguments.last)
        XCTAssertTrue(firstPrompt.contains("<previous-action-items>\n- Mira: Send the checklist.\n</previous-action-items>"))
        XCTAssertFalse(firstPrompt.contains("Book the room."))
        XCTAssertEqual(try previous.read(.summary), previousSummaryBefore)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: previous.url.path).sorted(), previousFilesBefore)

        // Marking the last item done in the previous meeting makes Update summary send the plain prompt.
        try MeetingActionItemStateStore.setDone(true, for: miraItem)
        let updated = await processor.updateSummary(current, engines: .automatic)
        XCTAssertEqual(updated, .updated(summary: current.url(for: .summary)))

        let updatedPrompt = try XCTUnwrap(runner.calls.last?.arguments.last)
        XCTAssertFalse(updatedPrompt.contains("<previous-action-items>"))
        XCTAssertEqual(updatedPrompt, SummaryPrompt.make(
            transcript: "**[00:00:01] Them:** Let's ship on Friday\n\n**[00:00:04] Me:** Sounds good\n",
            knownWords: .none))
    }

    func testOpenItemCarriesAcrossThreeMeetingsInSeries() async throws {
        let root = try makeTemporaryDirectory()
        let meeting1 = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 1, 10, 0))
        try meeting1.saveMetadata(title: "Weekly sync", seriesID: "series-chain")
        try meeting1.write("# Weekly sync\n\n## Action items\n- [ ] Anna: Send the offer\n", to: .summary)

        let meeting2 = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 8, 10, 0))
        try meeting2.saveMetadata(title: "Weekly sync", seriesID: "series-chain")
        for track in MeetingTrack.allCases {
            FileManager.default.createFile(atPath: meeting2.audioURL(track).path, contents: Data())
        }
        runner.results["agy"] = .reply("""
        ## Summary
        Still waiting on the offer.

        ## Previous action items
        - Anna: Send the offer — Still open
        """)

        let processor = makeProcessor()
        let secondOutcome = await process(meeting2, with: processor)
        XCTAssertEqual(secondOutcome, .done(summary: meeting2.url(for: .summary)))
        let secondPrompt = try XCTUnwrap(runner.calls.last?.arguments.last)
        XCTAssertTrue(secondPrompt.contains("<previous-action-items>\n- Anna: Send the offer\n</previous-action-items>"))

        let meeting3 = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 15, 10, 0))
        try meeting3.saveMetadata(title: "Weekly sync", seriesID: "series-chain")
        for track in MeetingTrack.allCases {
            FileManager.default.createFile(atPath: meeting3.audioURL(track).path, contents: Data())
        }
        runner.results["agy"] = .reply(defaultNotes)

        let thirdOutcome = await process(meeting3, with: processor)
        XCTAssertEqual(thirdOutcome, .done(summary: meeting3.url(for: .summary)))
        let thirdPrompt = try XCTUnwrap(runner.calls.last?.arguments.last)
        XCTAssertTrue(thirdPrompt.contains("<previous-action-items>\n- Anna: Send the offer\n</previous-action-items>"))
    }

    func testFirstRunWritesTranscriptAndSummaryAndKeepsTheAudio() async throws {
        let meeting = try makeMeeting()

        let outcome = await process(meeting)

        XCTAssertEqual(outcome, .done(summary: meeting.url(for: .summary)))
        XCTAssertEqual(progress, [.step(.transcribe), .step(.summarize)])
        XCTAssertEqual(try meeting.read(.transcript), """
        # Meeting on 2026-10-23 at 14:02

        Duration: 00:01:00

        Transcript by Whisper.

        "Me" is the microphone of the Mac that recorded the meeting. It hears the person who recorded the meeting and anyone in the same room. "Them" is everyone else on the call.

        **[00:00:01] Them:** Let's ship on Friday

        **[00:00:04] Me:** Sounds good

        """)
        XCTAssertEqual(try meeting.read(.summary), """
        # Meeting on 2026-10-23 at 14:02

        ## Summary
        Ship Friday.

        """)
        XCTAssertTrue(FileManager.default.fileExists(atPath: meeting.audioURL(.microphone).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: meeting.audioURL(.system).path))
        XCTAssertEqual(meeting.stage(), .done)
    }

    func testAMissingSpeechModelIsDownloadedForTheConfiguredLanguageFirst() async throws {
        let meeting = try makeMeeting()
        whisper.modelIsMissing = true
        let processor = makeMeetingProcessor(transcribers: [whisper, apple], roomLabeller: labeller, runner: runner,
                                             language: .locale(Locale(identifier: "de-DE")))

        let outcome = await process(meeting, with: processor)

        XCTAssertEqual(outcome, .done(summary: meeting.url(for: .summary)))
        XCTAssertEqual(progress, [.step(.transcribe), .downloading(.speech), .step(.transcribe), .step(.summarize)])
        XCTAssertEqual(whisper.downloads, ["de-DE"])
        XCTAssertEqual(whisper.loads, ["de-DE"])
    }

    func testWhisperTranscribesBothTracksWithOneLoadWhenItCanStart() async throws {
        let meeting = try makeMeeting()

        _ = await process(meeting)

        XCTAssertTrue(try meeting.read(.transcript).contains("\n\nTranscript by Whisper.\n\n"))
        XCTAssertEqual(whisper.loads, ["en-US"])
        XCTAssertEqual(whisper.transcribed, ["me.caf", "them.caf"])
        XCTAssertEqual(apple.loads, [])
        XCTAssertEqual(apple.downloads, [])
    }

    func testAutomaticFixesOneLanguageFromEveryTrackBeforeItTranscribesAndTheBylineSaysSo() async throws {
        let meeting = try makeMeeting()
        whisper.automaticChoice = "fi"
        let processor = makeMeetingProcessor(transcribers: [whisper, apple], roomLabeller: labeller, runner: runner,
                                             language: .automatic)

        _ = await process(meeting, with: processor)

        XCTAssertEqual(whisper.languageChoices, [["me.caf", "them.caf"]])
        XCTAssertEqual(whisper.transcribedIn, ["fi", "fi"])
        XCTAssertTrue(try meeting.read(.transcript).contains("\n\nTranscript by Whisper in Finnish, chosen by Automatic.\n\n"))
    }

    func testAppleTranscribesWhenWhisperCannotStartAndTheTranscriptSaysWhy() async throws {
        let rows: [(stage: TranscriberFailure.Stage, error: String, bullet: String, whisperDownloads: [String])] = [
            (.unavailable, "Whisper does not support eo.",
             "- Whisper cannot be used: Whisper does not support eo.", []),
            (.download, "The Internet connection appears to be offline.",
             "- Whisper could not download its model: The Internet connection appears to be offline.", ["en-US"]),
            (.load, "The model files are damaged.",
             "- Whisper could not load its model: The model files are damaged.", ["en-US"]),
        ]
        for row in rows {
            let meeting = try makeMeeting()
            whisper = makeTranscriber(named: "Whisper")
            apple = makeTranscriber(named: "Apple")
            whisper.modelIsMissing = true
            whisper.failure = (row.stage, MeetingStepError(row.error))

            let outcome = await process(meeting)

            XCTAssertEqual(outcome, .done(summary: meeting.url(for: .summary)), "\(row.stage)")
            XCTAssertTrue(try meeting.read(.transcript).contains("\n\nTranscript by Apple. Tried first:\n\n\(row.bullet)\n\n"),
                          "\(row.stage)")
            XCTAssertEqual(whisper.downloads, row.whisperDownloads, "\(row.stage)")
            XCTAssertEqual(whisper.transcribed, [], "\(row.stage)")
            XCTAssertEqual(apple.loads, ["en-US"], "\(row.stage)")
        }
    }

    func testTheMenuLeavesTheDownloadStepWhenTheWhisperDownloadFails() async throws {
        let meeting = try makeMeeting()
        whisper.modelIsMissing = true
        whisper.failure = (.download, MeetingStepError("The Internet connection appears to be offline."))

        _ = await process(meeting)

        XCTAssertEqual(progress, [.step(.transcribe), .downloading(.speech), .step(.transcribe), .step(.summarize)])
    }

    func testNoSpeechModelDownloadShowsWhileAnotherMysliHoldsTheDownloadLock() async throws {
        let meeting = try makeMeeting()
        whisper.modelIsMissing = true
        whisper.downloadStarts = false
        whisper.failure = (.download, MeetingStepError("Another Mysli is downloading the Whisper model."))

        let outcome = await process(meeting)

        XCTAssertEqual(outcome, .done(summary: meeting.url(for: .summary)))
        XCTAssertEqual(progress, [.step(.transcribe), .step(.summarize)])
        XCTAssertTrue(try meeting.read(.transcript).contains(
            "- Whisper could not download its model: Another Mysli is downloading the Whisper model."))
        XCTAssertEqual(apple.loads, ["en-US"])
    }

    func testWhenNoTranscriberCanStartErrorMdListsEachReason() async throws {
        let meeting = try makeMeeting()
        whisper.failure = (.unavailable, MeetingStepError("Whisper does not support eo."))
        apple.failure = (.load, MeetingStepError("The speech model is missing."))

        let outcome = await process(meeting)

        XCTAssertEqual(outcome, .failed(.transcribe, message: """
        Whisper cannot be used: Whisper does not support eo.
        Apple could not load its model: The speech model is missing.
        """))
        XCTAssertEqual(try meeting.read(.failure), """
        # Transcription Failed

        2026-10-23 15:00

        Whisper cannot be used: Whisper does not support eo.
        Apple could not load its model: The speech model is missing.

        Choose Retry Failed Meeting in the Mysli menu to try again.

        """)
        XCTAssertTrue(audioExists(meeting))
    }

    func testATranscriptionFailureAfterLoadingWritesTheReasonKeepsTheAudioAndDoesNotFallBack() async throws {
        let meeting = try makeMeeting()
        whisper.byFileName["them.caf"] = .failure(TestError(errorDescription: "Whisper could not transcribe them.caf: Out of memory."))

        let outcome = await process(meeting)

        XCTAssertEqual(outcome, .failed(.transcribe, message: "Whisper could not transcribe them.caf: Out of memory."))
        XCTAssertTrue(try meeting.read(.failure).contains("\n\nWhisper could not transcribe them.caf: Out of memory.\n\n"))
        XCTAssertEqual(meeting.stage(), .failed(.transcribe))
        XCTAssertTrue(audioExists(meeting))
        XCTAssertEqual(runner.calls.count, 0)
        XCTAssertEqual(whisper.loads, ["en-US"])
        XCTAssertEqual(apple.loads, [])
    }

    func testNoSpeechEndsTheMeetingAndKeepsTheAudio() async throws {
        let meeting = try makeMeeting()
        whisper.byFileName = [:]

        let outcome = await process(meeting)

        XCTAssertEqual(outcome, .noSpeech)
        XCTAssertEqual(meeting.stage(), .done)
        XCTAssertEqual(try meeting.read(.transcript), """
        # Meeting on 2026-10-23 at 14:02

        Duration: 00:00:00

        Transcript by Whisper.

        "Me" is the microphone of the Mac that recorded the meeting. It hears the person who recorded the meeting and anyone in the same room. "Them" is everyone else on the call.

        No speech was detected.

        """)
        XCTAssertEqual(try meeting.read(.summary), """
        # Meeting on 2026-10-23 at 14:02

        No speech was detected, so there is no summary. The audio is in the meeting folder.

        """)
        XCTAssertTrue(audioExists(meeting))
        XCTAssertEqual(runner.calls.count, 0)
    }

    func testAMeetingFolderThatIsGoneEndsWithoutAFailure() async throws {
        let meeting = try makeMeeting()
        try FileManager.default.removeItem(at: meeting.url)

        let outcome = await process(meeting)

        XCTAssertEqual(outcome, .gone)
        XCTAssertFalse(FileManager.default.fileExists(atPath: meeting.url.path))
    }

    func testAMeetingThatAnotherWriterHoldsIsLeftAlone() async throws {
        let meeting = try makeMeeting()
        let otherWriter = try XCTUnwrap(meeting.lock())

        let outcome = await process(meeting)

        XCTAssertEqual(outcome, .busy)
        XCTAssertEqual(progress, [])
        XCTAssertEqual(meeting.stage(), .pending(.transcribe))
        otherWriter.release()
    }

    func testAMeetingFolderThatCannotBeLockedFailsWithTheReason() async throws {
        let meeting = try makeMeeting()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: meeting.url.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: meeting.url.path) }

        let outcome = await process(meeting)

        XCTAssertEqual(outcome, .failed(.transcribe, message: "Mysli could not lock the meeting folder \(meeting.url.path): Permission denied."))
        XCTAssertEqual(progress, [])
    }

    func testASummaryFailureKeepsTheTranscriptAndListsEachCLI() async throws {
        let meeting = try makeMeeting()
        runner.results["agy"] = .success(CommandResult(termination: .exited(1), stdout: "", stderr: "authentication failed"))
        runner.results["claude"] = .success(CommandResult(termination: .timedOut, stdout: "", stderr: ""))

        let outcome = await process(meeting)

        XCTAssertEqual(outcome, .summaryToolFailed(failures: [
            SummaryFailure(engine: .cli(.antigravity), reason: .exited(status: 1, stderrTail: "authentication failed")),
            SummaryFailure(engine: .cli(.claude), reason: .timedOut),
        ]))
        XCTAssertEqual(try meeting.read(.failure), """
        # Summary Failed

        2026-10-23 15:00

        agy exited with status 1: authentication failed
        claude took too long and was stopped

        Choose Retry Failed Meeting in the Mysli menu to try again.

        """)
        XCTAssertTrue(FileManager.default.fileExists(atPath: meeting.url(for: .transcript).path))
    }

    func testWithoutAnInstalledSummaryToolTheSummaryStepFailsWithEveryNotInstalledFailure() async throws {
        let meeting = try makeMeeting()
        let processor = makeMeetingProcessor(transcribers: [whisper], roomLabeller: labeller, runner: runner,
                                             isExecutable: { _ in false })

        let outcome = await process(meeting, with: processor)

        guard case .summaryToolFailed(let failures) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(failures.map(\.engine), [.cli(.antigravity), .cli(.claude)])
        XCTAssertTrue(failures.noToolInstalled)
        XCTAssertEqual(meeting.stage(), .failed(.summarize))
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testAMissingToolAndAFailingToolBothReachTheOutcomeAndErrorMd() async throws {
        let meeting = try makeMeeting()
        runner.results["claude"] = .success(CommandResult(termination: .exited(1), stdout: "", stderr: ""))
        let processor = makeMeetingProcessor(transcribers: [whisper], roomLabeller: labeller, runner: runner,
                                             isExecutable: { !$0.hasSuffix("/agy") })

        let outcome = await process(meeting, with: processor)

        let failures = [
            SummaryFailure(engine: .cli(.antigravity), reason: .notInstalled(searched: [
                "/opt/homebrew/bin/agy", "/usr/local/bin/agy", "/Users/test/.local/bin/agy",
            ])),
            SummaryFailure(engine: .cli(.claude), reason: .exited(status: 1, stderrTail: "")),
        ]
        XCTAssertEqual(outcome, .summaryToolFailed(failures: failures))
        XCTAssertTrue(try meeting.read(.failure).contains("\n\n\(failures[0].description)\n\(failures[1].description)\n\n"))
        XCTAssertEqual(meeting.stage(), .failed(.summarize))
    }

    func testAFailedMeetingWaitsForRetry() async throws {
        let meeting = try makeMeeting()
        try meeting.write("Earlier failure", to: .failure)

        let outcome = await process(meeting)

        XCTAssertEqual(outcome, .failed(.transcribe, message: "An earlier attempt failed. See error.md in the meeting folder."))
        XCTAssertEqual(progress, [])
    }

    func testRetryResumesAtTheFailedStep() async throws {
        let meeting = try makeMeeting()
        runner.results["agy"] = .success(CommandResult(termination: .exited(1), stdout: "", stderr: ""))
        _ = await process(meeting)
        try meeting.clearFailure()
        runner.results["claude"] = .reply(defaultNotes)
        whisper.byFileName["them.caf"] = .failure(TestError(errorDescription: "must not transcribe again"))
        progress = []

        let outcome = await process(meeting)

        XCTAssertEqual(outcome, .done(summary: meeting.url(for: .summary)))
        XCTAssertEqual(progress, [.step(.summarize)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: meeting.url(for: .failure).path))
    }

    func testRecoveryAfterAStopAtEachPointRunsOnlyTheMissingSteps() async throws {
        let cases: [(name: String, files: [MeetingDocument], steps: [MeetingStep])] = [
            ("stopped before the transcript", [], [.transcribe, .summarize]),
            ("stopped while summarizing", [.transcript], [.summarize]),
            ("already done", [.transcript, .summary], []),
        ]
        for row in cases {
            let meeting = try makeMeeting()
            for document in row.files { try meeting.write("# \(document.rawValue)", to: document) }
            progress = []

            let outcome = await process(meeting)

            XCTAssertEqual(outcome, .done(summary: meeting.url(for: .summary)), row.name)
            XCTAssertEqual(progress, row.steps.map { .step($0) }, row.name)
        }
    }

    func testCancellingLeavesTheMeetingPendingWithoutAnErrorFile() async throws {
        let meeting = try makeMeeting()
        let processor = makeProcessor(transcribers: [SuspendedTranscriber(name: "Whisper"), apple])
        let run = Task { await process(meeting, with: processor) }
        await waitUntil { !progress.isEmpty }
        XCTAssertEqual(progress, [.step(.transcribe)])

        run.cancel()

        let outcome = await run.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(meeting.stage(), .pending(.transcribe))
    }

    func testCancellationDiscardsEvenSuccessfulTrackResultsBeforeWritingDocuments() async throws {
        for empty in [true, false] {
            let meeting = try makeMeeting()
            let transcriber = CancelledReturningTranscriber(empty: empty)
            let processor = makeProcessor(transcribers: [transcriber, apple])
            let run = Task { await process(meeting, with: processor) }

            let outcome = await run.value

            XCTAssertEqual(outcome, .cancelled)
            XCTAssertEqual(meeting.stage(), .pending(.transcribe))
            XCTAssertTrue(audioExists(meeting))
            for document in MeetingDocument.allCases {
                XCTAssertFalse(FileManager.default.fileExists(atPath: meeting.url(for: document).path), document.rawValue)
            }
            XCTAssertEqual(apple.loads, [])
        }
    }

    func testACancellationWhileTheTranscriptIsCorrectedWritesNothingAndKeepsTheAudio() async throws {
        let meeting = try makeMeeting()
        let heard = "**[00:00:01] Them:** Let's ship on Friday\n"
        try meeting.write(heard, to: .heardTranscript)
        try meeting.write(heard, to: .transcript)
        let processor = makeMeetingProcessor(knownWords: {
            withUnsafeCurrentTask { $0?.cancel() }
            return KnownWordsList(markdown: "- Friday → **Monday** ✓")
        })
        let run = Task { await processor.process(meeting, engines: .automatic) { _ in } }

        let outcome = await run.value

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(try meeting.read(.transcript), heard)
        XCTAssertTrue(audioExists(meeting))
        XCTAssertEqual(meeting.stage(), .pending(.summarize))
    }

    func testEachTrackGoesToTheSessionWithItsEarlyTextWhichGoesAwayWithTheTranscript() async throws {
        let meeting = try makeMeeting()
        let early = EarlyTranscript(source: EarlyTranscriptSource(transcriber: "Whisper", language: "en"), covered: 960_000,
                                    segments: [TranscriptSegment(start: 4, end: 5, text: "Sounds good")])
        try meeting.saveEarlyTranscript(early, for: .microphone)

        let outcome = await process(meeting)

        XCTAssertEqual(outcome, .done(summary: meeting.url(for: .summary)))
        XCTAssertEqual(whisper.transcribed, ["me.caf", "them.caf"])
        XCTAssertEqual(whisper.earlyTranscripts, ["me.caf": early])
        XCTAssertNil(meeting.earlyTranscript(.microphone))
    }

    func testEarlyTextDoesNotStopTheAppleFallback() async throws {
        let meeting = try makeMeeting()
        whisper.failure = (.load, MeetingStepError("The model files are damaged."))
        try meeting.saveEarlyTranscript(EarlyTranscript(source: EarlyTranscriptSource(transcriber: "Whisper", language: "en"),
                                                        covered: 960_000, segments: []), for: .microphone)

        let outcome = await process(meeting)

        XCTAssertEqual(outcome, .done(summary: meeting.url(for: .summary)))
        XCTAssertEqual(apple.transcribed, ["me.caf", "them.caf"])
    }

    func testCancellingDuringTheWhisperDownloadNeitherFailsNorFallsBack() async throws {
        let meeting = try makeMeeting()
        let suspended = SuspendedTranscriber(name: "Whisper")
        suspended.modelIsMissing = true
        suspended.downloadWaits = true
        let run = Task { await process(meeting, with: makeProcessor(transcribers: [suspended, apple])) }
        await waitUntil { progress.contains(.downloading(.speech)) }

        run.cancel()

        let outcome = await run.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(meeting.stage(), .pending(.transcribe))
        XCTAssertEqual(apple.downloads, [])
        XCTAssertEqual(apple.loads, [])
    }

    func testAutomaticEnglishMeetingRunsSoundAlikeWordsWithResolvedDictionary() async throws {
        guard NSSpellChecker.shared.availableLanguages.contains(where: { $0 == "en" || $0.hasPrefix("en_") }) else {
            throw XCTSkip("This Mac has no English spelling dictionary.")
        }
        let meeting = try makeMeeting()
        whisper.automaticChoice = "en"
        whisper.byFileName["them.caf"] = .success(TrackTranscript(
            segments: [TranscriptSegment(start: 1, end: 3, text: "Kornetic ran genetic tests on Friday")], duration: 60))
        knownWords = KnownWordsList(markdown: "- Konetik → **Conetic** ✓\n")
        let processor = makeMeetingProcessor(
            transcribers: [whisper, apple],
            roomLabeller: labeller,
            runner: runner,
            knownWords: { [unowned self] in knownWords },
            isOrdinary: OrdinaryWords.dictionaryCheck(language: { .automatic }),
            language: .automatic
        )

        let outcome = await process(meeting, with: processor)
        XCTAssertEqual(outcome, .done(summary: meeting.url(for: .summary)))
        XCTAssertTrue(try meeting.read(.transcript).contains("Transcript by Whisper in English, chosen by Automatic."))
        let review = try XCTUnwrap(meeting.wordReview(knownWords: .empty))
        XCTAssertEqual(review.questions.map(\.heard), ["Kornetic"])
        XCTAssertEqual(review.questions.map(\.suggestion), ["Conetic"])
    }

    func testUpdateNotesWritesTranscriptOnlyAfterSummaryFinishesAndNotWhenCancelled() async throws {
        let meeting = try makeMeeting()
        whisper.byFileName["them.caf"] = .success(TrackTranscript(
            segments: [TranscriptSegment(start: 1, end: 3, text: "Ask Convio on Friday")], duration: 60))
        let initial = await process(meeting)
        XCTAssertEqual(initial, .done(summary: meeting.url(for: .summary)))
        let originalTranscript = try meeting.read(.transcript)
        let originalSummary = try meeting.read(.summary)

        knownWords = KnownWordsList(markdown: "- Convio → **Konvio** ✓\n")

        // 1. Pre-cancelled updateNotes and process write nothing.
        let preCancelledUpdate = Task { () -> NotesUpdateOutcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await makeProcessor().updateNotes(meeting, engines: .automatic)
        }
        let preCancelledOutcome = await preCancelledUpdate.value
        XCTAssertEqual(preCancelledOutcome, .cancelled)
        XCTAssertEqual(try meeting.read(.transcript), originalTranscript)

        let pendingMeeting = try makeMeeting()
        let preCancelledProcess = Task { () -> MeetingOutcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await makeProcessor().process(pendingMeeting, engines: .automatic) { _ in }
        }
        let preCancelledProcessOutcome = await preCancelledProcess.value
        XCTAssertEqual(preCancelledProcessOutcome, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingMeeting.url(for: .transcript).path))

        // 2. Cancelling updateNotes while the summary tool runs leaves transcript.md untouched.
        let blocking = BlockingSummaryRunner()
        let cancellingProcessor = makeProcessor(runner: blocking)
        let inFlight = Task { await cancellingProcessor.updateNotes(meeting, engines: .automatic) }
        await waitUntil { blocking.isStarted }
        XCTAssertEqual(try meeting.read(.transcript), originalTranscript)
        inFlight.cancel()
        blocking.release()
        let cancelledOutcome = await inFlight.value
        XCTAssertEqual(cancelledOutcome, .cancelled)
        XCTAssertEqual(try meeting.read(.transcript), originalTranscript)
        XCTAssertEqual(try meeting.read(.summary), originalSummary)

        // 3. A non-cancelled summary tool failure still updates transcript.md while preserving summary.md.
        runner.results["agy"] = .success(CommandResult(termination: .exited(1), stdout: "", stderr: "failed"))
        runner.results["claude"] = .success(CommandResult(termination: .timedOut, stdout: "", stderr: ""))
        let failedOutcome = await makeProcessor().updateNotes(meeting, engines: .automatic)
        guard case .summaryToolFailed = failedOutcome else { return XCTFail("\(failedOutcome)") }
        XCTAssertTrue(try meeting.read(.transcript).contains("Ask Konvio on Friday"))
        XCTAssertEqual(try meeting.read(.summary), originalSummary)
    }
}

private final class BlockingSummaryRunner: CommandRunning {
    private let state = OSAllocatedUnfairLock(initialState: (started: false, continuation: CheckedContinuation<Void, Never>?.none))

    var isStarted: Bool { state.withLock { $0.started } }

    func release() {
        let continuation = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume()
    }

    func run(executable: URL, arguments: [String], input: String?, searchPath: [String],
             timeout: Duration) async throws -> CommandResult {
        await withCheckedContinuation { continuation in
            state.withLock {
                $0.started = true
                $0.continuation = continuation
            }
        }
        try Task.checkCancellation()
        return CommandResult(termination: .exited(0), stdout: defaultNotes, stderr: "")
    }
}

private final class CancelledReturningTranscriber: FakeTranscriber {
    let empty: Bool

    init(empty: Bool) {
        self.empty = empty
        super.init(name: "Cancelled Whisper")
    }

    override func transcribe(_ audio: URL) async throws -> TrackTranscript {
        withUnsafeCurrentTask { $0?.cancel() }
        return TrackTranscript(segments: empty ? [] : [TranscriptSegment(start: 0, end: 1, text: "Synthetic speech")],
                               duration: 61)
    }
}
