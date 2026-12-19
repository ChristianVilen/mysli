import AppKit

/// What the meeting viewer can do, as closures, so it holds no recorder, job queue, or word review,
/// and a preview can pass inert ones.
@MainActor
struct MeetingViewerServices {
    /// The current meetings folder from Settings, read at each list.
    var meetingsFolder: () -> URL
    var recordingMeeting: () -> MeetingFolder?
    /// A job for the meeting waits in the queue or runs.
    var hasJob: (MeetingFolder) -> Bool
    var wordsToCheck: (MeetingFolder) -> Int
    /// Read at each read of a meeting, never kept.
    var knownWords: () -> KnownWordsList
    var checkWords: (MeetingFolder) -> Void
    var canUpdateSummary: (MeetingFolder) -> Bool
    /// Nil style uses the current default style from Settings.
    var updateSummary: (MeetingFolder, SummaryStyle?) -> Void
    var updateNotes: (MeetingFolder) -> Void
    var canRetry: (MeetingFolder) -> Bool
    var retry: (MeetingFolder) -> Void
    /// Nil while the notes of the meeting are in the floating panel.
    var notesView: (MeetingFolder) throws -> MeetingTypedNotesView?
    /// The viewer no longer shows the meeting, so its notes can be released.
    var leftNotes: (MeetingFolder) -> Void
    var openURL: (URL) -> Void
    var showInFinder: (URL) -> Void
    var copy: (String) -> Void
    /// Whether the experimental cross-meeting Action Items sidebar view is enabled in Settings.
    var actionItemsEnabled: () -> Bool
    /// Reads the summary tool in effect when a cross-meeting question starts.
    var summaryEngines: @MainActor () async -> [SummaryEngine]
    /// Enabled knowledge bases allowed to participate in Ask.
    var askKnowledgeBases: () -> [KnowledgeBaseProfile]
    var asker: any MeetingAsking

    init(meetingsFolder: @escaping () -> URL,
         recordingMeeting: @escaping () -> MeetingFolder?,
         hasJob: @escaping (MeetingFolder) -> Bool,
         wordsToCheck: @escaping (MeetingFolder) -> Int,
         knownWords: @escaping () -> KnownWordsList,
         checkWords: @escaping (MeetingFolder) -> Void,
         canUpdateSummary: @escaping (MeetingFolder) -> Bool,
         updateSummary: @escaping (MeetingFolder, SummaryStyle?) -> Void,
         updateNotes: @escaping (MeetingFolder) -> Void,
         canRetry: @escaping (MeetingFolder) -> Bool,
         retry: @escaping (MeetingFolder) -> Void,
         notesView: @escaping (MeetingFolder) throws -> MeetingTypedNotesView?,
         leftNotes: @escaping (MeetingFolder) -> Void,
         openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
         showInFinder: @escaping (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
         copy: @escaping (String) -> Void = {
             NSPasteboard.general.clearContents()
             NSPasteboard.general.setString($0, forType: .string)
         },
         actionItemsEnabled: @escaping () -> Bool = { false },
         summaryEngines: @escaping @MainActor () async -> [SummaryEngine] = { [] },
         askKnowledgeBases: @escaping () -> [KnowledgeBaseProfile] = { [] },
         asker: any MeetingAsking = InertMeetingAsker()) {
        self.meetingsFolder = meetingsFolder
        self.recordingMeeting = recordingMeeting
        self.hasJob = hasJob
        self.wordsToCheck = wordsToCheck
        self.knownWords = knownWords
        self.checkWords = checkWords
        self.canUpdateSummary = canUpdateSummary
        self.updateSummary = updateSummary
        self.updateNotes = updateNotes
        self.canRetry = canRetry
        self.retry = retry
        self.notesView = notesView
        self.leftNotes = leftNotes
        self.openURL = openURL
        self.showInFinder = showInFinder
        self.copy = copy
        self.actionItemsEnabled = actionItemsEnabled
        self.summaryEngines = summaryEngines
        self.askKnowledgeBases = askKnowledgeBases
        self.asker = asker
    }
}

/// One window with the list of meetings and one meeting beside it. Showing another meeting
/// changes what it shows.
@MainActor
final class MeetingViewerWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, WindowFinding, NSMenuItemValidation {
    private static let askID = NSToolbarItem.Identifier("ask")
    private static let retryID = NSToolbarItem.Identifier("retry")
    private static let copySummaryID = NSToolbarItem.Identifier("copySummary")
    private static let checkWordsID = NSToolbarItem.Identifier("checkWords")
    private static let moreID = NSToolbarItem.Identifier("more")

    let content: MeetingViewerSplitController
    var detail: MeetingViewerDetailController { content.detail }
    private let services: MeetingViewerServices
    private let activation: OrdinaryWindowActivation
    private let present: @MainActor (NSWindow) -> Void
    private var wasShown = false

    private lazy var askItem = makeButton(Self.askID, label: "Ask", symbol: "sparkles",
                                          toolTip: "Ask a question across past meeting summaries",
                                          action: #selector(askClicked))
    private lazy var retryItem = makeButton(Self.retryID, label: "Retry", symbol: "arrow.clockwise", toolTip: "Retry",
                                            action: #selector(retryClicked))
    private lazy var copySummaryItem = makeButton(Self.copySummaryID, label: "Copy Summary", symbol: "doc.on.doc",
                                                  toolTip: "Copy the text of summary.md",
                                                  action: #selector(copySummaryClicked))
    private lazy var checkWordsItem = makeButton(Self.checkWordsID, label: "Check Words", symbol: "text.magnifyingglass",
                                                 toolTip: "Check Words", action: #selector(checkWordsClicked))
    private lazy var showInFinderItem = makeMenuItem("Show in Finder", #selector(showInFinderClicked))
    private lazy var openInDefaultAppItem = makeMenuItem("Open in Default App", #selector(openInDefaultAppClicked))
    private lazy var updateSummaryItem = makeMenuItem("Update Summary", #selector(updateSummaryClicked))
    private lazy var updateSummaryAsItem = makeUpdateSummaryAsItem()
    private lazy var updateNotesItem = makeMenuItem("Update Notes", #selector(updateNotesClicked))
    private lazy var moreItem = makeMoreItem()

    init(services: MeetingViewerServices, activation: OrdinaryWindowActivation = .shared,
         present: @escaping @MainActor (NSWindow) -> Void = { $0.makeKeyAndOrderFront(nil) }) {
        self.services = services
        self.activation = activation
        self.present = present
        content = MeetingViewerSplitController(services: services)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.title = "Meetings"
        super.init(window: window)
        window.contentViewController = content
        window.setContentSize(NSSize(width: 1100, height: 700))
        window.contentMinSize = NSSize(width: 720, height: 440)
        window.initialFirstResponder = content.sidebar.tableView
        let toolbar = NSToolbar(identifier: "MeetingViewer")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.delegate = self
        detail.onChange = { [weak self] in self?.updateWindow() }
        updateWindow()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Only call from a user action: the window can show meeting text during screen sharing.
    func show(_ meeting: MeetingFolder, pane: MeetingViewerPane = .transcript) {
        content.show(meeting, pane: pane)
        bringToFront()
        if pane == .notes { detail.focusNotes() }
    }

    /// Shows the window. A window that was closed opens with the newest meeting.
    /// Only call from a user action.
    func showLibrary() {
        content.reload()
        bringToFront()
    }

    /// Reads the list and the meeting again. Call when a job starts or ends, when the recorder's
    /// phase changes, when the notes leave the panel, and when the meetings folder changes.
    /// Never shows the window.
    func refresh() {
        guard window?.isVisible == true else { return }
        content.reload()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // Another app can change the files while the window is in the background.
        content.reload()
    }

    func windowWillClose(_ notification: Notification) {
        content.leave()
        updateWindow()
        if let window { activation.close(window) }
    }

    private func bringToFront() {
        guard let window else { return }
        // The frame stays in memory while Mysli runs. A frame autosave would write a preference.
        if !wasShown {
            window.center()
            wasShown = true
        }
        activation.open(window)
        present(window)
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, Self.askID, Self.retryID, Self.copySummaryID,
         Self.checkWordsID, Self.moreID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch itemIdentifier {
        case Self.askID: return askItem
        case Self.retryID: return retryItem
        case Self.copySummaryID: return copySummaryItem
        case Self.checkWordsID: return checkWordsItem
        case Self.moreID: return moreItem
        default: return nil
        }
    }

    private func updateWindow() {
        guard let window else { return }
        guard let meeting = detail.meeting else {
            window.title = "Meetings"
            window.subtitle = ""
            copySummaryItem.isEnabled = false
            for item in [openInDefaultAppItem, showInFinderItem, updateSummaryItem, updateSummaryAsItem, updateNotesItem] { item.isEnabled = false }
            updateSummaryAsItem.submenu?.items.forEach { $0.isEnabled = false }
            checkWordsItem.isHidden = true
            retryItem.isHidden = true
            return
        }
        let files = detail.files
        window.title = files?.title ?? content.sidebar.title(of: meeting) ?? meeting.title
        window.subtitle = Self.subtitle(of: meeting, duration: files?.transcriptDuration)
        let canAct = !detail.isRecording && files?.folderExists == true
        let hasJob = services.hasJob(meeting)
        let hasSummary = canAct && files?.summary.markdown != nil
        copySummaryItem.isEnabled = hasSummary
        openInDefaultAppItem.isEnabled = hasSummary
        showInFinderItem.isEnabled = files?.folderExists != false
        let canUpdate = canAct && services.canUpdateSummary(meeting)
        updateSummaryItem.isEnabled = canUpdate
        updateSummaryAsItem.isEnabled = canUpdate
        updateSummaryAsItem.submenu?.items.forEach { $0.isEnabled = canUpdate }
        updateNotesItem.isEnabled = canAct && files?.stage == .done && !hasJob
        retryItem.isHidden = !(canAct && services.canRetry(meeting))
        let words = canAct ? services.wordsToCheck(meeting) : 0
        checkWordsItem.isHidden = words == 0
        checkWordsItem.label = "Check Words (\(words))"
        checkWordsItem.toolTip = checkWordsItem.label
        checkWordsItem.badge = words == 0 ? nil : .count(words)
    }

    private func makeButton(_ identifier: NSToolbarItem.Identifier, label: String, symbol: String, toolTip: String,
                            action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.label = label
        item.toolTip = toolTip
        item.isBordered = true
        item.autovalidates = false
        item.target = self
        item.action = action
        return item
    }

    private func makeMoreItem() -> NSMenuToolbarItem {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in [showInFinderItem, openInDefaultAppItem, .separator(), updateSummaryItem, updateSummaryAsItem, updateNotesItem] {
            menu.addItem(item)
        }
        updateNotesItem.toolTip = "Makes the transcript and the summary again with the known words. It replaces changes that you made to the transcript by hand."
        let item = NSMenuToolbarItem(itemIdentifier: Self.moreID)
        item.menu = menu
        item.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "More")
        item.label = "More"
        item.toolTip = "More"
        item.showsIndicator = false
        return item
    }

    private func makeMenuItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func makeUpdateSummaryAsItem() -> NSMenuItem {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for style in SummaryStyle.allCases {
            let item = makeMenuItem(style.title, #selector(updateSummaryWithStyleClicked(_:)))
            item.representedObject = style
            submenu.addItem(item)
        }
        let item = NSMenuItem(title: "Update Summary As", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func askClicked() {
        content.toggleAsk()
    }

    @objc private func retryClicked() {
        if let meeting = detail.meeting { services.retry(meeting) }
    }

    @objc private func copySummaryClicked() {
        if let text = detail.files?.summary.markdown { services.copy(text) }
    }

    @objc private func checkWordsClicked() {
        if let meeting = detail.meeting { services.checkWords(meeting) }
    }

    @objc private func showInFinderClicked() {
        if let meeting = detail.meeting { services.showInFinder(meeting.url) }
    }

    @objc private func openInDefaultAppClicked() {
        if let meeting = detail.meeting { services.openURL(meeting.url(for: .summary)) }
    }

    @objc private func updateSummaryClicked() {
        if let meeting = detail.meeting { services.updateSummary(meeting, nil) }
    }

    @objc private func updateSummaryWithStyleClicked(_ sender: NSMenuItem) {
        guard let meeting = detail.meeting, let style = sender.representedObject as? SummaryStyle else { return }
        services.updateSummary(meeting, style)
    }

    @objc private func updateNotesClicked() {
        if let meeting = detail.meeting { services.updateNotes(meeting) }
    }

    @objc func showFind(_ sender: Any?) {
        detail.showFind()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(WindowFinding.showFind(_:)) {
            return detail.canShowFind
        }
        return true
    }

    // MARK: Subtitle

    /// "Tue 8 Dec 2026, 10:30 · 42 min": the start from the folder name and the transcript's duration.
    static func subtitle(of meeting: MeetingFolder, duration: String?) -> String {
        var parts: [String] = []
        if let start = meeting.start(calendar: .current) {
            parts.append(start.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year().hour().minute()))
        }
        if let seconds = duration.flatMap(TranscriptPage.seconds(from:)) {
            let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 60 ? [.seconds] : [.hours, .minutes]
            parts.append(Duration.seconds(seconds).formatted(.units(allowed: units, width: .abbreviated)))
        }
        return parts.joined(separator: " · ")
    }
}

private extension MeetingViewerFiles {
    var transcriptDuration: String? {
        guard case .page(let page, _) = transcript else { return nil }
        return page.duration
    }
}
