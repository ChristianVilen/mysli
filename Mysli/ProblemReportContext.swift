import Cocoa
import Darwin

extension ProblemReport.Context {
    /// Reads only state that Mysli already has, so it never reads the Keychain and never shows a prompt.
    /// `permissions` is nil until Mysli handles permissions.
    @MainActor
    static func current(launchDate: Date, settings: Settings, apiKeys: APIKeys, permissions: PermissionSnapshot?,
                        shortcutIssues: [HotkeyRegistrationIssue], recorder: MeetingRecorder,
                        meetingJobsBusy: Bool, speechModels: SpeechModelState) -> Self {
        let now = Date()
        // Without a stored choice, the tool depends on a saved key. Before the keys load, Mysli would name
        // Claude Code also when it is the Claude API.
        let knowsPolishTool = settings.dictationPolishTool != nil || apiKeys.hasLoaded
        return Self(
            appName: Bundle.main.appName,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            macModel: hardwareModel(),
            timestamp: now,
            timeZone: .current,
            uptimeSeconds: now.timeIntervalSince(launchDate),
            problem: recorder.lastProblem,
            enabledTools: settings.enabledTools,
            permissions: permissions,
            shortcutProblems: shortcutIssues.map(ShortcutProblem.init),
            apiKeyStates: APIKeyReportState.snapshot(from: apiKeys),
            summaryTool: settings.summaryTool,
            dictationPolishTool: knowsPolishTool ? settings.dictationPolishToolInEffect(keys: apiKeys) : nil,
            dictationKeyMode: settings.dictationKeyMode,
            dictationMicrophone: settings.dictationMicrophone == nil ? .default : .chosen,
            meetingLanguage: settings.meetingLanguage,
            dictationLanguage: settings.dictationLanguage,
            recorderPhase: recorder.phase,
            meetingJobsBusy: meetingJobsBusy,
            displayCount: NSScreen.screens.count,
            speechModelsState: SpeechModelReportState(speechModels)
        )
    }

    private static func hardwareModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}
