import AppKit

/// Why a meeting stayed where it is.
enum MeetingTrashError: Error, Equatable {
    /// It records, is paused, or a job for it waits or runs.
    case busy
    case unsavedNotes
    /// Another writer holds the folder or its notes, for example another Mysli.
    case locked
    /// The path is not a meeting in the meetings folder, for example a link to another place.
    case notInMeetingsFolder
    /// macOS did not move it, for example because the volume has no Trash.
    case notMoved

    static let problemTitle = "The meeting was not moved to the Trash"

    /// What happened and what to do, for the user.
    var problemDetail: String {
        let appName = Bundle.main.appName
        switch self {
        case .busy:
            return "\(appName) is recording or processing this meeting. Wait until it is done, then try again."
        case .unsavedNotes:
            return "Your notes for this meeting are not saved. Open Notes to see the reason, then try again."
        case .locked:
            return "The folder of this meeting is in use, for example by another \(appName). Close the meeting there, then try again."
        case .notInMeetingsFolder:
            return "The folder of this meeting is not in the meetings folder. You can delete it in Finder."
        case .notMoved:
            return "\(appName) could not move the folder of this meeting, so the meeting is still there. You can delete it in Finder."
        }
    }
}

/// Moves a meeting folder to the Trash. `MeetingNotesController` decides when, because it owns the jobs
/// and the notes sessions.
enum MeetingTrash {
    typealias Mover = (URL) throws -> Void

    static func trashItem(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    /// Moves only a meeting that the list of `root` has now. A folder that is already gone is no error.
    /// `holdsNotesLock`: a notes session of this Mysli has the notes lock, so it is not taken here.
    static func move(_ meeting: MeetingFolder, in root: URL, holdsNotesLock: Bool,
                     trashItem: Mover) throws(MeetingTrashError) {
        guard meeting.isDirectly(in: root) else { throw .notInMeetingsFolder }
        guard !isGone(meeting.url) else { return }
        guard MeetingFolder.all(in: root).contains(where: { $0.0 == meeting }) else { throw .notInMeetingsFolder }
        var locks: [FileLock] = []
        defer { locks.forEach { $0.release() } }
        do {
            locks.append(try meeting.lock())
            if !holdsNotesLock { locks.append(try MeetingTypedNotesFile.lock(in: meeting)) }
            try trashItem(meeting.url)
        } catch MeetingLockError.held, FileLockError.held {
            throw .locked
        } catch {
            Log.meeting.error("Could not move a meeting to the Trash: \(ErrorTag(error))")
            throw .notMoved
        }
        Log.meeting.notice("Moved a meeting to the Trash")
    }

    /// `lstat`, because a link whose target is gone is still there.
    private static func isGone(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) != 0 && errno == ENOENT
    }
}

/// The question before a meeting goes to the Trash.
@MainActor
enum MeetingTrashAlert {
    /// Calls `answered` with true when the user chooses Move to Trash.
    typealias Ask = @MainActor (NSWindow, _ title: String, _ answered: @escaping @MainActor (Bool) -> Void) -> Void

    static let menuItemTitle = "Move to Trash…"

    static func make(title: String) -> NSAlert {
        make(question: "Move “\(title)” to the Trash?",
             detail: "The recording, the transcript, the summary, and your notes go to the Trash. You can put them back from there.")
    }

    static func make(question: String, detail: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = question
        alert.informativeText = detail
        // The first button gets Return, unless it has another key. So Return does nothing here.
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
        return alert
    }

    static func show(on window: NSWindow, title: String, answered: @escaping @MainActor (Bool) -> Void) {
        show(make(title: title), on: window, answered: answered)
    }

    static func show(_ alert: NSAlert, on window: NSWindow, answered: @escaping @MainActor (Bool) -> Void) {
        alert.beginSheetModal(for: window) { answered($0 == .alertSecondButtonReturn) }
    }
}
