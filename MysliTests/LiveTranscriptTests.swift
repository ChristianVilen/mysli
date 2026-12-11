import XCTest
@testable import Mysli

final class LiveTranscriptTests: XCTestCase {
    private var live = LiveTranscript()
    private var clock = RecordingClock(origin: HostTime(seconds: 100))

    private func apply(_ updates: LiveUpdate..., at now: TimeInterval = 100) {
        for update in updates { live.apply(update, now: HostTime(seconds: now), clock: clock) }
    }

    private var rows: [LiveRow] { live.preview(on: clock).rows }

    private func volatile(_ track: MeetingTrack, _ start: TimeInterval, _ end: TimeInterval, _ text: String,
                          finalizedThrough: TimeInterval = 0) -> LiveUpdate {
        .result(LiveResult(track: track, start: start, end: end, text: text, isFinal: false,
                           finalizedThrough: finalizedThrough))
    }

    private func final(_ track: MeetingTrack, _ start: TimeInterval, _ end: TimeInterval, _ text: String) -> LiveUpdate {
        .result(LiveResult(track: track, start: start, end: end, text: text, isFinal: true, finalizedThrough: end))
    }

    private func phrase(_ start: TimeInterval, _ end: TimeInterval, _ text: String) -> TranscriptSegment {
        TranscriptSegment(start: start, end: end, text: text)
    }

    private func speech(_ speaker: Speaker, _ at: TimeInterval, _ text: String, isFinal: Bool = true) -> LiveRow {
        LiveRow(at: at, content: .speech(speaker, text: text, isFinal: isFinal))
    }

    func testAFinalResultReplacesTheVolatileTailItCoversAndKeepsATailAfterIt() {
        apply(volatile(.system, 1, 3, "Let's ship on Fri"), final(.system, 1, 3.2, "Let's ship on Friday."))
        XCTAssertEqual(rows, [speech(.them, 1, "Let's ship on Friday.")])

        apply(volatile(.system, 8, 9, "Next"), final(.system, 6, 7, "Any questions?"))
        XCTAssertEqual(rows, [speech(.them, 1, "Let's ship on Friday."), speech(.them, 6, "Any questions?"),
                              speech(.them, 8, "Next", isFinal: false)])
    }

    /// Apple may send no final for volatile text that stopped changing, so the next final can be
    /// for later audio.
    func testAFinalForLaterAudioKeepsTheEarlierVolatileTextAsFinal() {
        apply(volatile(.system, 1, 2, "Hello there"), final(.system, 4, 5, "How are you?"))

        XCTAssertEqual(rows, [speech(.them, 1, "Hello there"), speech(.them, 4, "How are you?")])
    }

    func testAFinalWithoutTextEndsTheDraftItCoversSoTheNextDraftDoesNotKeepIt() {
        apply(volatile(.microphone, 1, 3, "We are talk"), final(.microphone, 1, 3.5, ""))
        XCTAssertEqual(rows, [])

        apply(volatile(.microphone, 5, 7, "Next", finalizedThrough: 5))
        XCTAssertEqual(rows, [speech(.me, 5, "Next", isFinal: false)])
    }

    func testAFinalReplacesOnlyTheVolatilePhrasesItOverlaps() {
        apply(.result(LiveResult(track: .system, start: 1, end: 5,
                                 phrases: [phrase(1, 2, "Hello there."), phrase(4, 4.8, "How are")],
                                 isFinal: false, finalizedThrough: 0)),
              final(.system, 4, 5, "How are you?"))

        XCTAssertEqual(rows, [speech(.them, 1, "Hello there."), speech(.them, 4, "How are you?")])
    }

    func testAVolatileTailThatALaterFinalizationTimePassesBecomesFinalAndStays() {
        apply(volatile(.microphone, 1, 3, "Sounds good"),
              volatile(.microphone, 4, 5, "and then", finalizedThrough: 3.5))
        XCTAssertEqual(rows, [speech(.me, 1, "Sounds good"), speech(.me, 4, "and then", isFinal: false)])

        apply(volatile(.microphone, 4, 6, "and then we ship", finalizedThrough: 3.5))
        XCTAssertEqual(rows, [speech(.me, 1, "Sounds good"), speech(.me, 4, "and then we ship", isFinal: false)])
    }

    func testALateFinalReplacesTheVolatileTextThatAFinalizationTimeAlreadyKept() {
        apply(volatile(.microphone, 1, 3, "Sounds good"),
              volatile(.microphone, 4, 5, "and then", finalizedThrough: 3.5),
              final(.microphone, 1, 3, "Sounds good."))

        XCTAssertEqual(rows, [speech(.me, 1, "Sounds good."), speech(.me, 4, "and then", isFinal: false)])
    }

    func testASystemFinalThatArrivesLaterRemovesTheEarlierMicrophoneEcho() {
        apply(final(.microphone, 10.5, 14.2, "we should move the launch to friday"))
        XCTAssertEqual(rows, [speech(.me, 10.5, "we should move the launch to friday")])

        apply(final(.system, 10, 14, "We should move the launch to Friday"))
        XCTAssertEqual(rows, [speech(.them, 10, "We should move the launch to Friday")])
    }

    func testAVolatileMicrophoneEchoShowsUntilItIsFinal() {
        apply(final(.system, 10, 14, "We should move the launch to Friday"),
              volatile(.microphone, 10.5, 13, "we should move the launch"))
        XCTAssertTrue(rows.contains(speech(.me, 10.5, "we should move the launch", isFinal: false)))

        apply(final(.microphone, 10.5, 14.2, "we should move the launch to friday"))
        XCTAssertEqual(rows, [speech(.them, 10, "We should move the launch to Friday")])
    }

    func testFinalRowsComeInStartOrderWithThemFirstOnATie() {
        apply(final(.microphone, 4, 5, "Sounds good."),
              final(.microphone, 8, 9, "Right on time."),
              final(.system, 1, 3, "Hello everyone."),
              final(.system, 8, 10, "Starting now, team."))

        XCTAssertEqual(rows, [speech(.them, 1, "Hello everyone."), speech(.me, 4, "Sounds good."),
                              speech(.them, 8, "Starting now, team."), speech(.me, 8, "Right on time.")])
    }

    /// Several people in one room share the microphone track, so a short gap can be a new speaker.
    func testFinalsOfOneTrackHalfASecondApartShowAsTwoRows() {
        apply(final(.microphone, 1, 3, "I think we should wait."), final(.microphone, 3.5, 5, "No, let's ship it."))

        XCTAssertEqual(rows, [speech(.me, 1, "I think we should wait."), speech(.me, 3.5, "No, let's ship it.")])
    }

    func testEachPhraseOfAFinalResultIsARowAtTheTimeItStarted() {
        apply(.result(LiveResult(track: .microphone, start: 1, end: 6,
                                 phrases: [phrase(1.2, 3, "I think we should wait."), phrase(3.4, 5.8, "No, let's ship it.")],
                                 isFinal: true, finalizedThrough: 6)))

        XCTAssertEqual(rows, [speech(.me, 1.2, "I think we should wait."), speech(.me, 3.4, "No, let's ship it.")])
    }

    func testAVolatileResultShowsARowPerPhraseAndTheNextOneReplacesThemAll() {
        apply(.result(LiveResult(track: .microphone, start: 1, end: 5,
                                 phrases: [phrase(1, 2.5, "I think we wait."), phrase(3, 4.8, "No, we")],
                                 isFinal: false, finalizedThrough: 0)))
        XCTAssertEqual(rows, [speech(.me, 1, "I think we wait.", isFinal: false), speech(.me, 3, "No, we", isFinal: false)])

        apply(volatile(.microphone, 1, 6, "I think we wait, now we ship"))
        XCTAssertEqual(rows, [speech(.me, 1, "I think we wait, now we ship", isFinal: false)])
    }

    func testAChangingSystemDraftFollowsNewerMicrophoneMessagesUntilItIsFinal() {
        apply(volatile(.system, 10, 14, "What about the S3 buck"),
              final(.microphone, 12, 13, "Yeah."), final(.microphone, 14, 15, "Okay."))

        XCTAssertEqual(rows, [speech(.me, 12, "Yeah."), speech(.me, 14, "Okay."),
                              speech(.them, 10, "What about the S3 buck", isFinal: false)])

        apply(volatile(.system, 10, 16, "What about the S3 bucket"))
        XCTAssertEqual(rows.last, speech(.them, 10, "What about the S3 bucket", isFinal: false))

        apply(final(.system, 10, 17, "What about the S3 bucket?"))
        XCTAssertEqual(rows, [speech(.them, 10, "What about the S3 bucket?"),
                              speech(.me, 12, "Yeah."), speech(.me, 14, "Okay.")])
    }

    @MainActor func testTeamsEvidenceNamesASettledSystemRowAndKeepsTheDraftAsThem() throws {
        let alice = try XCTUnwrap(TeamsSpeakerName("Alice"))
        let run = UUID()
        var history = TeamsSpeakerHistory()
        for (sequence, time) in [101.0, 101.5, 102.0].enumerated() {
            let at = HostTime(seconds: time)
            _ = history.append(TeamsSpeakerObservation(began: at, ended: at, sequence: sequence,
                                                       sourceID: "call", speaker: alice), runID: run)
        }
        let speakers = TeamsSpeakerRecording(observer: RecordingSpeakerSource(), history: history)
        apply(volatile(.system, 1, 2, "Hello"), at: 102)

        XCTAssertEqual(speakers.preview(live, on: clock).rows,
                       [speech(.them, 1, "Hello", isFinal: false)])

        live.settleTails()
        XCTAssertEqual(speakers.preview(live, on: clock).rows, [speech(.teams(alice), 1, "Hello")])
    }

    func testVolatileTailsThatStartTogetherShowThemFirst() {
        apply(volatile(.microphone, 4, 5, "Right"), volatile(.system, 4, 6, "So the plan"))

        XCTAssertEqual(rows, [speech(.them, 4, "So the plan", isFinal: false), speech(.me, 4, "Right", isFinal: false)])
    }

    func testSettleTailsTurnsEachVolatileTailIntoAFinalRow() {
        apply(volatile(.system, 50, 53, "So the plan is"),
              .result(LiveResult(track: .microphone, start: 55, end: 61,
                                 phrases: [phrase(55, 57, "That works for me."), phrase(58, 60.5, "Not for me")],
                                 isFinal: false, finalizedThrough: 0)))

        live.settleTails()

        XCTAssertEqual(rows, [speech(.them, 50, "So the plan is"), speech(.me, 55, "That works for me."),
                              speech(.me, 58, "Not for me")])
    }

    /// At Pause the analyzer can still hold audio from before the pause, so results for the
    /// settled words can come after settleTails.
    func testALaterResultReplacesASettledTailInsteadOfRepeatingIt() {
        apply(volatile(.system, 50, 53, "So the plan"))
        live.settleTails()

        apply(volatile(.system, 50, 54, "So the plan is"))
        XCTAssertEqual(rows, [speech(.them, 50, "So the plan is", isFinal: false)])

        apply(final(.system, 50, 55, "So the plan is to ship."))
        XCTAssertEqual(rows, [speech(.them, 50, "So the plan is to ship.")])
    }

    func testAPauseRowAppearsAtThePausesRecordedTimeWithItsDurationOnceResumed() {
        apply(final(.system, 50, 55, "See you after the break."))
        clock.pause(at: HostTime(seconds: 160))
        XCTAssertEqual(rows, [speech(.them, 50, "See you after the break."), LiveRow(at: 60, content: .pause(duration: nil))])

        clock.resume(at: HostTime(seconds: 190))
        apply(final(.system, 63, 64, "Welcome back."))
        XCTAssertEqual(rows, [speech(.them, 50, "See you after the break."), LiveRow(at: 60, content: .pause(duration: 30)),
                              speech(.them, 63, "Welcome back.")])
    }

    func testSecondPauseAndSpeechUseTheSameFileTimeline() {
        clock.pause(at: HostTime(seconds: 160))
        clock.resume(at: HostTime(seconds: 190))
        clock.pause(at: HostTime(seconds: 220))
        clock.resume(at: HostTime(seconds: 250))
        apply(final(.system, 97, 98, "Back again."), volatile(.microphone, 99, 100, "Yes"))

        XCTAssertEqual(rows, [LiveRow(at: 60, content: .pause(duration: 30)),
                              LiveRow(at: 93, content: .pause(duration: 30)),
                              speech(.them, 97, "Back again."), speech(.me, 99, "Yes", isFinal: false)])
    }

    func testBehindIsTheAgeOfTheNewestResultWhenItArrivedFromFourSeconds() {
        apply(final(.system, 20, 24, "Six seconds old."), at: 130)
        XCTAssertEqual(live.preview(on: clock).behind, 6)

        apply(volatile(.microphone, 28, 29, "One second old"), at: 130)
        XCTAssertNil(live.preview(on: clock).behind)
    }

    func testStatusIsPreparingUntilStartedThenLive() {
        XCTAssertEqual(live.preview(on: clock).status, .preparing)

        apply(.started)
        XCTAssertEqual(live.preview(on: clock).status, .live)
    }

    func testAFirstResultMakesTheStatusLive() {
        apply(volatile(.system, 1, 2, "Hello"))

        XCTAssertEqual(live.preview(on: clock).status, .live)
    }

    func testUnavailableKeepsItsMessage() {
        let reason = "Live transcript is not available for Finnish on this Mac."
        apply(.unavailable(reason), .started, volatile(.system, 1, 2, "Hello"), .failed("The engine stopped."))

        XCTAssertEqual(live.preview(on: clock), LivePreview(status: .unavailable(reason), rows: [], behind: nil))
    }

    func testFailedKeepsTheRowsAndIgnoresLaterResults() {
        apply(.started, final(.system, 1, 2, "Hello."), .failed("The engine stopped."),
              final(.system, 3, 4, "Later."), .started)

        XCTAssertEqual(live.preview(on: clock).status, .failed("The engine stopped."))
        XCTAssertEqual(rows, [speech(.them, 1, "Hello.")])
    }

    func testTextIsTrimmedAndTextWithoutLettersOrDigitsAddsNoRow() {
        apply(volatile(.system, 1, 2, " Hello there "))
        XCTAssertEqual(rows, [speech(.them, 1, "Hello there", isFinal: false)])

        apply(volatile(.system, 1, 2, "  "), final(.microphone, 3, 4, ""), volatile(.microphone, 5, 6, " \n"))
        XCTAssertEqual(rows, [])

        apply(volatile(.system, 0, 39, "..."), final(.microphone, 40, 41, "…"))
        XCTAssertEqual(rows, [])
    }
}
