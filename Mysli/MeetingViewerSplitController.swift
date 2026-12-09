import AppKit

/// The content of the meeting viewer: the list of meetings in a sidebar, beside one meeting.
@MainActor
final class MeetingViewerSplitController: NSSplitViewController {
    static let noMeetingsMessage = "There are no meetings yet. To record one, choose\nStart Recording Meeting in the Mysli menu."

    let sidebar: MeetingViewerSidebarController
    let detail: MeetingViewerDetailController
    private let services: MeetingViewerServices
    private var listTask: Task<Void, Never>?

    init(services: MeetingViewerServices, now: @escaping () -> Date = Date.init) {
        self.services = services
        sidebar = MeetingViewerSidebarController(now: now)
        detail = MeetingViewerDetailController(services: services)
        super.init(nibName: nil, bundle: nil)
        // No autosave name: the width and the collapsed state stay in memory, because a saved
        // split view writes a preference.
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        let list = NSSplitViewItem(sidebarWithViewController: sidebar)
        list.canCollapse = true
        list.minimumThickness = 180
        list.maximumThickness = 400
        let meeting = NSSplitViewItem(viewController: detail)
        meeting.minimumThickness = 480
        addSplitViewItem(list)
        addSplitViewItem(meeting)
        sidebar.onSelect = { [weak self] in self?.showSelected($0) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Shows `meeting` and selects its row. The filter is cleared, so that the row shows.
    @discardableResult
    func show(_ meeting: MeetingFolder, pane: MeetingViewerPane) -> Task<Void, Never>? {
        let task = detail.show(meeting, pane: pane)
        sidebar.filter(by: "")
        selectShownMeeting()
        reloadList()
        return task
    }

    /// Reads the list and the shown meeting again. While no meeting shows, the newest one shows
    /// when the list comes. The task ends when both are on screen.
    @discardableResult
    func reload() -> Task<Void, Never> {
        detail.reload()
        let list = reloadList()
        return Task { [weak self] in
            await list.value
            await self?.detail.loadTask?.value
        }
    }

    /// The window closed. A list that is still being read is dropped, so nothing shows a meeting
    /// in a closed window.
    func leave() {
        listTask?.cancel()
        listTask = nil
        detail.leave()
        sidebar.filter(by: "")
        selectShownMeeting()
    }

    @discardableResult
    private func reloadList() -> Task<Void, Never> {
        listTask?.cancel()
        let root = services.meetingsFolder()
        let recording = services.recordingMeeting()
        let task = Task { [weak self] in
            let rows = await MeetingLibrary.read(from: root, recording: recording, calendar: .current)
            // The cancel and this check both run on the main actor, so only the latest list gets here.
            guard let self, !Task.isCancelled else { return }
            apply(rows)
        }
        listTask = task
        return task
    }

    private func apply(_ rows: [MeetingLibraryRow]) {
        if detail.meeting == nil {
            if let newest = rows.first {
                detail.show(newest.meeting, pane: detail.pane)
                sidebar.filter(by: "")
            } else {
                detail.showNothing(message: Self.noMeetingsMessage)
            }
        }
        sidebar.show(rows: rows, selected: detail.meeting)
    }

    /// Selects the row of the meeting that the detail shows, in the list that the sidebar has now.
    /// The next list selects it again when the row is not there yet.
    private func selectShownMeeting() {
        sidebar.show(rows: sidebar.rows, selected: detail.meeting)
    }

    /// A click or an arrow key keeps the pane that the detail shows.
    private func showSelected(_ meeting: MeetingFolder) {
        detail.show(meeting, pane: detail.pane)
    }
}
