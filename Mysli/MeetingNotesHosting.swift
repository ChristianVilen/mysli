import AppKit

/// The one place in the floating panel where a notes editor goes.
@MainActor
protocol MeetingNotesSlot: AnyObject {
    func attachNotes(_ view: MeetingTypedNotesView)
    func detachNotes()
    /// The user closed the notes in the panel. The owner detaches them.
    var onCloseNotes: (() -> Void)? { get set }
}

/// Decides where each notes editor is: in the panel while its meeting records, and in the meeting
/// viewer otherwise. Each meeting keeps one view, so a move keeps the draft, the cursor, and undo.
/// A new recording takes the panel, so the notes of the meeting before leave it, and no window
/// opens for them: only a user action opens the viewer.
@MainActor
final class MeetingNotesHosting {
    private let panel: MeetingNotesSlot
    private let recorder: MeetingRecorder
    private let notes: MeetingNotesController
    private let showInViewer: (MeetingFolder) -> Void
    /// Also holds a closed editor whose draft is not saved, so the next open shows that draft.
    private var views: [MeetingFolder: MeetingTypedNotesView] = [:]
    private var panelMeeting: MeetingFolder?
    private var viewerMeeting: MeetingFolder?

    /// The panel let go of the notes of a meeting, so the viewer can take them now.
    var onPanelReleasedNotes: (() -> Void)?

    /// `showInViewer` shows the meeting in the viewer with its Notes pane.
    init(panel: MeetingNotesSlot, recorder: MeetingRecorder, notes: MeetingNotesController,
         showInViewer: @escaping (MeetingFolder) -> Void) {
        self.panel = panel
        self.recorder = recorder
        self.notes = notes
        self.showInViewer = showInViewer
        panel.onCloseNotes = { [weak self] in self?.closePanelNotes() }
        notes.onMovedToTrash = { [weak self] in self?.forget($0) }
    }

    /// Only call from a user action. Throws only for the meeting that records now: the viewer
    /// shows the error of any other meeting in its Notes pane.
    func open(_ meeting: MeetingFolder) throws {
        if meeting == recorder.activeMeeting {
            let view = try views[meeting] ?? makeView(for: meeting)
            views[meeting] = view
            panelMeeting = meeting
            panel.attachNotes(view)
            return
        }
        if panelMeeting == meeting {
            panelMeeting = nil
            panel.detachNotes()
        }
        showInViewer(meeting)
    }

    /// The notes editor for the viewer, or nil while the notes are in the panel.
    func notesView(for meeting: MeetingFolder) throws -> MeetingTypedNotesView? {
        guard meeting != panelMeeting, meeting != recorder.activeMeeting else { return nil }
        let view = try views[meeting] ?? makeView(for: meeting)
        views[meeting] = view
        viewerMeeting = meeting
        return view
    }

    /// The viewer no longer shows `meeting`.
    func viewerLeft(_ meeting: MeetingFolder) {
        guard viewerMeeting == meeting else { return }
        viewerMeeting = nil
        release(meeting)
    }

    /// Call on every change of the recorder's phase.
    func activeMeetingChanged() {
        guard let shown = panelMeeting, let active = recorder.activeMeeting, active != shown else { return }
        closePanelNotes()
    }

    private func makeView(for meeting: MeetingFolder) throws -> MeetingTypedNotesView {
        MeetingTypedNotesView(session: try notes.typedNotes(for: meeting),
                              requestUpdate: { [weak notes] in notes?.updateSummary(meeting) })
    }

    private func closePanelNotes() {
        guard let meeting = panelMeeting else { return }
        panelMeeting = nil
        panel.detachNotes()
        release(meeting)
        onPanelReleasedNotes?()
    }

    /// The session of the view is closed, so a meeting that the user puts back needs a new view.
    private func forget(_ meeting: MeetingFolder) {
        views[meeting] = nil
        if viewerMeeting == meeting { viewerMeeting = nil }
        guard panelMeeting == meeting else { return }
        panelMeeting = nil
        panel.detachNotes()
    }

    private func release(_ meeting: MeetingFolder) {
        if notes.closeTypedNotes(for: meeting) { views.removeValue(forKey: meeting) }
    }
}
