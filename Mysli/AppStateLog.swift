import Cocoa

/// Writes what state the app and the Mac are in, so that one log file shows it when a user reports a
/// problem. Each kind of line comes once at launch and again only when it changes.
@MainActor
final class AppStateLog {
    typealias Schedule = @MainActor (_ delay: Double, _ work: @escaping @MainActor () -> Void) -> () -> Void

    struct Setup {
        enum Key: String { case notReadYet = "not read yet", saved, rejected, missing, unreadable }

        var tools: Set<MysliTool>
        var summaryTool: SummaryTool
        var polishTool: DictationPolishTool
        var meetingLanguage: MeetingLanguage
        var dictationLanguage: DictationLanguage
        var keys: [LLMProvider: Key]
        var speechModels: SpeechModelState
    }

    /// Long enough for the burst of notifications that one change of the displays or the audio input sends.
    static let settleTime = 2.0
    static let quitLine = "Mysli quit"

    private let log: Log
    private let setup: SettledLine
    private let displays: SettledLine
    private let audioInput: SettledLine
    private var lastPermissions: PermissionSnapshot?

    init(setup: @escaping @MainActor () -> Setup,
         schedule: @escaping Schedule = { DictationTimer.schedule($0, $1) },
         log: Log = .app) {
        self.log = log
        self.setup = SettledLine(schedule: schedule, log: log) { $0.write(setup().line) }
        displays = SettledLine(schedule: schedule, log: log) { $0.write(Self.displaysLine(NSScreen.screens)) }
        audioInput = SettledLine(schedule: schedule, log: log) { line in
            Task { line.write(await DefaultAudioInput.line()) }
        }
    }

    /// Runs until the app quits.
    func start() {
        observe(NSWorkspace.willSleepNotification, in: NSWorkspace.shared.notificationCenter) {
            $0.log.notice("The Mac goes to sleep")
        }
        observe(NSWorkspace.didWakeNotification, in: NSWorkspace.shared.notificationCenter) {
            $0.log.notice("The Mac woke up")
        }
        observe(NSApplication.didChangeScreenParametersNotification) { $0.displays.mayHaveChanged() }
        observe(UserDefaults.didChangeNotification) { $0.setupMayHaveChanged() }
        DefaultAudioInput.onChange { [weak self] in self?.audioInput.mayHaveChanged() }
        setup.mayHaveChanged()
        displays.mayHaveChanged()
        audioInput.mayHaveChanged()
    }

    /// For the parts of `Setup` that are not in the defaults.
    func setupMayHaveChanged() { setup.mayHaveChanged() }

    /// Call after the first complete read of the permissions. Until then `permissionsChanged` logs nothing.
    func permissionsAtLaunch(_ snapshot: PermissionSnapshot) {
        lastPermissions = snapshot
        log.notice("Permissions: \(Self.text(MysliPermission.allCases, in: snapshot), privacy: .public)")
    }

    func permissionsChanged(_ snapshot: PermissionSnapshot) {
        guard let last = lastPermissions else { return }
        let changed = MysliPermission.allCases.filter { last.status(for: $0) != snapshot.status(for: $0) }
        guard !changed.isEmpty else { return }
        lastPermissions = snapshot
        log.notice("Permission changed: \(Self.text(changed, in: snapshot), privacy: .public)")
    }

    func onboardingChose(_ tools: Set<MysliTool>) {
        log.notice("Onboarding chose the tools: \(Self.names(tools), privacy: .public)")
    }

    /// The last line of a run. The next launch looks for it.
    func quit() { log.notice("\(Self.quitLine, privacy: .public)") }

    /// Looks only at the process that wrote last. So with two copies at the same time, it can miss that
    /// one of them failed.
    @discardableResult
    func logPreviousRun(from reader: LogFileReader, processID: Int32 = ProcessInfo.processInfo.processIdentifier,
                        isRunning: @escaping @MainActor (Int32) -> Bool = AppStateLog.isThisApp) -> Task<Void, Never> {
        Task { [log] in
            let previous: LogFileReader.PreviousRun?
            do { previous = try await reader.previousRun(before: processID, quitLine: Self.quitLine) }
            catch { return log.error("Could not read the log of the previous run: \(ErrorTag(error))") }
            guard let previous, !previous.didQuit else { return }
            if isRunning(previous.processID) {
                log.notice("Another copy of the app is running: [\(previous.processID)]")
            } else {
                log.notice("The previous run [\(previous.processID)] has no quit line: a crash, a forced quit, a power loss, or an older version. Its last line is from \(previous.lastLine.formatted(.iso8601), privacy: .public)")
            }
        }
    }

    /// The bundle identifier, because after a restart of the Mac another app can have the process number.
    static func isThisApp(_ processID: Int32) -> Bool {
        guard let identifier = Bundle.main.bundleIdentifier else { return false }
        return NSRunningApplication(processIdentifier: processID)?.bundleIdentifier == identifier
    }

    private func observe(_ name: Notification.Name, in center: NotificationCenter = .default,
                         _ action: @escaping @MainActor (AppStateLog) -> Void) {
        _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                action(self)
            }
        }
    }

    private static func text(_ permissions: [MysliPermission], in snapshot: PermissionSnapshot) -> String {
        permissions.map { "\($0)=\(snapshot.status(for: $0))" }.joined(separator: ", ")
    }

    private static func displaysLine(_ screens: [NSScreen]) -> LogMessage {
        let sizes = screens.map { "\(Int($0.frame.width))x\(Int($0.frame.height)) at \($0.backingScaleFactor)x" }
        return "Displays: \(screens.count) (\(sizes.joined(separator: ", "), privacy: .public))"
    }

    fileprivate nonisolated static func names(_ tools: Set<MysliTool>) -> String {
        tools.isEmpty ? "none" : MysliTool.allCases.filter(tools.contains).map(\.rawValue).joined(separator: ", ")
    }
}

extension AppStateLog.Setup {
    var line: LogMessage {
        let keyStates = LLMProvider.allCases.map { "\($0.rawValue) key=\(keys[$0, default: .notReadYet].rawValue)" }
        return """
            Setup: tools=\(AppStateLog.names(tools), privacy: .public); summary tool=\(summaryTool.rawValue, privacy: .public); \
            dictation polish=\(polishTool.rawValue, privacy: .public); \
            meeting language=\(meetingLanguage.rawValue, privacy: .public); \
            dictation language=\(dictationLanguage.rawValue, privacy: .public); \
            \(keyStates.joined(separator: ", "), privacy: .public); speech models=\(speechModels.logName, privacy: .public)
            """
    }
}

extension AppStateLog.Setup.Key {
    @MainActor
    init(of provider: LLMProvider, in keys: APIKeys) {
        if !keys.hasLoaded {
            self = .notReadYet
        } else if keys.unreadable.contains(provider) {
            self = .unreadable
        } else {
            self = switch keys.keyState(for: provider) {
            case .saved: .saved
            case .rejected: .rejected
            case .missing: .missing
            }
        }
    }
}

private extension SpeechModelState {
    /// Without the text of a failure, which can hold a path.
    var logName: String {
        switch self {
        case .checking: "checking"
        case .notNeeded: "not needed"
        case .missing: "missing"
        case .downloading: "downloading"
        case .ready: "ready"
        case .failed: "failed"
        case .unsupported: "unsupported"
        }
    }
}

/// Logs a line after its value settles, and only when it differs from the last one.
@MainActor
private final class SettledLine {
    private let schedule: AppStateLog.Schedule
    private let log: Log
    private let onSettled: @MainActor (SettledLine) -> Void
    private var cancel: (() -> Void)?
    private var last: String?

    /// `onSettled` reads the value and calls `write`.
    init(schedule: @escaping AppStateLog.Schedule, log: Log, onSettled: @escaping @MainActor (SettledLine) -> Void) {
        self.schedule = schedule
        self.log = log
        self.onSettled = onSettled
    }

    func mayHaveChanged() {
        cancel?()
        cancel = schedule(AppStateLog.settleTime) { [weak self] in
            guard let self else { return }
            cancel = nil
            onSettled(self)
        }
    }

    func write(_ line: LogMessage) {
        guard line.text != last else { return }
        last = line.text
        log.notice(line)
    }
}

/// The microphone that macOS uses by default. It gives no name and no UID, because a name often holds
/// the name of a person.
private enum DefaultAudioInput {
    private static let queue = DispatchQueue(label: "io.github.christianvilen.mysli.default-audio-input", qos: .utility)

    static func onChange(_ action: @escaping @MainActor () -> Void) {
        CoreAudioInput.onDefaultInputChange(queue: queue) { Task { @MainActor in action() } }
    }

    /// Off the main actor, because CoreAudio can answer late after the Mac wakes.
    @concurrent
    static func line() async -> LogMessage {
        guard let format = CoreAudioInput.defaultInputFormat() else { return "Default audio input: none" }
        return "Default audio input: \(format.transport, privacy: .public), \(format.channels) channels, \(format.sampleRate) Hz"
    }
}
