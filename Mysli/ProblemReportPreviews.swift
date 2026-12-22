import Foundation

/// Sample data and inert services for the Xcode preview and the `--uitesting` preview app.
extension ProblemReport.Context {
    static func sample() -> Self {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        return Self(
            appName: "Mysli",
            appVersion: "1.5.1",
            appBuild: "42",
            macOSVersion: "Version 26.2 (Build 25C56)",
            macModel: "Mac16,1",
            timestamp: date,
            timeZone: .gmt,
            uptimeSeconds: 754,
            problem: ReportedProblem(kind: .recordingInterrupted,
                                     code: SafeProblemCode(error: MeetingCaptureError.unsupportedAudioFormat),
                                     date: date.addingTimeInterval(-60)),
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
            apiKeyStates: [.anthropic: .saved, .google: .missing],
            summaryTool: .automatic,
            dictationPolishTool: .claudeAPI,
            dictationKeyMode: .fn,
            dictationMicrophone: .default,
            meetingLanguage: .default,
            dictationLanguage: .language("en"),
            recorderPhase: .idle,
            meetingJobsBusy: false,
            displayCount: 2,
            speechModelsState: .ready
        )
    }
}

extension ProblemReportMailer {
    static var inert: Self {
        Self(defaultMailAppBundleID: { nil }, composeAppleMail: { _, _ in false }, openURL: { _ in false },
             copyToClipboard: { _ in })
    }
}

struct EmptyProblemReportLog: LogReading {
    func rows(in interval: DateInterval?) async throws -> [LogRow] { [] }
}

#if DEBUG
import SwiftUI

#Preview("Report a Problem", traits: .fixedLayout(width: 680, height: 660)) {
    ProblemReportWindowController.preview()
}

private extension ProblemReportWindowController {
    static func preview() -> NSViewController {
        let context = ProblemReport.Context.sample()
        let controller = ProblemReportWindowController(
            reader: EmptyProblemReportLog(),
            launchDate: context.timestamp,
            mailer: .inert,
            activation: OrdinaryWindowActivation(setPolicy: { _ in }, activateApp: {}, nextTurn: { _ in }),
            present: { _ in }
        )
        controller.applyPreviewState(
            answer: "Plugged in my USB audio interface right after starting a call.",
            context: context,
            log: .loaded([
                "2026-12-22 11:45:02.114 +0200 [412] notice meeting: Meeting recording started: language=en-US, live=apple",
                "2026-12-22 11:45:02.280 +0200 [412] notice meeting: First microphone buffer starts 0.042 s after the clock origin (48000.0 Hz, 4 ch, Float32, non-interleaved)",
                "2026-12-22 11:45:02.281 +0200 [412] error meeting: The recording was interrupted: could not process a microphone buffer, MeetingCaptureError (2)",
            ])
        )
        return AppKitPreview.host(contentOf: controller.window!, retaining: controller)
    }
}
#endif
