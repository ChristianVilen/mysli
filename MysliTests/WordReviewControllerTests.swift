import AppKit
import XCTest
@testable import Mysli

@MainActor
final class WordReviewControllerTests: XCTestCase {
    private struct Ask {
        var heard: String
        var suggestion: String?
        var kind = "company"
        var quote: String
        var reason: String?
        var place: String?
    }

    private let convio = Ask(heard: "Convio", suggestion: "Konvio", quote: "We should ask CONVIO's team about the rollout.",
                             reason: "spelled three ways", place: "Them at 00:12:31")
    private let yuri = Ask(heard: "Yuri", suggestion: "Jyri", kind: "person", quote: "Yuri has the numbers.", place: "Me at 00:12:40")
    private let myKey = Ask(heard: "my key", suggestion: "Maikki", kind: "person", quote: "Then my key will send them.")
    private let kworix = Ask(heard: "Kworix", quote: "Kworix moved the launch.")

    private var root: URL!
    private var listURL: URL!
    private var lockURL: URL!
    private var ordinary: Set<String> = []
    private var requested: [MeetingFolder] = []
    private var changes = 0
    private var sut: WordReviewController!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = try makeTemporaryDirectory()
        root = base.appendingPathComponent("Meetings", isDirectory: true)
        listURL = base.appendingPathComponent("Lists/known-words.md")
        lockURL = base.appendingPathComponent("Support/known-words.lock")
        sut = makeController(scanReviews: WordReview.atOnce)
    }

    private func makeController(scanReviews: @escaping WordReviewScanRunner) -> WordReviewController {
        let controller = WordReviewController(
            root: { [unowned self] in root },
            knownWords: KnownWordsFile(url: { [unowned self] in listURL }, lockURL: lockURL,
                                       now: { localDate(2026, 10, 28, 10, 0) }),
            scanReviews: scanReviews,
            isOrdinary: { [unowned self] in ordinary.contains($0) },
            requestUpdate: { [unowned self] in requested.append($0) },
            viewMeeting: { _ in })
        controller.onChange = { [unowned self] in changes += 1 }
        return controller
    }

    @discardableResult
    private func reviewedMeeting(at date: Date, asking asks: [Ask], skipped: [String] = []) throws -> MeetingFolder {
        let meeting = try MeetingFolder.create(in: root, startingAt: date)
        try meeting.write("**[00:12:31] Them:** We should ask CONVIO's team about the rollout.\n", to: .transcript)
        try meeting.write("# \(meeting.title)\n\nAsk Convio.\n", to: .summary)
        let questions = asks.map { ask -> [String: Any] in
            var item: [String: Any] = ["heard": ask.heard, "kind": ask.kind, "quote": ask.quote]
            if let suggestion = ask.suggestion { item["suggestion"] = suggestion }
            if let reason = ask.reason { item["reason"] = reason }
            if let place = ask.place { item["place"] = place }
            return item
        }
        let json = try JSONSerialization.data(withJSONObject: ["questions": questions])
        try meeting.write(String(decoding: json, as: UTF8.self), to: .questions)
        for question in try XCTUnwrap(meeting.wordReview(knownWords: .empty)).questions where skipped.contains(question.heard) {
            try meeting.saveSkip(question)
        }
        return meeting
    }

    private var list: String? {
        try? String(contentsOf: listURL, encoding: .utf8)
    }

    private func writeList(_ text: String) throws {
        try FileManager.default.createDirectory(at: listURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: listURL, atomically: true, encoding: .utf8)
    }

    private var questionPage: WordReviewScreen.QuestionPage? {
        guard case .question(let page)? = sut.screen?.page else { return nil }
        return page
    }

    private var finishedPage: WordReviewScreen.FinishedPage? {
        guard case .finished(let page)? = sut.screen?.page else { return nil }
        return page
    }

    /// The answers carry the key of the question on screen, as the window's buttons do.
    private func save(_ text: String) { sut.save(rightWord: text, forQuestion: questionPage?.key ?? "") }
    private func keepAsHeard() { sut.keepAsHeard(question: questionPage?.key ?? "") }
    private func skip() { sut.skip(question: questionPage?.key ?? "") }

    private func skipped(in meeting: MeetingFolder) -> Set<String>? {
        meeting.wordReview(knownWords: .empty)?.skipped
    }

    private func hasSkipFile(_ meeting: MeetingFolder) -> Bool {
        FileManager.default.fileExists(atPath: meeting.url(for: .skipped).path)
    }

    func testShowWithoutAMeetingOpensTheOldestUnfinishedReviewAtItsFirstOpenQuestion() throws {
        try reviewedMeeting(at: localDate(2026, 10, 22, 9, 0), asking: [convio], skipped: ["Convio"])
        try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio, yuri], skipped: ["Convio"])
        try reviewedMeeting(at: localDate(2026, 10, 24, 9, 0), asking: [kworix])

        sut.show(nil)

        XCTAssertEqual(questionPage?.meetingTitle, "Meeting on 2026-10-23 at 09:00")
        XCTAssertEqual(questionPage?.suggestion, "Jyri")
        XCTAssertEqual(sut.screen?.error, nil)
    }

    func testShowWithoutAMeetingClosesWhenNoQuestionIsOpen() throws {
        try reviewedMeeting(at: localDate(2026, 10, 22, 9, 0), asking: [convio], skipped: ["Convio"])
        let unfinished = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [yuri])
        sut.show(unfinished)
        XCTAssertNotNil(sut.screen)

        try unfinished.saveSkip(try XCTUnwrap(unfinished.wordReview(knownWords: .empty)?.questions.first))
        sut.show(nil)

        XCTAssertNil(sut.screen)
    }

    func testShowingAFinishedMeetingShowsItsFinishedPage() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio, yuri], skipped: ["Yuri"])
        try writeList("- Convio → **Konvio** ✓\n")

        sut.show(meeting)

        XCTAssertEqual(sut.screen, WordReviewScreen(
            page: .finished(.init(meetingTitle: "Meeting on 2026-10-23 at 09:00", canUpdateNotes: true, isUpdating: false,
                                  otherMeetings: 0, changedMeetings: [])),
            error: nil))
    }

    func testAMeetingWithoutQuestionsShowsNothing() throws {
        let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 10, 23, 9, 0))
        try meeting.write("# Summary\n", to: .summary)

        sut.show(meeting)

        XCTAssertNil(sut.screen)
    }

    func testTheQuestionPageNumbersAmongAllQuestionsAndSplitsTheQuoteAroundTheHeardForm() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [yuri, convio, kworix], skipped: ["Yuri"])

        sut.show(meeting)

        XCTAssertEqual(sut.screen, WordReviewScreen(
            page: .question(.init(meetingTitle: "Meeting on 2026-10-23 at 09:00", number: 2, count: 3, heard: "Convio",
                                  place: "Them at 00:12:31",
                                  quote: .init(before: "We should ask ", match: "CONVIO", after: "'s team about the rollout."),
                                  reason: "spelled three ways", suggestion: "Konvio", isOrdinary: false)),
            error: nil))
    }

    func testAQuestionWithoutSuggestionPlaceOrReasonHasAnEmptyField() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [kworix])

        sut.show(meeting)

        XCTAssertEqual(questionPage, .init(meetingTitle: "Meeting on 2026-10-23 at 09:00", number: 1, count: 1,
                                           heard: "Kworix", place: nil,
                                           quote: .init(before: "", match: "Kworix", after: " moved the launch."),
                                           reason: nil, suggestion: "", isOrdinary: false))
    }

    func testSavingARightWordAddsAConfirmedLineAndWritesNothingElseAndMovesOn() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio, yuri])
        sut.show(meeting)

        save(" Konvio ")

        XCTAssertEqual(list?.hasSuffix("## Added from word review\n\n- Convio → **Konvio** ✓ confirmed 2026-10-28\n"), true, list ?? "no list")
        XCTAssertFalse(hasSkipFile(meeting))
        XCTAssertEqual(questionPage?.suggestion, "Jyri")
        XCTAssertEqual(questionPage?.number, 2)
    }

    func testAnOrdinaryHeardFormOfATermSaysSoAndIsSavedWithoutACheckMark() throws {
        ordinary = ["my key"]
        var term = myKey
        term.kind = "term"
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [term])
        sut.show(meeting)
        XCTAssertEqual(questionPage?.isOrdinary, true)

        save("Maikki")

        XCTAssertEqual(list?.hasSuffix("- my key → **Maikki** (provisional: ordinary words, so only the summary checks it; added 2026-10-28)\n"),
                       true, list ?? "no list")
        XCTAssertEqual(requested, [meeting], "the list knows a provisional form too")
        XCTAssertFalse(hasSkipFile(meeting))
    }

    func testOnlyTermsAndOtherWordsGoThroughTheOrdinaryWordsCheck() throws {
        ordinary = ["my key"]
        var isOrdinaryByKind: [String: Bool] = [:]

        for (day, kind) in zip(20..., ["person", "company", "product", "term", "other"]) {
            var ask = myKey
            ask.kind = kind
            sut.show(try reviewedMeeting(at: localDate(2026, 10, day, 9, 0), asking: [ask]))
            isOrdinaryByKind[kind] = questionPage?.isOrdinary
        }

        XCTAssertEqual(isOrdinaryByKind, ["person": false, "company": false, "product": false, "term": true, "other": true])
    }

    func testSavingTheHeardFormItselfCountsAsCorrectAsHeard() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio])
        sut.show(meeting)

        save("Convio ")

        XCTAssertEqual(list?.hasSuffix("## Correct as heard\n\n- **Convio** (correct as heard; added 2026-10-28)\n"), true,
                       list ?? "no list")
        XCTAssertFalse(hasSkipFile(meeting))
    }

    func testARightWordThatDiffersFromTheHeardFormOnlyInCaseIsAReplacement() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0),
                                          asking: [Ask(heard: "chatgpt", kind: "product", quote: "Then chatgpt can start.")])
        sut.show(meeting)

        save("ChatGPT")

        XCTAssertEqual(list?.hasSuffix("## Added from word review\n\n- chatgpt → **ChatGPT** ✓ confirmed 2026-10-28\n"), true,
                       list ?? "no list")
        XCTAssertEqual(requested, [meeting], "the list closes the question")
    }

    func testCorrectAsHeardAddsTheWordToItsSectionOfTheList() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [yuri, convio])
        sut.show(meeting)

        keepAsHeard()

        XCTAssertEqual(list?.hasSuffix("## Correct as heard\n\n- **Yuri** (correct as heard; added 2026-10-28)\n"), true,
                       list ?? "no list")
        XCTAssertFalse(hasSkipFile(meeting))
        XCTAssertEqual(questionPage?.suggestion, "Konvio")
    }

    func testSkipLeavesTheListAloneAndMovesOn() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio, yuri])
        sut.show(meeting)

        skip()

        XCTAssertNil(list, "no list file")
        XCTAssertEqual(skipped(in: meeting), ["convio"])
        XCTAssertEqual(questionPage?.suggestion, "Jyri")
    }

    func testAnAnswerToAQuestionThatClosedSinceItShowedWritesNothingAndShowsTheOpenQuestion() throws {
        let answers: [(String, () -> Void)] = [("Save", { self.save("Konvio") }), ("Correct as heard", keepAsHeard),
                                               ("Skip", skip)]
        for (day, (action, answer)) in zip(22..., answers) {
            let meeting = try reviewedMeeting(at: localDate(2026, 10, day, 9, 0), asking: [convio, yuri])
            sut.show(meeting)
            XCTAssertEqual(questionPage?.heard, "Convio", action)
            // An editor or a second Mysli answers the question on screen.
            try writeList("- Convio → **Konvio** ✓\n")

            answer()

            XCTAssertEqual(list, "- Convio → **Konvio** ✓\n", action)
            XCTAssertFalse(hasSkipFile(meeting), action)
            XCTAssertEqual(questionPage?.heard, "Yuri", action)
            XCTAssertNil(sut.screen?.error, action)
            XCTAssertEqual(requested, [], action)
            try FileManager.default.removeItem(at: listURL)
        }
    }

    func testABusyListShowsWhySavesNoAnswerAndTheNextActionClearsTheError() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio, yuri])
        sut.show(meeting)
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let otherMysli = try FileLock.acquire(at: lockURL)

        save("Konvio")

        XCTAssertEqual(sut.screen?.error, KnownWordsFileError.busy.localizedDescription)
        XCTAssertNil(list)
        XCTAssertFalse(hasSkipFile(meeting))
        XCTAssertEqual(questionPage?.suggestion, "Konvio", "the question stays open")
        otherMysli.release()

        save("Konvio")

        XCTAssertNil(sut.screen?.error)
        XCTAssertEqual(list?.hasSuffix("- Convio → **Konvio** ✓ confirmed 2026-10-28\n"), true, list ?? "no list")
        XCTAssertEqual(questionPage?.heard, "Yuri")
    }

    func testAWordTheListCannotHoldShowsWhyAndSavesNothing() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio])
        sut.show(meeting)

        save("Kon / Vio")
        XCTAssertEqual(sut.screen?.error, KnownWordAdditionError.unsupported(" / ").localizedDescription)
        save("  ")
        XCTAssertEqual(sut.screen?.error, KnownWordAdditionError.empty.localizedDescription)

        XCTAssertNil(list)
        XCTAssertFalse(hasSkipFile(meeting))
        XCTAssertEqual(questionPage?.heard, "Convio", "the question stays open")
        skip()
        XCTAssertNil(sut.screen?.error)
    }

    func testASkipWriteThatFailsShowsWhyAndKeepsTheQuestionOpen() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio, yuri])
        sut.show(meeting)
        // A folder where the skip file goes, so its write fails.
        try FileManager.default.createDirectory(at: meeting.url(for: .skipped).appendingPathComponent("blocked"),
                                                withIntermediateDirectories: true)

        skip()

        XCTAssertNotNil(sut.screen?.error)
        XCTAssertEqual(questionPage?.heard, "Convio")
        XCTAssertNil(list)
    }

    func testTheFinishedPageCountsTheOtherMeetingsWithOpenQuestions() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio], skipped: ["Convio"])
        try reviewedMeeting(at: localDate(2026, 10, 22, 9, 0), asking: [yuri])
        try reviewedMeeting(at: localDate(2026, 10, 24, 9, 0), asking: [kworix])
        try reviewedMeeting(at: localDate(2026, 10, 25, 9, 0), asking: [myKey], skipped: ["my key"])

        sut.show(meeting)

        XCTAssertEqual(finishedPage?.otherMeetings, 2)
    }

    func testTheLastAnswerAsksForUpdateNotesOnceWhenTheListLearnedAWordAndCloses() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio, yuri])
        sut.show(meeting)

        save("Konvio")
        XCTAssertEqual(requested, [], "a question is still open")
        skip()

        XCTAssertEqual(requested, [meeting])
        XCTAssertNil(sut.screen)
    }

    func testTheLastAnswerMovesToTheNextMeetingAndOnlyTheMeetingInTheWindowUpdates() throws {
        let first = try reviewedMeeting(at: localDate(2026, 10, 22, 9, 0), asking: [convio])
        try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio])
        try reviewedMeeting(at: localDate(2026, 10, 24, 9, 0), asking: [yuri])
        sut.show(first)

        save("Konvio")

        XCTAssertEqual(requested, [first], "not the meeting of 2026-10-23, whose question the same answer closed")
        XCTAssertEqual(questionPage?.meetingTitle, "Meeting on 2026-10-24 at 09:00")
        XCTAssertEqual(questionPage?.heard, "Yuri")
    }

    func testWhenEveryAnswerIsSkipTheLastSkipClosesWithoutUpdateNotes() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio, yuri])
        sut.show(meeting)

        skip()
        skip()

        XCTAssertEqual(requested, [])
        XCTAssertNil(sut.screen)
        XCTAssertEqual(skipped(in: meeting), ["convio", "yuri"])
    }

    func testAFailedWriteOfTheLastAnswerKeepsTheQuestionOpenAndAsksForNothing() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio])
        sut.show(meeting)
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let otherMysli = try FileLock.acquire(at: lockURL)
        defer { otherMysli.release() }

        save("Konvio")

        XCTAssertEqual(sut.screen?.error, KnownWordsFileError.busy.localizedDescription)
        XCTAssertEqual(questionPage?.heard, "Convio")
        XCTAssertEqual(requested, [])
    }

    func testAFinishedMeetingOpenedLaterStillOffersUpdateNotesAndAsksOnce() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio])
        try writeList("- Convio → **Konvio** ✓\n")
        sut.show(meeting)
        XCTAssertEqual(finishedPage?.canUpdateNotes, true)

        sut.updateNotes()
        sut.updateNotes()

        XCTAssertEqual(requested, [meeting])
        XCTAssertEqual(finishedPage, .init(meetingTitle: "Meeting on 2026-10-23 at 09:00", canUpdateNotes: false,
                                           isUpdating: true, otherMeetings: 0, changedMeetings: []))
    }

    func testUpdateNotesAsksNothingWhileAQuestionIsOpenOrEveryAnswerIsSkip() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio])
        sut.show(meeting)

        sut.updateNotes()
        skip()
        sut.updateNotes()

        XCTAssertEqual(requested, [])
    }

    func testAnAnswerInOneMeetingClosesTheSameQuestionInAnother() throws {
        let first = try reviewedMeeting(at: localDate(2026, 10, 22, 9, 0), asking: [convio])
        let second = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio, yuri])
        sut.show(first)

        save("Konvio")

        XCTAssertEqual(questionPage?.meetingTitle, "Meeting on 2026-10-23 at 09:00")
        XCTAssertEqual(questionPage?.heard, "Yuri")
        XCTAssertEqual(questionPage?.number, 2)
        skip()
        XCTAssertEqual(requested, [first, second], "the list learned Convio, a word of both meetings")
        XCTAssertNil(sut.screen, "the window updated both meetings, so no meeting is left to list")
        XCTAssertEqual(skipped(in: second), ["yuri"])
        XCTAssertEqual(list?.components(separatedBy: "**Konvio**").count, 2, "one line for Convio: \(list ?? "no list")")
    }

    func testTheLastAnswerListsTheOtherMeetingsThatItChangedAndOneClickUpdatesOnlyThem() throws {
        let first = try reviewedMeeting(at: localDate(2026, 10, 22, 9, 0), asking: [convio])
        let second = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio])
        try reviewedMeeting(at: localDate(2026, 10, 24, 9, 0), asking: [yuri], skipped: ["Yuri"])
        sut.show(first)

        save("Konvio")

        XCTAssertEqual(requested, [first], "only the meeting in the window updates by itself")
        XCTAssertEqual(finishedPage, .init(meetingTitle: "Meeting on 2026-10-22 at 09:00", canUpdateNotes: false,
                                           isUpdating: true, otherMeetings: 0,
                                           changedMeetings: ["Meeting on 2026-10-23 at 09:00"]))

        sut.updateChangedMeetings()
        sut.updateChangedMeetings()

        XCTAssertEqual(requested, [first, second])
        XCTAssertEqual(finishedPage?.changedMeetings, [])
        XCTAssertEqual(finishedPage?.isUpdating, true)
    }

    func testNextMeetingShowsTheOldestOtherMeetingWithOpenQuestions() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio], skipped: ["Convio"])
        try reviewedMeeting(at: localDate(2026, 10, 24, 9, 0), asking: [kworix])
        try reviewedMeeting(at: localDate(2026, 10, 22, 9, 0), asking: [yuri])
        sut.show(meeting)

        sut.showNextMeeting()

        XCTAssertEqual(questionPage?.meetingTitle, "Meeting on 2026-10-22 at 09:00")
    }

    func testCloseClearsTheScreenAndEveryChangeTellsTheWindowOnce() throws {
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [convio, yuri])

        sut.show(meeting)
        XCTAssertEqual(changes, 1)
        skip()
        XCTAssertEqual(changes, 2)
        sut.close()
        XCTAssertNil(sut.screen)
        XCTAssertEqual(changes, 3)
        sut.close()
        XCTAssertEqual(changes, 3, "closing a closed window changes nothing")
        skip()
        XCTAssertEqual(skipped(in: meeting), ["convio"], "no answer without an open window")
    }

    func testTheWindowWaitsForTheFolderScanAndTakesItsStepsInTheOrderOfTheActions() throws {
        var scans: [@MainActor () -> Void] = []
        sut = makeController(scanReviews: { root, list, meeting, deliver in
            scans.append { deliver(WordReview.scan(in: root, knownWords: list, checking: meeting)) }
        })
        let finished = try reviewedMeeting(at: localDate(2026, 10, 22, 9, 0), asking: [convio], skipped: ["Convio"])
        try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [yuri])

        sut.show(finished)
        sut.showNextMeeting()
        XCTAssertNil(sut.screen)
        XCTAssertEqual(scans.count, 2)

        scans[1]()
        XCTAssertNil(sut.screen, "the step of the earlier action comes first")
        scans[0]()
        XCTAssertEqual(questionPage?.meetingTitle, "Meeting on 2026-10-23 at 09:00")
        XCTAssertEqual(changes, 2, "the finished page of the first meeting, then the next meeting")

        sut.showNextMeeting()
        sut.close()
        scans[2]()
        XCTAssertNil(sut.screen, "a scan that ends after a close changes nothing")
        XCTAssertEqual(changes, 3)
    }

    func testTheSpellCheckerFindsOrdinaryEnglishWordsButNotAName() throws {
        guard NSSpellChecker.shared.availableLanguages.contains(where: { $0 == "en" || $0.hasPrefix("en_") }) else {
            throw XCTSkip("This Mac has no English spelling dictionary.")
        }
        let isOrdinary = OrdinaryWords.dictionaryCheck(language: { .default })

        XCTAssertEqual(isOrdinary("my key"), true)
        XCTAssertEqual(isOrdinary("My Key"), true, "lower-cased first")
        XCTAssertEqual(isOrdinary("convio"), false)
        XCTAssertEqual(isOrdinary("my convio"), false, "every word must be spelled right")
        XCTAssertNil(OrdinaryWords.dictionaryCheck(language: { .automatic })("my key"))

        let automaticEnglish = """
        # Meeting on 2026-10-23 at 09:00

        Duration: 00:01:00

        Transcript by Whisper large-v3-v20240930_turbo in English, chosen by Automatic.

        "Me" is the microphone of the Mac that recorded the meeting. It hears the person who recorded the meeting and anyone in the same room. "Them" is everyone else on the call.

        **[00:00:01] Them:** Then my key will send them.
        """
        let automaticCheck = OrdinaryWords.dictionaryCheck(language: { .automatic }, transcript: { automaticEnglish })
        XCTAssertEqual(automaticCheck("my key"), true)
        XCTAssertEqual(automaticCheck("convio"), false)
    }

    func testAutomaticEnglishMeetingSuppressesCheckMarkForOrdinaryTermInWordReview() throws {
        guard NSSpellChecker.shared.availableLanguages.contains(where: { $0 == "en" || $0.hasPrefix("en_") }) else {
            throw XCTSkip("This Mac has no English spelling dictionary.")
        }
        var term = myKey
        term.kind = "term"
        let meeting = try reviewedMeeting(at: localDate(2026, 10, 23, 9, 0), asking: [term])
        try meeting.write("""
        # \(meeting.title)

        Duration: 00:01:00

        Transcript by Whisper in English, chosen by Automatic.

        **[00:00:01] Them:** Then my key will send them.
        """, to: .transcript)

        let controller = WordReviewController(
            root: { [unowned self] in root },
            knownWords: KnownWordsFile(url: { [unowned self] in listURL }, lockURL: lockURL,
                                       now: { localDate(2026, 10, 28, 10, 0) }),
            scanReviews: WordReview.atOnce,
            isOrdinary: OrdinaryWords.dictionaryCheck(language: { .automatic }),
            requestUpdate: { [unowned self] in requested.append($0) },
            viewMeeting: { _ in })
        controller.show(meeting)
        guard case .question(let page)? = controller.screen?.page else {
            return XCTFail("Expected open question page")
        }
        XCTAssertTrue(page.isOrdinary)

        controller.save(rightWord: "Maikki", forQuestion: page.key)
        XCTAssertEqual(list?.hasSuffix("- my key → **Maikki** (provisional: ordinary words, so only the summary checks it; added 2026-10-28)\n"),
                       true, list ?? "no list")
    }
}
