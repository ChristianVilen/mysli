import AppKit

enum MeetingPanelCopy {
    struct Button: Equatable {
        /// Nil for a button that shows only its symbol.
        let title: String?
        /// For VoiceOver.
        let label: String
        let tooltip: String
    }

    /// Nil while recording: the mark and the time say it.
    static func word(for status: MeetingControls.Status) -> String? {
        switch status {
        case .starting: return "Starting…"
        case .recording: return nil
        case .paused: return "Paused"
        case .saved: return "Recording saved"
        case .interrupted: return "Recording stopped"
        }
    }

    static func timeLabel(_ recorded: TimeInterval) -> String {
        "Recorded time \(RecordedTime.format(recorded))"
    }

    static func note(for status: MeetingControls.Status, hasUnsavedNotes: Bool = false) -> String? {
        let app = Bundle.main.appName
        switch status {
        case .saved:
            return hasUnsavedNotes ? unsavedNotes
                : "\(app) is making the transcript and notes. You get a notification when they are ready."
        case .interrupted(let reason):
            return "\(reason) \(hasUnsavedNotes ? unsavedNotes : "\(app) makes notes from what it recorded.")"
        case .starting, .recording, .paused:
            return nil
        }
    }

    static func noSound(from microphone: String?) -> String {
        "No sound from \(microphone ?? "the microphone")"
    }

    static let closedLid = "The lid of your Mac is closed"
    static let ignoreMicrophoneWarning = "Ignore for This Meeting"

    static func microphoneWarning(_ warning: MicrophoneWarning) -> String {
        let title = noSound(from: warning.microphone)
        return warning.isLidClosed ? "\(title). \(closedLid)." : title
    }

    static func microphoneMark(_ warning: MicrophoneWarning) -> Button {
        let cause = microphoneWarning(warning)
        return Button(title: nil, label: cause, tooltip: cause)
    }

    private static var unsavedNotes: String {
        "Your notes are not saved, so \(Bundle.main.appName) waits with the transcript. Open the notes to save them."
    }

    static func interruptedNotification(_ reason: String) -> String {
        "\(reason) \(Bundle.main.appName) makes notes from what it recorded. To record the rest, click Record the Rest in the meeting controls."
    }

    static let recordRestButton = Button(title: "Record the Rest", label: "Record the rest of the meeting",
                                         tooltip: "Start a new recording with the same title")
    static let openNotesButton = Button(title: "Open Notes", label: "Open the notes that are not saved",
                                        tooltip: "Open the notes that are not saved")

    /// Paused shows Resume in text, so the state does not rest on the symbol alone.
    static func pauseButton(isPaused: Bool) -> Button {
        isPaused
            ? Button(title: "Resume", label: "Resume recording", tooltip: "Resume recording")
            : Button(title: nil, label: "Pause recording", tooltip: "Pause recording. Nothing is recorded until you resume.")
    }

    static let stopButton = Button(title: nil, label: "Stop recording", tooltip: "Stop recording and make notes")
    static let closeButton = Button(title: nil, label: "Close", tooltip: "Close")
    static let notesButton = Button(title: nil, label: "Write meeting notes", tooltip: "Write meeting notes")
    static let reportProblemButton = Button(title: "Report Problem…", label: "Report Problem",
                                            tooltip: "Open a problem report with recent logs")

    static func transcriptButton(isOpen: Bool) -> Button {
        let label = isOpen ? "Hide live transcript" : "Show live transcript"
        return Button(title: nil, label: label, tooltip: label)
    }

    static let hideTranscriptButton = Button(title: "Hide", label: "Hide live transcript", tooltip: "Hide live transcript")

    static let hidePanelButton = Button(
        title: nil, label: "Hide panel",
        tooltip: "Recording continues. Choose Show Meeting Controls in the \(Bundle.main.appName) menu to bring the panel back.")

    static let transcriptTitle = "Live transcript"
    static let draftNote = "Draft"
    static let draftTooltip = "Rough text while you record. \(Bundle.main.appName) writes the full transcript after you stop."
    static let transcriptLabel = "Live transcript draft"
    static let heightGripTooltip = "Drag to change the height"
    static let translateOffTitle = "Translate"
    static let translateLabel = "Live translation"
    static let translateTooltip = "Translate remote speech on this Mac while recording. Never saved to disk."

    static func translateTargetTitle(_ languageName: String) -> String {
        "→ \(languageName)"
    }

    static func translation(_ text: String) -> String {
        "→ \(text)"
    }

    static func translationNotice(for status: LiveTranslationStatus) -> String? {
        switch status {
        case .off, .ready:
            return nil
        case .missingPack(let language):
            return "\(language) translation is not downloaded. Install it in System Settings → General → Language & Region → Translation Languages."
        case .unsupported(let language):
            return "On-device translation from \(language) is not available for this target language."
        case .failed:
            return "On-device translation stopped for a line. Recording and the live transcript are not affected."
        }
    }

    /// Nil while text can come.
    static func message(for status: LiveTranscript.Status) -> (title: String, body: String)? {
        switch status {
        case .preparing:
            return ("Preparing live transcript", "Recording has started and is not affected.")
        case .live:
            return nil
        case .unavailable(let reason):
            return ("No live transcript for this meeting",
                    "\(reason) \(Bundle.main.appName) still records both sides and writes the full transcript after you stop.")
        case .failed(let reason):
            return ("Live transcript stopped",
                    "\(reason) Recording continues, and \(Bundle.main.appName) writes the full transcript after you stop.")
        }
    }

    static func behindChip(_ behind: TimeInterval?) -> String? {
        behind.map { "\(Int($0.rounded())) s behind" }
    }

    static func speech(_ text: String, isFinal: Bool) -> String {
        isFinal ? text : "\(text)…"
    }

    static func pauseRow(at recorded: TimeInterval, duration: TimeInterval?) -> String {
        let at = "Paused at \(RecordedTime.format(recorded))"
        return duration.map { "\(at) for \(RecordedTime.format($0))" } ?? at
    }

    static func returnToLive(newRows: Int) -> String {
        newRows > 0 ? "Return to live · \(newRows) new" : "Return to live"
    }

    /// Only a change of kind is announced, so a time tick or a transcript row never is. Nil
    /// stands for a hidden panel: hiding it and showing it again change nothing, but the end of
    /// a recording is announced even when the panel was hidden.
    static func announcement(from old: MeetingControls.Status?, to new: MeetingControls.Status?,
                             hasUnsavedNotes: Bool = false)
        -> (text: String, priority: NSAccessibilityPriorityLevel)? {
        switch (old, new) {
        case (.starting?, .recording?): return ("Recording started.", .medium)
        case (.recording?, .paused?): return ("Recording paused. Nothing is recorded until you resume.", .medium)
        case (.paused?, .recording?): return ("Recording resumed.", .medium)
        case (.saved?, .saved?), (.interrupted?, .interrupted?): return nil
        case (_, .saved?):
            return hasUnsavedNotes
                ? ("Recording saved. \(unsavedNotes)", .high)
                : ("Recording saved. \(Bundle.main.appName) is making the notes.", .medium)
        case (_, .interrupted(let reason)?): return ("Recording stopped. \(reason)", .high)
        default: return nil
        }
    }
}
