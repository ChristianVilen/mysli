import os
import XCTest
@testable import Mysli

final class ProblemReportTests: XCTestCase {
    private let problemDate = logDate("2026-12-22T09:45:02Z")

    private func sampleContext(problem: ReportedProblem? = nil) -> ProblemReport.Context {
        ProblemReport.Context(
            appName: "Mysli",
            appVersion: "1.5.1",
            appBuild: "42",
            macOSVersion: "Version 26.2 (Build 25C56)",
            macModel: "Mac16,1",
            timestamp: logDate("2026-12-22T09:47:41Z"),
            timeZone: TimeZone(secondsFromGMT: 2 * 3600)!,
            uptimeSeconds: 754,
            problem: problem,
            enabledTools: [.meetings, .dictation, .screenshots],
            permissions: PermissionSnapshot(
                accessibility: true,
                screenRecording: true,
                microphone: .granted,
                calendar: .notDetermined,
                notifications: .granted,
                inputMonitoring: true,
                filesAndFolders: .notDetermined
            ),
            shortcutProblems: [],
            apiKeyStates: [.anthropic: .saved, .google: .missing, .compatible: .missing],
            summaryTool: .automatic,
            dictationPolishTool: .claudeAPI,
            dictationKeyMode: .fn,
            microphone: .default,
            meetingLanguage: .default,
            dictationLanguage: .language("en"),
            recorderPhase: .idle,
            meetingJobsBusy: false,
            displayCount: 2,
            speechModelsState: .ready
        )
    }

    private func interruptedProblem(_ error: any Error = MeetingCaptureError.unsupportedAudioFormat) -> ReportedProblem {
        ReportedProblem(kind: .recordingInterrupted, code: SafeProblemCode(error: error), date: problemDate)
    }

    func testInterruptionReportNamesTheCauseAndItsTime() {
        let report = ProblemReport(answer: "", context: sampleContext(problem: interruptedProblem()), log: .loaded([]))

        XCTAssertTrue(report.fullText.contains(
            "Problem: Recording stopped (unsupportedAudioFormat) at 2026-12-22 11:45:02 +0200"), report.fullText)
    }

    func testFailedStartReportHoldsTheSafeCodeAndNoPrivateText() {
        let folder = MeetingFolder(url: URL(fileURLWithPath: "/Users/alice/mysli-meetings/Secret"))
        let failures: [(error: any Error, code: String)] = [
            (MeetingLockError.failed(folder, reason: "Permission denied for Alice's USB Mic"), "meetingLockFailed"),
            (NSError(domain: NSCocoaErrorDomain, code: 513, userInfo: [
                NSFilePathErrorKey: folder.url.path,
                NSLocalizedDescriptionKey: "Could not write Secret for Alice's USB Mic"
            ]), "NSCocoaErrorDomain (513)"),
        ]
        for (error, code) in failures {
            let problem = ReportedProblem(kind: .recordingStartFailed, code: SafeProblemCode(error: error), date: problemDate)
            let text = ProblemReport(answer: "", context: sampleContext(problem: problem), log: .loaded([])).fullText
            XCTAssertTrue(text.contains("Recording did not start (\(code))"), text)
            for secret in ["/Users/alice", "Secret", "Alice's USB Mic"] {
                XCTAssertFalse(text.contains(secret), "\(code) shows \(secret)")
            }
        }
    }

    func testReportOrderIsAnswerSummaryLogAndEmptyAnswerLeavesNoEmptySection() throws {
        let withAnswer = ProblemReport(
            answer: "Plugged in headphones during a call.",
            context: sampleContext(),
            log: .loaded(["2026-12-22 11:45:02.114 +0200 [412] notice app: Mysli launched"])
        ).fullText

        let answerRange = try XCTUnwrap(withAnswer.range(of: "Plugged in headphones during a call."))
        let summaryRange = try XCTUnwrap(withAnswer.range(of: "App: Mysli 1.5.1 (42)"))
        let logRange = try XCTUnwrap(withAnswer.range(of: "Mysli launched"))
        XCTAssertLessThan(answerRange.lowerBound, summaryRange.lowerBound)
        XCTAssertLessThan(summaryRange.lowerBound, logRange.lowerBound)

        let emptyAnswer = ProblemReport(
            answer: "   \n\t  ",
            context: sampleContext(),
            log: .loaded(["2026-12-22 11:45:02.114 +0200 [412] notice app: Mysli launched"])
        ).fullText
        XCTAssertTrue(emptyAnswer.hasPrefix("Summary:\n"), "Empty answer must not leave an empty section before Summary: \(emptyAnswer)")
    }

    func testAbsentFieldsSayUnknown() {
        func unknownCount(_ context: ProblemReport.Context) -> Int {
            ProblemReport(answer: "", context: context, log: .loaded([])).summaryText
                .components(separatedBy: "unknown").count - 1
        }
        var context = sampleContext()
        XCTAssertEqual(unknownCount(context), 0)

        context.appVersion = nil
        context.appBuild = nil
        context.macModel = nil
        context.permissions = nil
        context.apiKeyStates = nil
        context.dictationPolishTool = nil
        XCTAssertEqual(unknownCount(context), 6)
    }

    func testReportStatesAnUnreadableLog() {
        let report = ProblemReport(answer: "", context: sampleContext(), log: .unreadable)
        XCTAssertTrue(report.fullText.contains("Could not read logs"), report.fullText)
    }

    func testLogHoldsTheLast24HoursOfEveryLaunch() async {
        let now = logDate("2026-12-22T12:00:00Z")
        let log = await loadLog(.success([
            logRow("too old", at: now.addingTimeInterval(-25 * 3600)),
            logRow("earlier launch", at: now.addingTimeInterval(-23 * 3600), processID: 99),
            logRow("now", at: now),
        ]), now: now)
        XCTAssertEqual(messages(log), ["earlier launch", "now"])
    }

    func testLogDropsTheOldestLinesOver500() async {
        let now = logDate("2026-12-22T12:00:00Z")
        // Plain text rows, because it takes over 0.1 s to format and parse 501 real log lines.
        let log = await loadLog(.success((0..<501).map { LogRow(text: "\($0)", day: now.addingTimeInterval(Double($0) - 600)) }), now: now)
        XCTAssertEqual(log, .loaded((1..<501).map(String.init)))
    }

    func testAFailedLogReadIsUnreadable() async {
        let log = await loadLog(.failure(CocoaError(.fileReadNoPermission)), now: logDate("2026-12-22T12:00:00Z"))
        XCTAssertEqual(log, .unreadable)
    }

    private func logRow(_ message: String, at date: Date, processID: Int32 = 42) -> LogRow {
        let line = LogLine(date: date, processID: processID, level: .info, category: "app", message: message, timeZone: .gmt)
        return LogRow(text: line.formatted, day: date)
    }

    private func loadLog(_ rows: Result<[LogRow], any Error>, now: Date) async -> ProblemReportLog {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return await ProblemReport.loadLog(from: FixedLogReader(result: rows), now: now,
                                           launchDate: now.addingTimeInterval(-3600), processID: 42, calendar: calendar)
    }

    private func messages(_ log: ProblemReportLog) -> [String]? {
        guard case .loaded(let lines) = log else { return nil }
        return lines.compactMap { LogLine(parsing: $0)?.message }
    }

    func testMailtoURLDecodesBackToAddressSubjectAndBodyWithSpecialCharacters() throws {
        let answer = "Line 1 with & ? + # signs\nLine 2 with ä/ö and emoji 🎙️😀"
        let report = ProblemReport(answer: answer, context: sampleContext(problem: interruptedProblem()),
                                   log: .loaded(["log line"]))

        let url = try XCTUnwrap(ProblemReportMailer.mailtoURL(for: report))
        XCTAssertFalse(url.absoluteString.contains("+"), "Literal '+' in query breaks webmail decoding: \(url.absoluteString)")

        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "mailto")
        XCTAssertEqual(components.path, ProblemReport.supportAddress)
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["subject"], "Mysli problem: Recording stopped (1.5.1)")
        let body = try XCTUnwrap(items["body"])
        XCTAssertTrue(body.contains(answer), "Decoded body lost special characters:\n\(body)")
        XCTAssertTrue(body.contains(report.summaryText))
        XCTAssertTrue(body.hasSuffix("Please paste it below."))
    }

    func testLongAnswerKeepsMailtoURLUnderLimitWithoutCuttingACharacterInHalf() throws {
        let longAnswer = String(repeating: "äö😀👨‍👩‍👧‍👦 ", count: 120)
        let report = ProblemReport(answer: longAnswer, context: sampleContext(), log: .loaded([]))

        let body = try mailtoBody(for: report)

        let answerLine = try XCTUnwrap(body.components(separatedBy: "\n\n").first)
        XCTAssertTrue(answerLine.hasSuffix("…"))
        let keptPrefix = String(answerLine.dropLast())
        XCTAssertFalse(keptPrefix.isEmpty)
        XCTAssertTrue(longAnswer.hasPrefix(keptPrefix), "Truncated prefix broke a character boundary")
        XCTAssertTrue(body.hasSuffix("Please paste it below."))
    }

    func testALongSummaryIsCutBeforeTheAnswer() throws {
        let answer = "The shortcut for a screenshot does nothing."
        var context = sampleContext()
        context.shortcutProblems = (0..<60).map { ShortcutProblem(shortcutName: "Shortcut \($0)", reason: "systemConflict") }

        let body = try mailtoBody(for: ProblemReport(answer: answer, context: context, log: .loaded([])))

        XCTAssertTrue(body.hasPrefix("\(answer)\n\nSummary:\n"), body)
        XCTAssertTrue(body.contains("…"))
        XCTAssertTrue(body.hasSuffix("Please paste it below."))
    }

    /// Also checks the length limit of the URL.
    private func mailtoBody(for report: ProblemReport) throws -> String {
        let url = try XCTUnwrap(ProblemReportMailer.mailtoURL(for: report))
        XCTAssertLessThanOrEqual(url.absoluteString.count, ProblemReportMailer.maxMailtoURLLength)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        return try XCTUnwrap(components.queryItems?.first { $0.name == "body" }?.value)
    }

    @MainActor
    func testAppleMailGetsADraftWithTheReportAttached() {
        let mail = MailRecorder()
        let report = mailReport()

        XCTAssertEqual(mail.mailer(defaultApp: "com.apple.mail").email(report, onLateFailure: { _ in }), .openedAppleMail)

        XCTAssertEqual(mail.drafts, [AppleMailDraft(
            recipient: ProblemReport.supportAddress, subject: report.subject,
            body: ProblemReportMailer.appleMailBody(for: report),
            attachmentFilename: ProblemReportMailer.attachmentFilename, attachmentText: report.fullText)])
        XCTAssertTrue(mail.drafts.first?.body.contains("Stopped mid-call.") == true)
        XCTAssertEqual(mail.openedURLs, [])
        XCTAssertEqual(mail.copied, [])
    }

    @MainActor
    func testAnotherMailAppOrAppleMailThatCannotComposeGetsTheClipboardAndAMailtoDraft() {
        let report = mailReport()
        for (app, mailComposes) in [("com.microsoft.Outlook", true), ("com.apple.mail", false)] {
            let mail = MailRecorder()
            mail.mailComposes = mailComposes
            XCTAssertEqual(mail.mailer(defaultApp: app).email(report, onLateFailure: { _ in }), .openedMailtoWithClipboard, app)
            XCTAssertEqual(mail.copied, [report.fullText], app)
            XCTAssertEqual(mail.openedURLs, [ProblemReportMailer.mailtoURL(for: report)], app)
            XCTAssertEqual(mail.drafts.isEmpty, app != "com.apple.mail", app)
        }
    }

    @MainActor
    func testNoMailAppOrAFailedOpenCopiesTheReportAndGivesTheAddress() {
        let report = mailReport()
        for app in [nil, "com.google.Chrome"] {
            let mail = MailRecorder()
            mail.opens = false
            XCTAssertEqual(mail.mailer(defaultApp: app).email(report, onLateFailure: { _ in }),
                           .copiedFallback(address: ProblemReport.supportAddress))
            XCTAssertEqual(mail.copied, [report.fullText])
            XCTAssertEqual(mail.openedURLs.count, app == nil ? 0 : 1)
        }
    }

    @MainActor
    func testALateAppleMailFailureCopiesTheEmailedReportAndShowsTheAddress() async throws {
        let mail = MailRecorder()
        let logged = OSAllocatedUnfairLock<[String]>(initialState: [])
        let window = ProblemReportWindowController(
            reader: FixedLogReader(result: .success([])), launchDate: problemDate,
            mailer: mail.mailer(defaultApp: "com.apple.mail"), activation: .fake(), present: { _ in },
            log: Log(category: "app", output: LogOutput(unified: { line in logged.withLock { $0.append(line.message) } })))
        window.show(entryPoint: .statusMenu, context: sampleContext())
        defer { window.close() }
        await waitUntil { window.emailButton.isEnabled }
        window.emailButton.sendAction(window.emailButton.action, to: window.emailButton.target)
        let emailed = try XCTUnwrap(mail.drafts.first?.attachmentText)
        window.answerTextView.insertText("Typed later", replacementRange: NSRange(location: 0, length: 0))

        mail.failLater?()

        XCTAssertEqual(mail.copied, [emailed])
        XCTAssertTrue(window.feedbackLabel.stringValue.contains(ProblemReport.supportAddress), window.feedbackLabel.stringValue)
        XCTAssertEqual(logged.withLock { $0.last }, "Problem report handed to mail: entry=status-menu, path=fallbackCopy")
    }

    private func mailReport() -> ProblemReport {
        ProblemReport(answer: "Stopped mid-call.", context: sampleContext(problem: interruptedProblem()),
                      log: .loaded(["2026-12-22 11:45:02.114 +0200 [412] error meeting: interrupted"]))
    }

    /// Writes light and dark pictures of the Report a Problem window when MYSLI_REPORT_PROBLEM_SNAPSHOTS names a folder:
    ///
    ///     just snapshots report-problem /tmp/report-problem-snapshots
    @MainActor
    func testWritesReportProblemPictures() throws {
        let folder = try pictureFolder(
            "MYSLI_REPORT_PROBLEM_SNAPSHOTS",
            skipMessage: "Set MYSLI_REPORT_PROBLEM_SNAPSHOTS to render the Report a Problem window"
        )
        let controller = ProblemReportWindowController(
            reader: FixedLogReader(result: .success([])),
            launchDate: Date(timeIntervalSince1970: 1_790_000_000),
            mailer: .inert,
            activation: .fake(),
            present: { _ in }
        )
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        let sampleLogs = [
            "2026-12-22 11:44:10.005 +0200 [412] notice app: Mysli launched: version 1.5.1, macOS Version 26.2 (Build 25C56)",
            "2026-12-22 11:45:02.114 +0200 [412] notice meeting: Meeting recording started: language=en-US, live=apple",
            "2026-12-22 11:45:02.280 +0200 [412] notice meeting: First microphone buffer starts 0.042 s after the clock origin (48000.0 Hz, 4 ch, Float32, non-interleaved)",
            "2026-12-22 11:45:02.281 +0200 [412] error meeting: The recording was interrupted: could not process a microphone buffer, MeetingCaptureError (2)",
        ]

        controller.applyPreviewState(
            answer: "Plugged in my USB audio interface right after starting a call, and recording stopped a few seconds later.",
            context: sampleContext(problem: interruptedProblem()),
            log: .loaded(sampleLogs)
        )
        window.setContentSize(NSSize(width: 680, height: 660))
        content.layoutSubtreeIfNeeded()
        try writePictures(of: content, named: "01-populated", in: folder)

        controller.applyPreviewState(
            answer: "Plugged in my USB audio interface right after starting a call.",
            context: sampleContext(problem: interruptedProblem()),
            log: .loaded(sampleLogs),
            feedback: "The full report is on your clipboard. Paste it into the email draft."
        )
        content.layoutSubtreeIfNeeded()
        try writePictures(of: content, named: "02-clipboard-feedback", in: folder)

        controller.applyPreviewState(
            answer: "",
            context: sampleContext(problem: nil),
            log: .unreadable,
            feedback: "Could not open a mail app. The report is on your clipboard. Send it to \(ProblemReport.supportAddress)."
        )
        window.setContentSize(NSSize(width: 540, height: 440))
        content.layoutSubtreeIfNeeded()
        try writePictures(of: content, named: "03-fallback-compact", in: folder)
    }
}

private struct FixedLogReader: LogReading {
    let result: Result<[LogRow], any Error>

    func rows(in interval: DateInterval?) async throws -> [LogRow] {
        try result.get()
    }
}

@MainActor
private final class MailRecorder {
    var mailComposes = true
    var opens = true
    private(set) var drafts: [AppleMailDraft] = []
    private(set) var openedURLs: [URL] = []
    private(set) var copied: [String] = []
    private(set) var failLater: (@MainActor () -> Void)?

    func mailer(defaultApp: String?) -> ProblemReportMailer {
        ProblemReportMailer(
            defaultMailAppBundleID: { defaultApp },
            composeAppleMail: { [self] draft, onLateFailure in
                drafts.append(draft)
                failLater = onLateFailure
                return mailComposes
            },
            openURL: { [self] in openedURLs.append($0); return opens },
            copyToClipboard: { [self] in copied.append($0) }
        )
    }
}
