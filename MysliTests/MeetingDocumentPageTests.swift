import XCTest
@testable import Mysli

final class MeetingDocumentPageTests: XCTestCase {
    private let title = "Meeting on 2026-10-23 at 14:02"

    func testASummaryInThePromptFormatHasTheTitleAndEachSection() {
        let page = SummaryPage(markdown: SummaryDocument.markdown(title: title, body: """
        ## Summary
        The team planned the release. They chose Friday.

        ## Decisions
        - Ship on Friday.
        - Keep the old login.

        ## Action items
        - [ ] Mira: Send the release notes.
        - [ ] Unclear: Book the room.

        ## Key points
        - The tests pass.
        """))

        XCTAssertEqual(page.title, title)
        XCTAssertEqual(page.blocks, [
            .heading("Summary"),
            .paragraph("The team planned the release. They chose Friday."),
            .heading("Decisions"),
            .bullet("Ship on Friday.", level: 0),
            .bullet("Keep the old login.", level: 0),
            .heading("Action items"),
            .action(done: false, owner: "Mira", task: "Send the release notes."),
            .action(done: false, owner: "Unclear", task: "Book the room."),
            .heading("Key points"),
            .bullet("The tests pass.", level: 0),
        ])
    }

    func testTheSilentMeetingSummaryIsTheTitleAndOneParagraph() {
        let page = SummaryPage(markdown: SummaryDocument.noSpeech(title: title))

        XCTAssertEqual(page.title, title)
        XCTAssertEqual(page.blocks, [.paragraph("No speech was detected, so there is no summary. The audio is in the meeting folder.")])
    }

    func testWrappedLinesJoinTheirParagraphOrItemWithOneSpaceUntilABlankLine() {
        let page = SummaryPage(markdown: """
        The team planned
          the release.
        They chose Friday.

        A new paragraph.
        - Ship
          on Friday.
        - [ ] Mira: Send
        the notes.
        """)

        XCTAssertEqual(page.blocks, [
            .paragraph("The team planned the release. They chose Friday."),
            .paragraph("A new paragraph."),
            .bullet("Ship on Friday.", level: 0),
            .action(done: false, owner: "Mira", task: "Send the notes."),
        ])
    }

    func testOnlyTheFirstTopHeadingIsTheTitleAndEveryOtherHeadingIsABlock() {
        let page = SummaryPage(markdown: """
        Text before the title.
        # Release planning
        ### Details
        # Appendix
        ####### Seven marks
        #hashtag
        """)

        XCTAssertEqual(page.title, "Release planning")
        XCTAssertEqual(page.blocks, [.paragraph("Text before the title."), .heading("Details"), .heading("Appendix"),
                                     .paragraph("####### Seven marks #hashtag")])
    }

    func testARuleEndsTheBlockAndShowsNothing() {
        let page = SummaryPage(markdown: "Ship on Friday.\n---\n- Notes\n* * *\n___\nDone.")

        XCTAssertEqual(page.blocks, [.paragraph("Ship on Friday."), .bullet("Notes", level: 0), .paragraph("Done.")])
    }

    func testWindowsLineEndingsReadLikeUnixLineEndingsInASummary() {
        let markdown = "# Planning\n\n## Summary\nShip\non Friday.\n\n- [ ] Mira: Send the notes.\n"

        XCTAssertEqual(SummaryPage(markdown: markdown.replacingOccurrences(of: "\n", with: "\r\n")),
                       SummaryPage(markdown: markdown))
    }

    // MARK: - Transcript

    private let whisper = "Whisper large-v3-v20240930_turbo"

    func testATranscriptFromTheWriterHasItsHeaderLegendAndLines() throws {
        let maikki = try XCTUnwrap(TeamsSpeakerName("Maikki"))
        let markdown = Transcript.markdown([
            TranscriptLine(speaker: .them, start: 1, text: "Let's ship on Friday"),
            TranscriptLine(speaker: .room(1), start: 4, text: "Sounds good"),
            TranscriptLine(speaker: .teams(maikki), start: 3725, text: "I will send the notes."),
        ], title: title, duration: 3800, by: whisper, after: [], rooms: .notDiarized, teams: .empty)

        let page = TranscriptPage(markdown: markdown)

        XCTAssertEqual(page.title, title)
        XCTAssertEqual(page.duration, "01:03:20")
        XCTAssertEqual(page.notes, ["Transcript by \(whisper)."])
        let legend = try XCTUnwrap(page.legend)
        XCTAssertTrue(markdown.contains("\n\n" + legend + "\n\n**[00:00:01] Them:**"))
        XCTAssertEqual(page.entries, [
            .speech(TranscriptPage.Line(time: "00:00:01", speaker: "Them", text: "Let's ship on Friday")),
            .speech(TranscriptPage.Line(time: "00:00:04", speaker: "Room 1", text: "Sounds good")),
            .speech(TranscriptPage.Line(time: "01:02:05", speaker: "Maikki (Teams)", text: "I will send the notes.")),
        ])
        XCTAssertNil(page.correctionNote)
    }

    func testALanguageTagAfterTheLabelIsTheLanguageOfTheLineAndNotItsLabelOrText() throws {
        let markdown = Transcript.markdown([
            TranscriptLine(speaker: .me, start: 1, text: "Hello everyone.", languageCode: "en"),
            TranscriptLine(speaker: .them, start: 4, text: "Jatketaan suomeksi.", languageCode: "fi"),
        ], title: title, duration: 60, by: whisper, after: [], rooms: .notDiarized, teams: .empty)

        let page = TranscriptPage(markdown: markdown)

        XCTAssertEqual(page.entries, [
            .speech(TranscriptPage.Line(time: "00:00:01", speaker: "Me", text: "Hello everyone.", language: "EN")),
            .speech(TranscriptPage.Line(time: "00:00:04", speaker: "Them", text: "Jatketaan suomeksi.", language: "FI")),
        ])
        guard case .speech(let me) = page.entries.first else { return XCTFail("No spoken line") }
        XCTAssertTrue(me.isMicrophone)
        XCTAssertEqual(Transcript.place(of: "jatketaan suomeksi", in: markdown), "Them at 00:00:04")
    }

    func testNonLanguageBracketedPrefixStaysPartOfSpokenText() {
        let markdown = Transcript.markdown([
            TranscriptLine(speaker: .me, start: 1, text: "[OK] Ship on Friday."),
            TranscriptLine(speaker: .them, start: 4, text: "[TBD] Final date."),
            TranscriptLine(speaker: .them, start: 8, text: "[FYI] Notes are shared."),
        ], title: title, duration: 60, by: whisper, after: [], rooms: .notDiarized, teams: .empty)

        let page = TranscriptPage(markdown: markdown)

        XCTAssertEqual(page.entries, [
            .speech(TranscriptPage.Line(time: "00:00:01", speaker: "Me", text: "[OK] Ship on Friday.", language: nil)),
            .speech(TranscriptPage.Line(time: "00:00:04", speaker: "Them", text: "[TBD] Final date.", language: nil)),
            .speech(TranscriptPage.Line(time: "00:00:08", speaker: "Them", text: "[FYI] Notes are shared.", language: nil)),
        ])
    }

    private func speech(_ time: String, _ speaker: String, _ text: String) -> TranscriptPage.Entry {
        .speech(TranscriptPage.Line(time: time, speaker: speaker, text: text))
    }

    /// The legend of an older version.
    private let personLegend = "\"Me\" is the person who recorded the meeting. \"Them\" is everyone else on the call."

    func testTheLegendOfAnOlderVersionIsTheLegend() {
        let page = TranscriptPage(markdown: """
        # Planning

        Duration: 00:01:00

        Transcript by Whisper.

        \(personLegend)

        **[00:00:01] Me:** Ship it.

        """)

        XCTAssertEqual(page.notes, ["Transcript by Whisper."])
        XCTAssertEqual(page.legend, personLegend)
        XCTAssertEqual(page.entries, [speech("00:00:01", "Me", "Ship it.")])
    }

    func testTheKnownWordsNoteIsTheCorrectionNoteWithoutItsRule() {
        let heard = Transcript.markdown([TranscriptLine(speaker: .them, start: 1, text: "Ask Convio.")], title: title,
                                        duration: 60, by: whisper, after: [], rooms: .notDiarized, teams: .empty)
        let corrected = Transcript.corrected(heard, by: KnownWordsList(markdown: "- Convio → **Konvio** ✓\n").corrector)

        let page = TranscriptPage(markdown: corrected.markdown)

        XCTAssertEqual(page.correctionNote, "Known words applied: Convio → Konvio (1).")
        XCTAssertEqual(page.entries, [speech("00:00:01", "Them", "Ask Konvio.")])
    }

    func testWindowsLineEndingsReadLikeUnixLineEndingsInATranscript() {
        let heard = Transcript.markdown([TranscriptLine(speaker: .them, start: 1, text: "Ask Convio.")], title: title,
                                        duration: 60, by: "Apple speech recognition", after: [offline],
                                        rooms: .notDiarized, teams: .empty)
        let markdown = Transcript.corrected(heard, by: KnownWordsList(markdown: "- Convio → **Konvio** ✓\n").corrector).markdown
        let page = TranscriptPage(markdown: markdown)

        XCTAssertNotNil(page.legend)
        XCTAssertNotNil(page.correctionNote)
        XCTAssertEqual(TranscriptPage(markdown: markdown.replacingOccurrences(of: "\n", with: "\r\n")), page)
    }

    func testOnlyMeAndRoomLabelsAreTheMicrophone() {
        let labels = ["Me", "Room 2", "Room 12", "Them", "Maikki (Teams)", "Meeting room", "Room"]

        XCTAssertEqual(labels.map { TranscriptPage.Line(time: "00:00:01", speaker: $0, text: "Hi.").isMicrophone },
                       [true, true, true, false, false, false, false])
    }

    func testNoSpeechIsTheOnlyEntry() {
        let markdown = Transcript.markdown([], title: title, duration: 60, by: whisper, after: [], rooms: .notDiarized,
                                           teams: .empty)

        XCTAssertEqual(TranscriptPage(markdown: markdown).entries, [.text("No speech was detected.")])
    }

    func testTextThatIsNoSpokenLineStaysInItsPlaceAmongTheLines() {
        let page = TranscriptPage(markdown: """
        \(personLegend)

        **[00:00:01] Me:** Ship it.

        Break for lunch.
        Back at one.

        **[01:00:04] Them:** Fine.
        """)

        XCTAssertEqual(page.entries, [speech("00:00:01", "Me", "Ship it."), .text("Break for lunch. Back at one."),
                                      speech("01:00:04", "Them", "Fine.")])
    }

    func testAWrappedSpokenLineContinuesItsTextAfterOneSpace() {
        let page = TranscriptPage(markdown: """
        \(personLegend)

        **[00:00:01] Me:** Ship it
          on Friday.
        **[00:00:04] Them:** Fine.
        """)

        XCTAssertEqual(page.entries, [speech("00:00:01", "Me", "Ship it on Friday."), speech("00:00:04", "Them", "Fine.")])
    }

    func testWithoutAKnownLegendTheNotesEndAtTheFirstSpokenLine() {
        let page = TranscriptPage(markdown: """
        # Planning

        Duration: 00:01:00

        Transcript by Whisper.

        A legend from a newer version.

        **[00:00:01] Me:** Ship it.

        **[00:00:04] Them:** Fine.

        """)

        XCTAssertEqual(page.title, "Planning")
        XCTAssertEqual(page.duration, "00:01:00")
        XCTAssertEqual(page.notes, ["Transcript by Whisper.", "A legend from a newer version."])
        XCTAssertNil(page.legend)
        XCTAssertEqual(page.entries, [speech("00:00:01", "Me", "Ship it."), speech("00:00:04", "Them", "Fine.")])
    }

    private var offline: TranscriberFailure {
        TranscriberFailure(transcriber: whisper, stage: .download, message: "The Internet connection appears to be offline.")
    }

    func testEachFailureTriedFirstStartsALineInTheNoteUnderTheByline() {
        let failures = [offline, TranscriberFailure(transcriber: "Parakeet", stage: .download, message: "The disk is full.")]
        let markdown = Transcript.markdown([TranscriptLine(speaker: .me, start: 1, text: "Sounds good")], title: title,
                                           duration: 60, by: "Apple speech recognition", after: failures,
                                           rooms: .failed(.noVoices), teams: .empty)

        XCTAssertEqual(TranscriptPage(markdown: markdown).notes, [
            "Transcript by Apple speech recognition. Tried first:",
            "- \(failures[0])\n- \(failures[1])",
            "There are no room labels. \(RoomLabelFailure.noVoices)",
        ])
    }

    func testStarAndPlusMarkBulletsAndCheckListItemsToo() {
        let page = SummaryPage(markdown: "* Ship on Friday.\n+ Keep the old login.\n* [ ] Mira: Book the room.")

        XCTAssertEqual(page.blocks, [.bullet("Ship on Friday.", level: 0), .bullet("Keep the old login.", level: 0),
                                     .action(done: false, owner: "Mira", task: "Book the room.")])
    }

    func testAnXInEitherCaseMarksAnActionDone() {
        let page = SummaryPage(markdown: "- [x] Mira: Send the notes.\n- [X] Jon: Book the room.")

        XCTAssertEqual(page.blocks, [.action(done: true, owner: "Mira", task: "Send the notes."),
                                     .action(done: true, owner: "Jon", task: "Book the room.")])
    }

    func testTheOwnerIsTheTrimmedTextBeforeTheFirstColonAndSpace() {
        let page = SummaryPage(markdown: "- [ ] Mira :  Book the room for 10:30: the big one.\n- [ ] Send the deck by 10:30.")

        XCTAssertEqual(page.blocks, [.action(done: false, owner: "Mira", task: "Book the room for 10:30: the big one."),
                                     .action(done: false, owner: nil, task: "Send the deck by 10:30.")])
    }

    func testABoldOwnerWithTheColonInsideOrAfterTheMarksIsTheOwnerWithoutTheMarks() {
        let page = SummaryPage(markdown: "- [ ] **Mira:** Send the notes.\n- [x] **Jon**: Book the room.")

        XCTAssertEqual(page.blocks, [.action(done: false, owner: "Mira", task: "Send the notes."),
                                     .action(done: true, owner: "Jon", task: "Book the room.")])
    }

    func testTextBeforeTheColonIsNoOwnerWhenItIsEmptyHasALinkOrIsOverFortyCharacters() {
        let forty = String(repeating: "a", count: 40)
        let page = SummaryPage(markdown: """
        - [ ] \(forty): Task.
        - [ ] \(forty)b: Task.
        - [ ] Check https://example.com: later.
        - [ ] : Task.
        """)

        XCTAssertEqual(page.blocks, [.action(done: false, owner: forty, task: "Task."),
                                     .action(done: false, owner: nil, task: forty + "b: Task."),
                                     .action(done: false, owner: nil, task: "Check https://example.com: later."),
                                     .action(done: false, owner: nil, task: ": Task.")])
    }

    func testTheIndentOfAnItemGivesItsLevelInTheList() {
        let page = SummaryPage(markdown: """
          - Release
              - Notes
                  - Draft
            - Date
          - Login
        \t- Old login
        """)

        XCTAssertEqual(page.blocks, [.bullet("Release", level: 0), .bullet("Notes", level: 1), .bullet("Draft", level: 2),
                                     .bullet("Date", level: 1), .bullet("Login", level: 0), .bullet("Old login", level: 1)])
    }

    func testAListAfterAHeadingOrAParagraphStartsAtLevelZero() {
        let page = SummaryPage(markdown: "- Release\n  - Notes\n\n## Next\n  - Date\n\nText.\n  - Login")

        XCTAssertEqual(page.blocks, [.bullet("Release", level: 0), .bullet("Notes", level: 1), .heading("Next"),
                                     .bullet("Date", level: 0), .paragraph("Text."), .bullet("Login", level: 0)])
    }

    func testANumberedItemIsABulletThatKeepsItsNumber() {
        let page = SummaryPage(markdown: "1. Ship on Friday.\n2) Keep the old login.")

        XCTAssertEqual(page.blocks, [.bullet("1. Ship on Friday.", level: 0), .bullet("2) Keep the old login.", level: 0)])
    }

    func testInlineMarksStayAsWrittenAndEmphasisAtTheStartOfALineIsNoBullet() {
        let page = SummaryPage(markdown: """
        *Note:* the **plan** uses `main`.

        - See [the doc](https://example.com/a_b).
        """)

        XCTAssertEqual(page.blocks, [.paragraph("*Note:* the **plan** uses `main`."),
                                     .bullet("See [the doc](https://example.com/a_b).", level: 0)])
    }

    // MARK: - Failure reason

    @MainActor
    private func failureFile(_ message: String) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let date = calendar.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 10, minute: 30))!
        return MeetingProcessor.failureText(step: .summarize, message: message, at: date)
    }

    @MainActor func testAFailureFileFromTheProcessorHasItsHeadingDateAndMessageWithoutTheHint() {
        let reason = FailureReason(markdown: failureFile("The summary tool stopped."))

        XCTAssertEqual(reason.heading, "Summary Failed")
        XCTAssertEqual(reason.date, "2026-12-08 10:30")
        XCTAssertEqual(reason.lines, ["The summary tool stopped."])
    }

    @MainActor func testEachFailureOnItsOwnLineStaysItsOwnLine() {
        let reason = FailureReason(markdown: failureFile("Claude Code: The tool stopped.\nCodex: The tool is not installed."))

        XCTAssertEqual(reason.lines, ["Claude Code: The tool stopped.", "Codex: The tool is not installed."])
    }

    func testAFileWithoutAHeadingOrADateKeepsAllItsLines() {
        let reason = FailureReason(markdown: "\nThe tool stopped.\n\n  exit code 1\n")

        XCTAssertNil(reason.heading)
        XCTAssertNil(reason.date)
        XCTAssertEqual(reason.lines, ["The tool stopped.", "", "  exit code 1"])
    }

    @MainActor func testMarkdownMarksAtTheStartOfAMessageLineStayAsWritten() {
        let reason = FailureReason(markdown: failureFile("*not emphasis\n# not a heading\n- not a list item"))

        XCTAssertEqual(reason.lines, ["*not emphasis", "# not a heading", "- not a list item"])
    }

    @MainActor func testTheHintInsideTheMessageStaysAndOnlyTheLastLineHintGoes() {
        let reason = FailureReason(markdown: failureFile("\(MeetingProcessor.retryHint)\nThe tool stopped."))

        XCTAssertEqual(reason.lines, [MeetingProcessor.retryHint, "The tool stopped."])
    }

    @MainActor func testWindowsLineEndingsReadLikeUnixLineEndingsInAFailureReason() {
        let reason = FailureReason(markdown: failureFile("Line one\nLine two").replacingOccurrences(of: "\n", with: "\r\n"))

        XCTAssertEqual(reason.heading, "Summary Failed")
        XCTAssertEqual(reason.date, "2026-12-08 10:30")
        XCTAssertEqual(reason.lines, ["Line one", "Line two"])
    }

    // MARK: - Executive summary

    @MainActor func testExecutiveSummaryExtractsExplicitSectionAndOmitsOnlyItFromBody() throws {
        let page = SummaryPage(markdown: SummaryDocument.markdown(title: title, body: """
        ## Executive summary
        - Ship **2.4** on 16 December.
        - Slow sync moves to 2.5.

        ## Summary
        The team agreed on the release plan.

        ## Decisions
        - Ship on Tuesday.
        """))

        let split = page.splitExecutiveSummary()
        let executive = try XCTUnwrap(split.executiveSummary)
        XCTAssertEqual(executive.blocks, [
            .bullet("Ship **2.4** on 16 December.", level: 0),
            .bullet("Slow sync moves to 2.5.", level: 0),
        ])
        XCTAssertEqual(executive.previewText, "Ship 2.4 on 16 December.  ·  Slow sync moves to 2.5.")

        let body = MeetingDocumentRenderer.summaryBody(split.bodyBlocks).string
        XCTAssertFalse(body.contains("Executive summary"))
        XCTAssertFalse(body.contains("Slow sync moves to 2.5."))
        XCTAssertTrue(body.contains("Summary"))
        XCTAssertTrue(body.contains("The team agreed on the release plan."))
        XCTAssertTrue(body.contains("Decisions"))
    }

    @MainActor func testExecutiveSummaryFallsBackToSummarySectionForOlderMeetings() throws {
        let page = SummaryPage(markdown: SummaryDocument.markdown(title: title, body: """
        ## Summary
        Beta testing runs until **Wednesday**. Version 2.4 ships on January 20th.

        ## Decisions
        - Ship version 2.4 on January 20th.
        """))

        let split = page.splitExecutiveSummary()
        let executive = try XCTUnwrap(split.executiveSummary)
        XCTAssertEqual(executive.blocks, [
            .paragraph("Beta testing runs until **Wednesday**. Version 2.4 ships on January 20th."),
        ])
        XCTAssertEqual(executive.previewText, "Beta testing runs until Wednesday. Version 2.4 ships on January 20th.")

        let body = MeetingDocumentRenderer.summaryBody(split.bodyBlocks).string
        XCTAssertFalse(body.contains("Beta testing runs until"))
        XCTAssertTrue(body.contains("Decisions"))
        XCTAssertTrue(body.contains("Ship version 2.4 on January 20th."))
    }

    func testExecutiveSummaryIsNilWhenNeitherSectionExistsOrSummaryIsTheOnlySection() {
        let silent = SummaryPage(markdown: SummaryDocument.noSpeech(title: title))
        XCTAssertNil(silent.splitExecutiveSummary().executiveSummary)

        let decisionsOnly = SummaryPage(markdown: "# Sync\n\n## Decisions\n- Ship Friday.\n")
        XCTAssertNil(decisionsOnly.splitExecutiveSummary().executiveSummary)

        let summaryOnly = SummaryPage(markdown: "# Sync\n\n## Summary\nA short meeting.\n")
        XCTAssertNil(summaryOnly.splitExecutiveSummary().executiveSummary)
    }

    @MainActor func testBriefSlackSummaryWithHighlightsKeepsSummarySectionInBody() {
        let page = SummaryPage(markdown: SummaryDocument.markdown(title: title, body: """
        ## Summary
        We aligned on Friday's rollout and cut the extra migration step.

        ## Highlights
        - Rollout stays on Friday.
        - Migration moves to next sprint.

        ## Action items
        - [ ] Mira: Post the rollout checklist.
        """))

        let split = page.splitExecutiveSummary()
        XCTAssertNil(split.executiveSummary)
        XCTAssertEqual(split.bodyBlocks, page.blocks)
        let body = MeetingDocumentRenderer.summaryBody(split.bodyBlocks).string
        XCTAssertTrue(body.contains("Summary"))
        XCTAssertTrue(body.contains("We aligned on Friday's rollout"))
        XCTAssertTrue(body.contains("Highlights"))
        XCTAssertTrue(body.contains("Action items"))
    }

    func testExecutiveSummaryPreviewStripsItalicsLinksAndEscapes() throws {
        let page = SummaryPage(markdown: """
        # Sync

        ## Executive summary
        - Sync is *not* a regression; see [the plan](https://example.com) and \\*note\\*.
        """)

        let executive = try XCTUnwrap(page.splitExecutiveSummary().executiveSummary)
        XCTAssertEqual(executive.previewText, "Sync is not a regression; see the plan and *note*.")
    }
}
