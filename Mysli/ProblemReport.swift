import Foundation
import ScreenCaptureKit

enum ProblemReportEntryPoint: String, Sendable, PublicLogValue {
    case statusMenu = "status-menu"
    case settingsHelp = "settings-help"
    case recordingInterrupted = "recording-interrupted"
    case recordingStartFailed = "recording-start-failed"

    var description: String { rawValue }
}

/// The cause of a problem, safe to put in a problem report. An error without its own name here
/// becomes an `ErrorTag`: a type or a domain, and a number.
struct SafeProblemCode: Equatable, Sendable, CustomStringConvertible {
    static let audioClockOffset = SafeProblemCode("audioClockOffset")

    let description: String

    private init(_ description: String) {
        self.description = description
    }

    /// Never use `String(describing: error)` here: it includes associated values, such as a folder path.
    init(error: any Error) {
        let name: String? = switch error {
        case let error as MeetingCaptureError: error.rawValue
        case SCStreamError.userDeclined: MeetingCaptureError.screenRecordingDeclined.rawValue
        case MeetingLockError.held: "meetingLockHeld"
        case MeetingLockError.failed: "meetingLockFailed"
        case SCStreamError.userStopped: "streamUserStopped"
        case SCStreamError.systemStoppedStream: "streamSystemStopped"
        case SCStreamError.noDisplayList: "streamNoDisplayList"
        case SCStreamError.failedToStart: "streamFailedToStart"
        case SCStreamError.invalidParameter: "streamInvalidParameter"
        default: nil
        }
        self.init(name ?? ErrorTag(error).description)
    }
}

/// `reason` is for the screen and can hold an error description. `safeCode` is for a problem report.
struct RecordingInterruption: Equatable, Sendable {
    let reason: String
    let safeCode: SafeProblemCode
}

struct ReportedProblem: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case recordingInterrupted
        case recordingStartFailed

        var subjectLabel: String {
            switch self {
            case .recordingInterrupted: "Recording stopped"
            case .recordingStartFailed: "Recording did not start"
            }
        }
    }

    let kind: Kind
    let code: SafeProblemCode
    let date: Date
}

/// Leaves out the text of `SpeechModelState.failed`, which can hold a `localizedDescription`.
enum SpeechModelReportState: String, Equatable, Sendable {
    case checking
    case notNeeded = "not needed"
    case missing
    case downloading
    case ready
    case failed
    case unsupported

    init(_ state: SpeechModelState) {
        switch state {
        case .checking: self = .checking
        case .notNeeded: self = .notNeeded
        case .missing: self = .missing
        case .downloading: self = .downloading
        case .ready: self = .ready
        case .failed: self = .failed
        case .unsupported: self = .unsupported
        }
    }
}

enum APIKeyReportState: String, Equatable, Sendable {
    case saved
    case missing
    case unreadable
    case rejected

    @MainActor
    static func snapshot(from apiKeys: APIKeys) -> [LLMProvider: Self]? {
        guard apiKeys.hasLoaded else { return nil }
        var result: [LLMProvider: Self] = [:]
        for provider in LLMProvider.allCases {
            if apiKeys.unreadable.contains(provider) {
                result[provider] = .unreadable
            } else {
                switch apiKeys.keyState(for: provider) {
                case .saved: result[provider] = .saved
                case .missing: result[provider] = .missing
                case .rejected: result[provider] = .rejected
                }
            }
        }
        return result
    }
}

enum DictationMicrophoneReportState: String, Equatable, Sendable {
    case `default`
    case chosen
}

struct ShortcutProblem: Equatable, Sendable {
    let shortcutName: String
    let reason: String
}

extension ShortcutProblem {
    init(_ issue: HotkeyRegistrationIssue) {
        shortcutName = issue.shortcut.actionTitle
        reason = switch issue.failure {
        case .systemConflict: "systemConflict"
        case .systemLookupFailed(let status): "systemLookupFailed (\(status))"
        case .registrationFailed(let status): "registrationFailed (\(status))"
        case .releaseFailed(let status): "releaseFailed (\(status))"
        }
    }
}

enum ProblemReportLog: Equatable, Sendable {
    case loading
    case loaded([String])
    case unreadable
}

struct ProblemReport: Equatable, Sendable {
    static let supportAddress = "christian@getmysli.app"
    static let maxLogLines = 500
    static let logFilter = LogFilter(range: .last24Hours, rowLimit: maxLogLines)

    struct Context: Equatable, Sendable {
        var appName: String
        var appVersion: String?
        var appBuild: String?
        var macOSVersion: String
        var macModel: String?
        var timestamp: Date
        var timeZone: TimeZone
        var uptimeSeconds: TimeInterval
        var problem: ReportedProblem?
        var enabledTools: Set<MysliTool>
        var permissions: PermissionSnapshot?
        var shortcutProblems: [ShortcutProblem]
        var apiKeyStates: [LLMProvider: APIKeyReportState]?
        var summaryTool: SummaryTool
        var dictationPolishTool: DictationPolishTool?
        var dictationKeyMode: DictationKeyMode
        var dictationMicrophone: DictationMicrophoneReportState
        var meetingLanguage: MeetingLanguage
        var dictationLanguage: DictationLanguage
        var recorderPhase: RecorderPhase
        var meetingJobsBusy: Bool
        var displayCount: Int
        var speechModelsState: SpeechModelReportState
    }

    let answer: String
    let context: Context
    let log: ProblemReportLog

    var trimmedAnswer: String {
        answer.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var subject: String {
        let shortProblem = context.problem?.kind.subjectLabel ?? "Report"
        return "\(context.appName) problem: \(shortProblem) (\(context.appVersion ?? "unknown"))"
    }

    var summaryText: String {
        let lines = [
            "Summary:",
            "App: \(context.appName) \(context.appVersion ?? "unknown") (\(context.appBuild ?? "unknown"))",
            "macOS: \(context.macOSVersion)",
            "Mac: \(context.macModel ?? "unknown")",
            "Time: \(formatted(context.timestamp))",
            "Time since launch: \(formattedUptime)",
            "Problem: \(formattedProblem)",
            "Enabled tools: \(formattedTools)",
            "Permissions: \(formattedPermissions)",
            "Shortcut problems: \(formattedShortcutProblems)",
            "API keys: \(formattedAPIKeys)",
            "Summary tool: \(context.summaryTool.title)",
            "Dictation polish tool: \(context.dictationPolishTool?.title ?? "unknown")",
            "Dictation key: \(context.dictationKeyMode.description)",
            "Dictation microphone: \(context.dictationMicrophone.rawValue)",
            "Meeting language: \(formattedMeetingLanguage)",
            "Dictation language: \(formattedDictationLanguage)",
            "Recorder: \(formattedRecorder)",
            "Displays: \(context.displayCount)",
            "Speech models: \(context.speechModelsState.rawValue)",
        ]
        return lines.joined(separator: "\n")
    }

    var fullText: String {
        var sections: [String] = []
        if !trimmedAnswer.isEmpty {
            sections.append("What I was doing:\n\(trimmedAnswer)")
        }
        sections.append(summaryText)
        sections.append("Log (last 24 hours, up to \(Self.maxLogLines) lines):\n\(formattedLogBody)")
        return sections.joined(separator: "\n\n")
    }

    private func formatted(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = context.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return formatter.string(from: date)
    }

    private var formattedUptime: String {
        let totalSeconds = max(0, Int(context.uptimeSeconds))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 { return "\(hours)h \(minutes)m \(seconds)s" }
        if minutes > 0 { return "\(minutes)m \(seconds)s" }
        return "\(seconds)s"
    }

    private var formattedProblem: String {
        guard let problem = context.problem else { return "none" }
        return "\(problem.kind.subjectLabel) (\(problem.code)) at \(formatted(problem.date))"
    }

    private var formattedTools: String {
        let names = MysliTool.allCases.filter { context.enabledTools.contains($0) }.map(\.title)
        return names.isEmpty ? "none" : names.joined(separator: ", ")
    }

    private var formattedPermissions: String {
        guard let permissions = context.permissions else { return "unknown" }
        return MysliPermission.allCases.map { permission in
            let state: String = switch permissions.status(for: permission) {
            case .granted: "granted"
            case .someApps: "only some apps"
            case .missing: "missing"
            case .denied: "denied"
            case .notAsked: "not asked"
            }
            return "\(permission.title): \(state)"
        }.joined(separator: ", ")
    }

    private var formattedShortcutProblems: String {
        let problems = context.shortcutProblems
        return problems.isEmpty ? "none" : problems.map { "\($0.shortcutName): \($0.reason)" }.joined(separator: ", ")
    }

    private var formattedAPIKeys: String {
        guard let states = context.apiKeyStates else { return "unknown" }
        return LLMProvider.allCases.map { provider in
            let state = states[provider]?.rawValue ?? "unknown"
            return "\(provider.title): \(state)"
        }.joined(separator: ", ")
    }

    private var formattedMeetingLanguage: String {
        let language = context.meetingLanguage
        return switch language {
        case .automatic: "Automatic"
        case .locale: "\(language.displayName) (\(language.rawValue))"
        }
    }

    private var formattedDictationLanguage: String {
        let language = context.dictationLanguage
        return switch language {
        case .automatic: "Automatic"
        case .language(let code): "\(language.title) (\(code))"
        }
    }

    private var formattedRecorder: String {
        let phase: String = switch context.recorderPhase {
        case .idle: "idle"
        case .starting: "starting"
        case .recording: "recording"
        case .paused: "paused"
        }
        return "\(phase), meeting jobs busy: \(context.meetingJobsBusy ? "yes" : "no")"
    }

    private var formattedLogBody: String {
        switch log {
        case .loading: "Loading logs…"
        case .loaded(let lines): lines.isEmpty ? "(No log lines in the last 24 hours.)" : lines.joined(separator: "\n")
        case .unreadable: "(Could not read logs.)"
        }
    }

    static func loadLog(from reader: any LogReading, now: Date, launchDate: Date,
                        processID: Int32, calendar: Calendar = .current) async -> ProblemReportLog {
        do {
            let rows = try await reader.filteredRows(
                using: logFilter, now: now, launchDate: launchDate, processID: processID, calendar: calendar
            )
            return .loaded(rows.map(\.text))
        } catch {
            return .unreadable
        }
    }
}
