import AppKit

/// The content of the meeting viewer: the list of meetings in a sidebar, beside one meeting.
@MainActor
final class MeetingViewerSplitController: NSSplitViewController {
    /// False when hosted inside `WorkspaceWindowController` so the window's `.toggleSidebar`
    /// toolbar item toggles the outer app sidebar instead of the nested meetings list.
    var interceptsWindowSidebarToggle = true

    let sidebar: MeetingViewerSidebarController
    let detail: MeetingViewerDetailController
    /// The background read that builds the in-memory search cache for the current meetings folder.
    private(set) var searchCacheTask: Task<Void, Never>?
    /// The background read that parses action items from recent summaries when enabled.
    private(set) var actionItemsTask: Task<Void, Never>?
    /// The background check that derives which enabled KBs already contain the shown finished meeting.
    private(set) var filedStatusTask: Task<Void, Never>?
    var onFiledStatusChange: (() -> Void)?
    private let services: MeetingViewerServices
    private let now: () -> Date
    private var listTask: Task<Void, Never>?
    private var searchCacheRoot: URL?
    private var actionItemsRoot: URL?
    private var filedProfilesSnapshot: [KnowledgeBaseProfile] = []
    private var filedKnowledgeBases: [MeetingFolder: [String]] = [:]
    private var activeFiledCheck: (meeting: MeetingFolder, title: String)?
    private var displayOptions: SettingsDisplayOptions?

    /// Tells the user about a problem: what happened, and what to do.
    typealias ProblemPresenter = @MainActor (_ window: NSWindow?, _ title: String, _ detail: String) -> Void

    var onOpenSettings: ((SettingsPage) -> Void)?
    private let presentProblem: ProblemPresenter

    init(services: MeetingViewerServices, now: @escaping () -> Date = Date.init,
         presentProblem: @escaping ProblemPresenter = MeetingViewerSplitController.presentAlert) {
        self.services = services
        self.now = now
        self.presentProblem = presentProblem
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
        list.maximumThickness = 340
        let meeting = NSSplitViewItem(viewController: detail)
        meeting.minimumThickness = 260
        addSplitViewItem(list)
        addSplitViewItem(meeting)
        sidebar.onSelect = { [weak self] in self?.showSelected($0) }
        sidebar.actionItemsView.onSelectItem = { [weak self] in self?.jumpToActionItem($0) }
        sidebar.actionItemsView.onSelectMeeting = { [weak self] in self?.jumpToMeeting($0) }
        sidebar.actionItemsView.onToggleItem = { [weak self] item, done in self?.toggleActionItem(item, done: done) }
        sidebar.setActionItemsEnabled(services.actionItemsEnabled())
        detail.configureListToggle(
            isVisible: { [weak self] in
                guard let self, let first = self.splitViewItems.first else { return true }
                return !first.isCollapsed
            },
            onToggle: { [weak self] in
                self?.toggleMeetingsList()
            }
        )
    }

    static func presentAlert(window: NSWindow?, title: String, detail: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.beginSheetModal(for: window)
    }

    func toggleMeetingsList() {
        super.toggleSidebar(nil)
        detail.refreshHeaderBar()
    }

    override func toggleSidebar(_ sender: Any?) {
        if interceptsWindowSidebarToggle {
            toggleMeetingsList()
        } else {
            nextResponder?.tryToPerform(#selector(NSSplitViewController.toggleSidebar(_:)), with: sender)
        }
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        detail.refreshHeaderBar()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        sidebar.applyDisplayOptions(options)
        detail.applyDisplayOptions(options)
    }

    /// Shows `meeting` and selects its row. The filter is cleared, so that the row shows.
    @discardableResult
    func show(_ meeting: MeetingFolder, pane: MeetingViewerPane) -> Task<Void, Never>? {
        let task = detail.show(meeting, pane: pane)
        sidebar.filter(by: "")
        selectShownMeeting()
        reloadList()
        return task
    }

    /// Takes `meeting` out of the list. When it is the shown one, its neighbor shows, or the empty page.
    func remove(_ meeting: MeetingFolder) {
        if detail.meeting == meeting {
            if let next = sidebar.neighbor(of: meeting) {
                detail.show(next, pane: detail.pane, preserveCompactTab: true)
            } else {
                detail.showNothing(message: noMeetingsMessage)
            }
        }
        sidebar.show(rows: sidebar.rows.filter { $0.meeting != meeting }, selected: detail.meeting)
    }

    /// Reads the list and the shown meeting again. While no meeting shows, the newest one shows
    /// when the list comes. The task ends when both are on screen.
    @discardableResult
    func reload() -> Task<Void, Never> {
        invalidateFiledStatus()
        detail.reload()
        let list = reloadList()
        return Task { [weak self] in
            await list.value
            await self?.detail.loadTask?.value
        }
    }

    /// The window closed. A list that is still being read is dropped, so nothing shows a meeting
    /// in a closed window, and the in-memory search cache is cancelled.
    func leave() {
        listTask?.cancel()
        listTask = nil
        searchCacheTask?.cancel()
        searchCacheTask = nil
        searchCacheRoot = nil
        actionItemsTask?.cancel()
        actionItemsTask = nil
        actionItemsRoot = nil
        invalidateFiledStatus()
        filedProfilesSnapshot = []
        sidebar.setReadingText(false)
        sidebar.updateSearchCache(nil)
        sidebar.actionItemsView.update(groups: [])
        detail.leave()
        sidebar.filter(by: "")
        selectShownMeeting()
    }

    func filedKnowledgeBaseNames(for meeting: MeetingFolder) -> [String] {
        filedKnowledgeBases[meeting] ?? []
    }

    func markFiled(meeting: MeetingFolder, in profile: KnowledgeBaseProfile) {
        if activeFiledCheck?.meeting == meeting {
            filedStatusTask?.cancel()
            filedStatusTask = nil
            activeFiledCheck = nil
        }
        var names = filedKnowledgeBases[meeting] ?? []
        if !names.contains(profile.displayName) {
            names.append(profile.displayName)
            filedKnowledgeBases[meeting] = names
            onFiledStatusChange?()
        }
    }

    /// Drops the in-memory filed-status cache so the next check picks up vault or KB-profile changes.
    func invalidateFiledStatus() {
        filedStatusTask?.cancel()
        filedStatusTask = nil
        filedKnowledgeBases = [:]
        activeFiledCheck = nil
    }

    /// Ensures the in-memory filed-status indicator for `meeting` is populated for the current enabled KBs,
    /// querying enabled KBs concurrently and caching per-meeting results until reload, profile change, or close.
    /// Never modifies `MeetingStage` or writes anything into the meeting folder.
    @discardableResult
    func ensureFiledStatus(for meeting: MeetingFolder, title: String) -> Task<Void, Never>? {
        let profiles = services.enabledKnowledgeBases()
        if profiles != filedProfilesSnapshot {
            invalidateFiledStatus()
            filedProfilesSnapshot = profiles
        }
        guard !profiles.isEmpty else { return nil }
        if filedKnowledgeBases[meeting] != nil { return nil }
        if let active = activeFiledCheck, active.meeting == meeting, active.title == title {
            return filedStatusTask
        }

        filedStatusTask?.cancel()
        activeFiledCheck = (meeting, title)
        let makeStore = services.knowledgeBaseStore
        let date = meeting.start(calendar: .current)
        let folderName = meeting.name

        let task = Task { [weak self] in
            let matchedNames = await withTaskGroup(of: (Int, String?).self, returning: [String].self) { group in
                for (index, profile) in profiles.enumerated() {
                    group.addTask {
                        let store = makeStore(profile)
                        let matches = try? await store.findDuplicates(meetingFolderName: folderName, date: date, title: title)
                        return (index, (matches?.isEmpty == false) ? profile.displayName : nil)
                    }
                }
                var hits: [(Int, String)] = []
                for await (index, name) in group {
                    if let name { hits.append((index, name)) }
                }
                return hits.sorted { $0.0 < $1.0 }.map(\.1)
            }
            guard let self, !Task.isCancelled, self.filedProfilesSnapshot == profiles else { return }
            self.activeFiledCheck = nil
            self.filedStatusTask = nil
            let previous = self.filedKnowledgeBases[meeting]
            self.filedKnowledgeBases[meeting] = matchedNames
            if previous != matchedNames {
                self.onFiledStatusChange?()
            }
        }
        filedStatusTask = task
        return task
    }

    @discardableResult
    private func reloadList() -> Task<Void, Never> {
        listTask?.cancel()
        let root = services.meetingsFolder()
        let recording = services.recordingMeeting()
        let actionItemsEnabled = services.actionItemsEnabled()
        sidebar.setActionItemsEnabled(actionItemsEnabled)
        if !actionItemsEnabled || actionItemsRoot != root {
            actionItemsTask?.cancel()
            actionItemsTask = nil
            actionItemsRoot = nil
            sidebar.actionItemsView.update(groups: [])
        }
        if searchCacheRoot != root {
            searchCacheTask?.cancel()
            searchCacheTask = nil
            searchCacheRoot = nil
            sidebar.setReadingText(true)
            sidebar.updateSearchCache(nil)
        }
        let task = Task { [weak self] in
            var rows: [MeetingLibraryRow]?
            do {
                rows = try await MeetingLibrary.read(from: root, recording: recording, calendar: .current)
            } catch {
                Log.meeting.error("Could not read the meetings folder: \(ErrorTag(error), privacy: .public)")
            }
            // The cancel and this check both run on the main actor, so only the latest list gets here.
            guard let self, !Task.isCancelled else { return }
            guard let rows else {
                sidebar.setReadingText(false)
                showUnreadableFolder()
                return
            }
            apply(rows)
            rebuildSearchCache(root: root, meetings: rows.filter { $0.state != .recording }.map(\.meeting))
            if services.actionItemsEnabled() {
                reloadActionItems(root: root, rows: rows)
            }
        }
        listTask = task
        return task
    }

    private func reloadActionItems(root: URL, rows: [MeetingLibraryRow]) {
        actionItemsTask?.cancel()
        actionItemsRoot = root
        let task = Task { [weak self] in
            let groups = await MeetingActionItems.read(from: rows)
            guard let self, !Task.isCancelled, let groups,
                  self.actionItemsRoot == root, self.services.actionItemsEnabled() else { return }
            self.sidebar.actionItemsView.update(groups: groups)
        }
        actionItemsTask = task
    }

    private func rebuildSearchCache(root: URL, meetings: [MeetingFolder]) {
        searchCacheTask?.cancel()
        searchCacheRoot = root
        let task = Task { [weak self] in
            let cache = await MeetingSearchCache.read(root: root, meetings: meetings)
            guard let self, !Task.isCancelled, let cache, self.searchCacheRoot == root else { return }
            self.sidebar.updateSearchCache(cache)
            self.sidebar.setReadingText(false)
        }
        searchCacheTask = task
    }

    private func apply(_ rows: [MeetingLibraryRow]) {
        if detail.meeting == nil {
            if let newest = rows.first {
                detail.show(newest.meeting, pane: detail.pane)
                sidebar.filter(by: "")
            } else {
                detail.showNothing(message: noMeetingsMessage)
            }
        }
        sidebar.show(rows: rows, selected: detail.meeting)
    }

    private var noMeetingsMessage: MeetingViewerMessage {
        guard services.canRecord() else {
            return MeetingViewerMessage(text: "There are no meetings yet, and Meetings is turned off. Turn it on in Settings to record one.",
                                        buttons: [("Open Settings", { [weak self] in self?.onOpenSettings?(.meetings) })])
        }
        return MeetingViewerMessage(text: "There are no meetings yet. \(Bundle.main.appName) records a call on this Mac and writes a summary.",
                                    buttons: [("Start Recording", services.startRecording)])
    }

    /// A meeting that is already open stays open.
    private func showUnreadableFolder() {
        if detail.meeting == nil {
            detail.showNothing(message: MeetingViewerMessage(
                text: "\(Bundle.main.appName) cannot read the meetings folder. Your meetings are not deleted. "
                    + "Check the permissions of the folder in Finder, or choose another folder in Settings.",
                buttons: [("Try Again", { [weak self] in _ = self?.reload() }),
                          ("Open Settings", { [weak self] in self?.onOpenSettings?(.meetings) })]))
        }
        sidebar.show(rows: [], selected: detail.meeting, isFolderUnreadable: true)
    }

    /// Selects the row of the meeting that the detail shows, in the list that the sidebar has now.
    /// The next list selects it again when the row is not there yet.
    private func selectShownMeeting() {
        sidebar.show(rows: sidebar.rows, selected: detail.meeting)
    }

    /// A title/date or summary click keeps the current pane; a Notes or Transcript body match switches
    /// to that pane (unhiding the inspector in wide mode or selecting its tab in compact mode) and highlights the first match.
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
        detail.show(result.row.meeting, pane: targetPane, highlight: result.bodyMatch, preserveCompactTab: result.bodyMatch == nil)
    }

    private func jumpToActionItem(_ item: MeetingActionItem) {
        let highlight = MeetingSearchSnippet(source: .summary, text: item.task, matchTerm: item.task)
        detail.show(item.meeting, pane: detail.pane, highlight: highlight)
        sidebar.selectMeeting(detail.meeting)
    }

    private func jumpToMeeting(_ meeting: MeetingFolder) {
        detail.show(meeting, pane: detail.pane)
        sidebar.selectMeeting(detail.meeting)
    }

    private func toggleActionItem(_ item: MeetingActionItem, done: Bool) {
        do {
            try MeetingActionItemStateStore.setDone(done, for: item)
            sidebar.actionItemsView.applyToggle(meeting: item.meeting, key: item.key, isDone: done)
            if detail.meeting == item.meeting {
                detail.reload()
            }
        } catch {
            Log.meeting.error("Could not save action item state: \(ErrorTag(error), privacy: .public)")
            // The click already changed the checkbox, so the list draws the saved state again.
            sidebar.actionItemsView.applyToggle(meeting: item.meeting, key: item.key, isDone: item.isDone)
            presentProblem(view.window, "The action item was not saved",
                           "\(Bundle.main.appName) could not write in the folder of this meeting. "
                               + "Check that the folder still exists and that the disk is not full, then try again.")
        }
    }
}
