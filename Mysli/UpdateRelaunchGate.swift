import Foundation

/// When the user chooses to install an update now, Sparkle asks before it restarts Mysli.
/// Mysli restarts only when it is idle: no recording, no dictation, and no meeting processing.
@MainActor
final class UpdateRelaunchGate {
    struct Activity {
        var recorder: RecorderPhase = .idle
        var dictation: DictationPresentation = .idle
        /// A cancelled dictation can still owe the clipboard restore of its paste.
        var pasteRestoreOwed = false
        var processingMeetings = false

        var isIdle: Bool {
            guard recorder == .idle, !pasteRestoreOwed, !processingMeetings else { return false }
            switch dictation {
            case .listening, .transcribing, .polishing: return false
            case .disabled, .loading, .idle, .noSpeech, .unpolished, .error: return true
            }
        }
    }

    private let activity: () -> Activity
    private let schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private let checkInterval: TimeInterval
    private var relaunch: (() -> Void)?

    init(activity: @escaping () -> Activity,
         schedule: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void = { _ = DictationTimer.schedule($0, $1) },
         checkInterval: TimeInterval = 1) {
        self.activity = activity
        self.schedule = schedule
        self.checkInterval = checkInterval
    }

    /// True when Mysli is busy. It then calls `relaunch` once, as soon as it is idle.
    func shouldPostpone(relaunch: @escaping () -> Void) -> Bool {
        guard !activity().isIdle else { return false }
        let checking = self.relaunch != nil
        self.relaunch = relaunch
        if !checking { scheduleCheck() }
        return true
    }

    // A timer and not change callbacks: the end of meeting processing and the end of a clipboard
    // restore send no signal, and a Stop ends the recording a moment before it queues the processing.
    private func scheduleCheck() {
        schedule(checkInterval) { [weak self] in self?.check() }
    }

    private func check() {
        guard let relaunch else { return }
        guard activity().isIdle else { return scheduleCheck() }
        self.relaunch = nil
        Log.updates.notice("Mysli is idle, so the update restarts it now")
        relaunch()
    }
}
