import Foundation

@MainActor
final class UpdateRelaunchGate {
    struct Activity {
        var recorder: RecorderPhase = .idle
        var dictation: DictationPresentation = .idle
        /// A cancelled dictation can still owe the clipboard restore of its paste.
        var pasteRestoreOwed = false
        var meetingNotesBusy = false
        var hasUnsavedTypedNotes = false
        var editorOpen = false

        var isIdle: Bool {
            guard recorder == .idle, !pasteRestoreOwed, !meetingNotesBusy,
                  !hasUnsavedTypedNotes, !editorOpen else { return false }
            switch dictation {
            case .startingMicrophone, .listening, .transcribing, .polishing, .stillWorking: return false
            case .disabled, .loading, .downloadingModel, .preparingModel, .idle, .pasted, .noSpeech, .microphoneSwitched, .unpolished,
                 .error, .keyRejected, .focusChanged:
                return true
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

    // Polls on a short timer until all active recording, dictation, clipboard restore,
    // note-editing, and processing work settles.
    private func scheduleCheck() {
        schedule(checkInterval) { [weak self] in self?.check() }
    }

    private func check() {
        guard let relaunch else { return }
        guard activity().isIdle else { return scheduleCheck() }
        self.relaunch = nil
        Log.updates.notice("Mysli is idle, so the waiting restart happens now")
        relaunch()
    }
}
