import AppKit

/// The content of the meeting viewer: the list of meetings in a sidebar, beside one meeting.
@MainActor
final class MeetingViewerSplitController: NSSplitViewController {
    static let noMeetingsMessage = "There are no meetings yet. To record one, choose\nStart Recording Meeting in the Mysli menu."

    let sidebar: MeetingViewerSidebarController
    let detail: MeetingViewerDetailController
    /// The background read that builds the in-memory search cache for the current meetings folder.
    private(set) var searchCacheTask: Task<Void, Never>?
    /// The background read that parses action items from recent summaries when enabled.
    private(set) var actionItemsTask: Task<Void, Never>?
    /// The in-flight cross-meeting question request, cancelled when the window closes or a new question starts.
    private(set) var askTask: Task<Void, Never>?
    private let services: MeetingViewerServices
    private var listTask: Task<Void, Never>?
    private var searchCacheRoot: URL?
    private var actionItemsRoot: URL?
    private var askRoot: URL?

    init(services: MeetingViewerServices, now: @escaping () -> Date = Date.init) {
        self.services = services
        sidebar = MeetingViewerSidebarController(now: now)
        detail = MeetingViewerDetailController(services: services, now: now)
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
        sidebar.actionItemsView.onSelectItem = { [weak self] in self?.jumpToActionItem($0) }
        sidebar.actionItemsView.onSelectMeeting = { [weak self] in self?.jumpToMeeting($0) }
        sidebar.actionItemsView.onToggleItem = { [weak self] item, done in self?.toggleActionItem(item, done: done) }
        detail.configureAskView = { [weak self] askView in
            askView.onSubmit = { [weak self] question in self?.submitAsk(question) }
            askView.onCancel = { [weak self] in self?.cancelAsk() }
            askView.onClose = { [weak self] in self?.hideAsk() }
            askView.onOpenMeeting = { [weak self] meeting in self?.openCitedMeeting(meeting) }
            askView.onOpenExternalURL = { [weak self] url in self?.services.openURL(url) }
        }
        sidebar.setActionItemsEnabled(services.actionItemsEnabled())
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
    /// in a closed window, and the in-memory search cache and any ask request are cancelled.
    func leave() {
        listTask?.cancel()
        listTask = nil
        searchCacheTask?.cancel()
        searchCacheTask = nil
        searchCacheRoot = nil
        actionItemsTask?.cancel()
        actionItemsTask = nil
        actionItemsRoot = nil
        askTask?.cancel()
        askTask = nil
        askRoot = nil
        if detail.hasAskView {
            detail.askView.reset()
            detail.setAskVisible(false)
        }
        sidebar.updateSearchCache(nil)
        sidebar.actionItemsView.update(groups: [])
        detail.leave()
        sidebar.filter(by: "")
        selectShownMeeting()
    }

    func showAsk() {
        detail.setAskVisible(true)
    }

    func hideAsk() {
        cancelAsk()
        detail.setAskVisible(false)
    }

    func toggleAsk() {
        if detail.isAskVisible {
            hideAsk()
        } else {
            showAsk()
        }
    }

    func cancelAsk() {
        askTask?.cancel()
        askTask = nil
        if detail.hasAskView, detail.askView.isAsking {
            detail.askView.showState(.idle)
        }
    }

    /// Starts one cross-meeting question request. Call only on an explicit user action.
    @discardableResult
    func submitAsk(_ explicitQuestion: String? = nil) -> Task<Void, Never>? {
        let question = (explicitQuestion ?? detail.askView.questionText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return nil }
        if explicitQuestion != nil {
            detail.askView.setQuestion(question)
        }
        detail.setAskVisible(true)
        askTask?.cancel()
        let root = services.meetingsFolder()
        askRoot = root
        detail.askView.showState(.loading)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let engines = await self.services.summaryEngines()
            guard !Task.isCancelled else { return }
            let outcome = await self.services.asker.ask(question, in: root, engines: engines)
            guard !Task.isCancelled else { return }
            self.askTask = nil
            switch outcome {
            case .answered(let answer):
                self.detail.askView.showState(.answered(answer))
            case .noSummaries:
                self.detail.askView.showState(.noSummaries)
            case .failed(let failures):
                let message = failures.isEmpty
                    ? "Could not answer the question."
                    : failures.map(\.description).joined(separator: "\n")
                self.detail.askView.showState(.failed(message))
            case .cancelled:
                if self.detail.askView.isAsking {
                    self.detail.askView.showState(.idle)
                }
            }
        }
        askTask = task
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
            sidebar.updateSearchCache(nil)
        }
        if let askRoot, askRoot != root {
            askTask?.cancel()
            askTask = nil
            self.askRoot = nil
            if detail.hasAskView {
                detail.askView.showState(.idle)
            }
        }
        let task = Task { [weak self] in
            let rows = await MeetingLibrary.read(from: root, recording: recording, calendar: .current)
            // The cancel and this check both run on the main actor, so only the latest list gets here.
            guard let self, !Task.isCancelled else { return }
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

    private func jumpToActionItem(_ item: MeetingActionItem) {
        let highlight = MeetingSearchSnippet(source: .summary, text: item.task, matchTerm: item.task)
        detail.show(item.meeting, pane: detail.pane, highlight: highlight)
        sidebar.selectMeeting(detail.meeting)
    }

    private func jumpToMeeting(_ meeting: MeetingFolder) {
        detail.show(meeting, pane: detail.pane)
        sidebar.selectMeeting(detail.meeting)
    }

    private func openCitedMeeting(_ meeting: MeetingFolder) {
        if sidebar.mode != .meetings {
            sidebar.selectMode(.meetings)
        }
        if !sidebar.visibleRows.contains(where: { $0.meeting == meeting }) {
            sidebar.filter(by: "")
        }
        detail.show(meeting, pane: detail.pane)
        sidebar.selectMeeting(meeting)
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
        }
    }
}
