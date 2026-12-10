import AppKit

/// The content of the meeting viewer: the list of meetings in a sidebar, beside one meeting.
@MainActor
final class MeetingViewerSplitController: NSSplitViewController {
    static let noMeetingsMessage = "There are no meetings yet. To record one, choose\nStart Recording Meeting in the Mysli menu."

    let sidebar: MeetingViewerSidebarController
    let detail: MeetingViewerDetailController
    /// The background read that builds the in-memory search cache for the current meetings folder.
    private(set) var searchCacheTask: Task<Void, Never>?
    private let services: MeetingViewerServices
    private var listTask: Task<Void, Never>?
    private var searchCacheRoot: URL?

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
    /// in a closed window, and the in-memory search cache is released.
    func leave() {
        listTask?.cancel()
        listTask = nil
        searchCacheTask?.cancel()
        searchCacheTask = nil
        searchCacheRoot = nil
        sidebar.updateSearchCache(nil)
        detail.leave()
        sidebar.filter(by: "")
        selectShownMeeting()
    }

    @discardableResult
    private func reloadList() -> Task<Void, Never> {
        listTask?.cancel()
        let root = services.meetingsFolder()
        let recording = services.recordingMeeting()
        if searchCacheRoot != root {
            searchCacheTask?.cancel()
            searchCacheTask = nil
            searchCacheRoot = nil
            sidebar.updateSearchCache(nil)
        }
        let task = Task { [weak self] in
            let rows = await MeetingLibrary.read(from: root, recording: recording, calendar: .current)
            // The cancel and this check both run on the main actor, so only the latest list gets here.
            guard let self, !Task.isCancelled else { return }
            apply(rows)
            rebuildSearchCache(root: root, meetings: rows.filter { $0.state != .recording }.map(\.meeting))
        }
        listTask = task
        return task
    }

    private func rebuildSearchCache(root: URL, meetings: [MeetingFolder]) {
        searchCacheTask?.cancel()
        searchCacheRoot = root
        let task = Task { [weak self] in
            let cache = await MeetingSearchCache.read(root: root, meetings: meetings)
            guard let self, !Task.isCancelled, let cache, self.searchCacheRoot == root else { return }
            self.sidebar.updateSearchCache(cache)
        }
        searchCacheTask = task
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

    /// A title/date or summary click keeps the current pane; a Notes or Transcript body match switches
    /// the right-hand pane and scrolls to / highlights the first match.
    private func showSelected(_ result: MeetingLibraryResult) {
        let targetPane: MeetingViewerPane
        switch result.bodyMatch?.source {
        case .notes:
            targetPane = .notes
        case .transcript:
            targetPane = .transcript
        case .summary, nil:
            targetPane = detail.pane
        }
        detail.show(result.row.meeting, pane: targetPane, highlight: result.bodyMatch)
    }
}
