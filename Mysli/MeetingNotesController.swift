import Cocoa

enum MeetingJobStatus: Equatable {
    /// The job waits for the jobs before it.
    case waiting
    /// The text says what the job does now, for example "Transcribing" or "Updating summary".
    case running(String)
    /// The text is one or more whole sentences for the user: what failed, and what to do.
    case failed(String)
}

/// Owns the meeting rows of the menu and the serial processing queue.
@MainActor
final class MeetingNotesController: NSObject, NSMenuItemValidation, MenuSection {
    private enum Job: Equatable {
        case process(RecordedMeeting)
        case updateNotes(MeetingFolder)
        case updateSummary(MeetingFolder, style: SummaryStyle?)

        var meeting: MeetingFolder {
            switch self {
            case .process(let recording): return recording.folder
            case .updateNotes(let meeting), .updateSummary(let meeting, _): return meeting
            }
        }

        static func == (lhs: Job, rhs: Job) -> Bool {
            switch (lhs, rhs) {
            case (.process(let lhs), .process(let rhs)): return lhs.folder == rhs.folder
            case (.updateNotes(let lhs), .updateNotes(let rhs)): return lhs == rhs
            case (.updateSummary(let lhs, _), .updateSummary(let rhs, _)): return lhs == rhs
            default: return false
            }
        }

        /// For a log.
        var kind: String {
            switch self {
            case .process: return "process"
            case .updateNotes: return "update notes"
            case .updateSummary: return "update summary"
            }
        }
    }

    private let recorder: MeetingRecorder
    private let root: () -> URL
    private let processor: MeetingProcessor
    /// Read when a job starts, so a change in Settings applies from the next job.
    private let summaryEngines: () -> [SummaryEngine]
    private let summaryStyle: () -> SummaryStyle
    private let summaryLanguage: () -> SummaryLanguage
    private let wordsToCheck: (MeetingFolder) -> Int
    private let listMeetings: MeetingListingRunner
    private let notifier: Notifying
    private let sleepPreventer: SleepPreventing
    private let openURL: (URL) -> Void
    private let trashItem: MeetingTrash.Mover
    private let meterInterval: TimeInterval
    private let isScreenShared: () -> Bool
    private let upcomingOccurrences: () -> [CalendarOccurrence]
    private let now: () -> Date
    private let calendar: Calendar
    private let locale: Locale

    private var queue: [Job] = []
    private var current: (job: Job, activity: String, snapshot: String?)?
    private var processingTask: Task<Void, Never>?
    private var menuIsOpen = false
    private var meterTimer: Timer?
    private var notesSessions: [MeetingFolder: MeetingTypedNotesSession] = [:]
    private var summaryResults: [MeetingFolder: TypedNotesSummaryResult] = [:]
    private var awaitingNotes: [RecordedMeeting] = []
    /// Meetings that failed in this run of the app, but whose `error.md` could not be written, for
    /// example on a full disk. Their files say that they only wait.
    private var unwrittenFailures: Set<MeetingFolder> = []
    /// Not part of `isBusy`, because a cleanup is no work on the notes of a meeting. An update restart waits for both.
    private(set) var isCleaningUpAudio = false
    /// The last listing that arrived. The menu shows it at once when it opens.
    private var listing = MeetingListing()
    private var listingRequest = 0
    /// macOS cannot hide a menu from screen sharing. Read one time at each opening, before a title is set, so a
    /// listing or a recorder change that arrives while the menu is open obeys it too.
    private var hidesTitles = false
    private var nextMeeting: NextMeeting?
    private var shownRecentNotes: RecentNotes?

    private struct RecentNotes: Equatable {
        struct Entry: Equatable {
            let meeting: MeetingFolder
            let title: String
        }
        let hidesTitles: Bool
        let entries: [Entry]
    }

    private let nextMeetingItem: NSMenuItem
    private let latestNotesHeader = NSMenuItem.sectionHeader(title: "Latest Notes")
    private let latestNotesItem: NSMenuItem
    private let statusLineItem: NSMenuItem
    private let meterItem: NSMenuItem
    private let meterView = RecordingAudioMeterView()
    private let recordItem: NSMenuItem
    private let pauseItem: NSMenuItem
    private let showControlsItem: NSMenuItem
    private let restorePositionItem: NSMenuItem
    private let progressItem: NSMenuItem
    private let waitingItem: NSMenuItem
    private let checkWordsItem: NSMenuItem
    private let retryItem: NSMenuItem
    private let openFolderItem: NSMenuItem
    private let writeNotesItem: NSMenuItem
    private let showMeetingsItem: NSMenuItem
    private let recentNotesItem = NSMenuItem(title: "Recent Meeting Notes", action: nil, keyEquivalent: "")
    private let recentNotesMenu = NSMenu()

    /// Fires on every change of the recorder's `phase`, Starting and quit included.
    var onStateChange: (() -> Void)?
    /// Nil selects the oldest unfinished review.
    var onCheckWords: (@MainActor (MeetingFolder?) -> Void)?
    var onOpenTypedNotes: ((MeetingFolder) -> Void)?
    /// Fires when the queue changes, and when a job starts, goes to its next step, or ends.
    var onMeetingsChanged: (() -> Void)?
    var onShowMeetings: (() -> Void)?
    var onRecordOccurrence: ((CalendarOccurrence) -> Void)?
    var onViewMeeting: ((MeetingFolder) -> Void)?
    /// Fires after the folder and the notes session of the meeting are gone, before `onMeetingsChanged`.
    var onMovedToTrash: ((MeetingFolder) -> Void)?

    /// Claims the recorder's `onChange` and `onEnded`. `sleepPreventer` is only for the jobs. The
    /// recorder has its own, because each one holds a single assertion.
    init(recorder: MeetingRecorder,
         root: @escaping () -> URL,
         processor: MeetingProcessor,
         wordsToCheck: @escaping (MeetingFolder) -> Int,
         listMeetings: @escaping MeetingListingRunner,
         summaryEngines: @escaping () -> [SummaryEngine],
         summaryStyle: @escaping () -> SummaryStyle = { .automatic },
         summaryLanguage: @escaping () -> SummaryLanguage = { .matchTranscript },
         isScreenShared: @escaping () -> Bool,
         upcomingOccurrences: @escaping () -> [CalendarOccurrence] = { [] },
         notifier: Notifying = SystemNotifier.shared,
         sleepPreventer: SleepPreventing,
         openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
         trashItem: @escaping MeetingTrash.Mover = MeetingTrash.trashItem,
         meterInterval: TimeInterval = 0.1,
         now: @escaping () -> Date = Date.init,
         calendar: Calendar = .autoupdatingCurrent,
         locale: Locale = .autoupdatingCurrent) {
        self.recorder = recorder
        self.root = root
        self.processor = processor
        self.summaryEngines = summaryEngines
        self.summaryStyle = summaryStyle
        self.summaryLanguage = summaryLanguage
        self.wordsToCheck = wordsToCheck
        self.listMeetings = listMeetings
        self.notifier = notifier
        self.sleepPreventer = sleepPreventer
        self.openURL = openURL
        self.trashItem = trashItem
        self.meterInterval = meterInterval
        self.isScreenShared = isScreenShared
        self.upcomingOccurrences = upcomingOccurrences
        self.now = now
        self.calendar = calendar
        self.locale = locale
        nextMeetingItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        latestNotesItem = NSMenuItem(title: "", action: #selector(latestNotesClicked), keyEquivalent: "")
        statusLineItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        meterItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        recordItem = NSMenuItem(title: "", action: #selector(recordClicked), keyEquivalent: "")
        pauseItem = NSMenuItem(title: "", action: #selector(pauseClicked), keyEquivalent: "")
        showControlsItem = NSMenuItem(title: "Show Meeting Controls", action: #selector(toggleControlsClicked), keyEquivalent: "")
        restorePositionItem = NSMenuItem(title: "Restore Default Position", action: #selector(restorePositionClicked),
                                         keyEquivalent: "")
        progressItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        waitingItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        checkWordsItem = NSMenuItem(title: "", action: #selector(checkWordsClicked), keyEquivalent: "")
        retryItem = NSMenuItem(title: "", action: #selector(retryClicked), keyEquivalent: "")
        openFolderItem = NSMenuItem(title: "Open Meetings Folder", action: #selector(openFolderClicked), keyEquivalent: "")
        writeNotesItem = NSMenuItem(title: "Write Meeting Notes…", action: #selector(writeNotesClicked), keyEquivalent: "")
        showMeetingsItem = NSMenuItem(title: "Meetings…", action: #selector(showMeetingsClicked), keyEquivalent: "")
        super.init()
        meterItem.view = meterView
        recentNotesItem.submenu = recentNotesMenu
        for item in [recordItem, pauseItem, showControlsItem, restorePositionItem, checkWordsItem, retryItem, openFolderItem, writeNotesItem,
                     showMeetingsItem, nextMeetingItem, latestNotesItem] {
            item.target = self
        }
        for item in [statusLineItem, meterItem, pauseItem, showControlsItem, restorePositionItem, progressItem, waitingItem,
                     checkWordsItem, retryItem, nextMeetingItem, latestNotesHeader, latestNotesItem] {
            item.isHidden = true
        }
        recorder.onChange = { [weak self] in
            self?.rebuildRecentNotesMenu()
            self?.refreshNotesSessions()
            self?.updateMenu()
            self?.onStateChange?()
        }
        recorder.onEnded = { [weak self] in self?.recordingEnded($0) }
    }

    isolated deinit {
        meterTimer?.invalidate()
    }

    func buildMenuSection(into menu: NSMenu) {
        for item in [statusLineItem, meterItem, nextMeetingItem, pauseItem, recordItem, writeNotesItem, showControlsItem,
                     restorePositionItem, progressItem, waitingItem, checkWordsItem, retryItem, latestNotesHeader,
                     latestNotesItem, recentNotesItem, showMeetingsItem] {
            menu.addItem(item)
        }
        updateMenu()
        rebuildRecentNotesMenu()
        reloadFromDisk()
    }

    func menuWillOpen() {
        menuIsOpen = true
        hidesTitles = isScreenShared()
        updateMenu()
        updateLatestNotes()
        rebuildRecentNotesMenu()
        reloadFromDisk()
    }

    func menuTick() {
        updateMenu()
    }

    func menuDidClose() {
        menuIsOpen = false
        meterTimer?.invalidate()
        meterTimer = nil
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem === showControlsItem {
            menuItem.title = recorder.isControlsHidden ? "Show Meeting Controls" : "Hide Meeting Controls"
        }
        return menuItem !== recordItem || recorder.phase != .starting
    }

    /// Takes only folders that Mysli named. Processing rewrites the transcript,
    /// so it never starts by itself on a folder that the user put in the meetings folder.
    func resumeUnfinished() {
        for (meeting, stage) in MeetingFolder.all(in: root()) where meeting.hasRecordingName && !isHandledHere(meeting) {
            if case .pending = stage { enqueue(.process(RecordedMeeting(folder: meeting, speakers: .empty))) }
        }
    }

    /// This Mysli starts or records the meeting, waits for its draft to be saved, or has a job for it. Each
    /// of these queues the meeting itself, at the right time and with the Teams names of the recording.
    private func isHandledHere(_ meeting: MeetingFolder) -> Bool {
        recorder.activeMeeting == meeting || recorder.startingMeeting == meeting
            || awaitingNotes.contains { $0.folder == meeting } || hasJob(for: meeting)
    }

    /// Quit: stops the recording and the processing. Each meeting waits for the next launch.
    func shutDown() {
        recorder.shutDown()
        queue.removeAll()
        current = nil
        processingTask?.cancel()
    }

    func waitUntilIdle() async {
        await processingTask?.value
    }

    @objc private func recordClicked() {
        Task { await recorder.toggleRecording() }
    }

    @objc private func pauseClicked() {
        recorder.togglePause()
    }

    @objc private func toggleControlsClicked() {
        recorder.isControlsHidden ? recorder.showControls() : recorder.dismissControls()
    }

    @objc private func restorePositionClicked() {
        recorder.restoreDefaultPosition()
    }

    @objc private func retryClicked() {
        retryFailed()
    }

    func retryFailed() {
        for (meeting, stage) in MeetingFolder.all(in: root()) {
            if case .failed = stage { enqueueRetry(meeting) } else if unwrittenFailures.contains(meeting) { retry(meeting) }
        }
        reloadFromDisk()
    }

    /// Also a waiting meeting that nothing here handles: recovery takes only folders that Mysli named,
    /// so a waiting folder with another name reaches the queue only through Retry.
    func canRetry(_ meeting: MeetingFolder) -> Bool {
        switch meeting.stage() {
        case .failed?, .pending?: !isHandledHere(meeting)
        case .done?, nil: false
        }
    }

    func retry(_ meeting: MeetingFolder) {
        if canRetry(meeting) { enqueueRetry(meeting) }
        reloadFromDisk()
    }

    private func enqueueRetry(_ meeting: MeetingFolder) {
        guard !hasJob(for: meeting) else { return }
        do {
            try meeting.clearFailure()
            enqueue(.process(RecordedMeeting(folder: meeting, speakers: .empty)))
        } catch {
            Log.meeting.error("Could not clear the failure of \(meeting.name) (code \((error as NSError).code)): \(error.localizedDescription)")
        }
    }

    func updateNotes(_ meeting: MeetingFolder) {
        enqueue(.updateNotes(meeting))
    }

    func canUpdateSummary(_ meeting: MeetingFolder) -> Bool {
        let context = notesContext(for: meeting)
        return MeetingTypedNotesSession.canUpdateSummary(meeting, recordingPhase: context.recordingPhase,
            summaryState: context.summaryState, hasUnsavedChanges: notesSessions[meeting]?.hasUnsavedChanges == true)
    }

    @discardableResult
    func updateSummary(_ meeting: MeetingFolder, style: SummaryStyle? = nil) -> Bool {
        guard canUpdateSummary(meeting) else { return false }
        enqueue(.updateSummary(meeting, style: style))
        return true
    }

    func canMoveToTrash(_ meeting: MeetingFolder) -> Bool {
        trashRefusal(for: meeting) == nil
    }

    private func trashRefusal(for meeting: MeetingFolder) -> MeetingTrashError? {
        if notesSessions[meeting]?.hasUnsavedChanges == true { return .unsavedNotes }
        return isHandledHere(meeting) ? .busy : nil
    }

    /// Moves the whole folder to the Trash, then drops what is in memory for the meeting. It stays on the
    /// main actor from the check to the end, so no job and no notes session can start in between.
    func moveToTrash(_ meeting: MeetingFolder) throws(MeetingTrashError) {
        if let refusal = trashRefusal(for: meeting) { throw refusal }
        try MeetingTrash.move(meeting, in: root(), holdsNotesLock: notesSessions[meeting] != nil, trashItem: trashItem)
        notesSessions.removeValue(forKey: meeting)?.discardAndClose()
        summaryResults[meeting] = nil
        unwrittenFailures.remove(meeting)
        onMovedToTrash?(meeting)
        reloadFromDisk()
        onMeetingsChanged?()
    }

    /// Nil when the meetings folder cannot be read.
    func audioUsage() async -> MeetingAudioUsage? {
        let root = root()
        return await offMainActor { MeetingAudioUsage.count(in: root) }?.without(isHandledHere)
    }

    /// Moves the audio of the meetings in `usage` to the Trash, which are the ones that the user saw.
    /// Nil, and nothing moves, while another cleanup runs.
    func cleanUpAudio(_ usage: MeetingAudioUsage) async -> MeetingAudioCleanupResult? {
        guard !isCleaningUpAudio else { return nil }
        isCleaningUpAudio = true
        defer { isCleaningUpAudio = false }
        var result = MeetingAudioCleanupResult()
        for meeting in usage.cleanable {
            result.add(moveAudio(of: meeting.folder, countedIn: usage.root))
            await Task.yield()
        }
        Log.meeting.notice("Audio cleanup: moved \(result.moved) meetings (\(result.movedBytes) bytes), skipped \(result.skipped), failed \(result.failed)")
        return result
    }

    /// Stays on the main actor from the check to the end, so no job can start in between.
    private func moveAudio(of meeting: MeetingFolder, countedIn countedRoot: URL) -> MeetingAudioCleanup.Outcome {
        guard MeetingFolder.resolved(root()) == countedRoot, !isHandledHere(meeting) else { return .skipped }
        return MeetingAudioCleanup.move(meeting, in: countedRoot, trashItem: trashItem)
    }

    /// A job for `meeting` waits in the queue or runs.
    func hasJob(for meeting: MeetingFolder) -> Bool {
        current?.job.meeting == meeting || queue.contains { $0.meeting == meeting }
    }

    /// What to show for `meeting`: its job that waits or runs, or why its last job in this run of the
    /// app failed. Nil when there is nothing to show. `onMeetingsChanged` fires after each change.
    func jobStatus(for meeting: MeetingFolder) -> MeetingJobStatus? {
        if let current, current.job.meeting == meeting { return .running(current.activity) }
        if queue.contains(where: { $0.meeting == meeting }) { return .waiting }
        if case .failed(let message) = summaryResults[meeting] { return .failed(message) }
        return nil
    }

    var activeJobMeetings: Set<MeetingFolder> {
        var result = Set(queue.map(\.meeting))
        if let active = current?.job.meeting { result.insert(active) }
        return result
    }

    func typedNotes(for meeting: MeetingFolder) throws -> MeetingTypedNotesSession {
        if let session = notesSessions[meeting] { return session }
        let session = try MeetingTypedNotesSession(meeting: meeting)
        session.noteTime = { [weak self] in self?.recorder.noteTime(for: meeting) ?? .afterRecording }
        notesSessions[meeting] = session
        session.context = { [weak self] in self?.notesContext(for: meeting) ?? (.idle, .idle) }
        session.onSaved = { [weak self] in self?.notesSaved(for: meeting) }
        refreshNotesSessions()
        return session
    }

    var isBusy: Bool { current != nil || !queue.isEmpty || !awaitingNotes.isEmpty || hasUnsavedTypedNotes }

    var hasUnsavedTypedNotes: Bool { notesSessions.values.contains { $0.hasUnsavedChanges } }
    var unsavedNotesMeetings: [MeetingFolder] { notesSessions.values.filter(\.hasUnsavedChanges).map(\.meeting) }

    @discardableResult
    func closeTypedNotes(for meeting: MeetingFolder) -> Bool {
        guard let session = notesSessions[meeting], session.close() else { return false }
        notesSessions.removeValue(forKey: meeting)
        return true
    }

    /// Saves `image` into the active (recording or paused) meeting's `attachments/` folder
    /// and adds a timestamped image row to its `notes.md`. Returns `false` when idle or starting.
    @discardableResult
    func attachScreenshotToActiveMeeting(_ image: NSImage) throws -> Bool {
        guard recorder.phase.isCapturing, let meeting = recorder.activeMeeting else { return false }
        let screenshot = try MeetingScreenshot.encode(image)
        let wasOpen = notesSessions[meeting] != nil
        let session = try typedNotes(for: meeting)
        do {
            try session.appendScreenshot(screenshot, removeOnSaveFailure: !wasOpen)
        } catch {
            if !wasOpen {
                session.discardAndClose()
                notesSessions.removeValue(forKey: meeting)
            }
            throw error
        }
        if !wasOpen {
            _ = closeTypedNotes(for: meeting)
        }
        return true
    }

    func openCurrentTypedNotes() {
        if let meeting = recorder.activeMeeting { onOpenTypedNotes?(meeting) }
    }

    @objc private func writeNotesClicked() { openCurrentTypedNotes() }

    @objc private func showMeetingsClicked() { onShowMeetings?() }

    @objc private func nextMeetingClicked() {
        if let nextMeeting { onRecordOccurrence?(nextMeeting.occurrence) }
    }

    @objc private func latestNotesClicked() {
        if let meeting = listing.latestDone { onViewMeeting?(meeting) }
    }

    @objc private func recentNotesClicked(_ sender: NSMenuItem) {
        guard let meeting = sender.representedObject as? MeetingFolder else { return }
        onOpenTypedNotes?(meeting)
    }

    private func recordingEnded(_ recording: RecordedMeeting) {
        if notesSessions[recording.folder]?.hasUnsavedChanges == true {
            awaitingNotes.append(recording)
            refreshNotesSessions()
        } else {
            enqueue(.process(recording))
        }
    }

    private func notesSaved(for meeting: MeetingFolder) {
        let ready = awaitingNotes.filter { $0.folder == meeting }
        awaitingNotes.removeAll { $0.folder == meeting }
        for recording in ready { enqueue(.process(recording)) }
    }

    private func setSummaryResult(_ result: TypedNotesSummaryResult?, for meeting: MeetingFolder) {
        summaryResults[meeting] = result
        refreshNotesSessions()
    }

    private func notesContext(for meeting: MeetingFolder) -> (recordingPhase: RecorderPhase, summaryState: TypedNotesSummaryState) {
        let phase = recorder.activeMeeting == meeting ? recorder.phase : .idle
        if let current, current.job.meeting == meeting {
            return (phase, current.snapshot.map { .summarizing(snapshot: $0) } ?? .processing)
        }
        if queue.contains(where: { $0.meeting == meeting }) { return (phase, .queued) }
        if awaitingNotes.contains(where: { $0.folder == meeting }) { return (phase, .waitingForSave) }
        return (phase, summaryResults[meeting]?.state ?? .idle)
    }

    private func refreshNotesSessions() {
        for session in notesSessions.values { session.onChange?() }
    }

    /// The recording meeting stays even when its folder is not in the meetings folder now, because
    /// a change of the meetings folder moves no recording. The rest comes only from the last listing,
    /// so a deleted meeting or a meeting of the previous folder leaves at the next listing.
    var recentNotesMeetings: [MeetingFolder] {
        var seen = Set<MeetingFolder>()
        let meetings = [recorder.activeMeeting].compactMap { $0 } + listing.newest
        return Array(meetings.filter { seen.insert($0).inserted }.prefix(MeetingListing.newestLimit))
    }

    /// Changes the items of the one submenu, and only when they differ, because a listing can
    /// arrive while the menu is open.
    private func rebuildRecentNotesMenu() {
        let unsaved = unsavedNotesMeetings.filter { !recentNotesMeetings.contains($0) }.sorted { $0.name > $1.name }
        let entries = (recentNotesMeetings + unsaved).map { RecentNotes.Entry(meeting: $0, title: $0.title) }
        let recentNotes = RecentNotes(hidesTitles: hidesTitles, entries: entries)
        guard recentNotes != shownRecentNotes else { return }
        shownRecentNotes = recentNotes
        recentNotesMenu.removeAllItems()
        if !entries.isEmpty {
            if hidesTitles {
                recentNotesMenu.addItem(withTitle: "Titles hidden while screen sharing", action: nil, keyEquivalent: "")
            } else {
                entries.map(makeRecentNotesEntry).forEach(recentNotesMenu.addItem)
            }
            recentNotesMenu.addItem(.separator())
        }
        recentNotesMenu.addItem(openFolderItem)
    }

    private func makeRecentNotesEntry(_ entry: RecentNotes.Entry) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: #selector(recentNotesClicked(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = entry.meeting
        MeetingMenuText(title: entry.title, isHidden: hidesTitles, neutral: "") { $0 }.show(in: item)
        return item
    }

    private func updateLatestNotes() {
        let latest = listing.latestDone
        latestNotesHeader.isHidden = latest == nil
        latestNotesItem.isHidden = latest == nil
        guard let latest else { return }
        MeetingMenuText(title: latest.title, isHidden: hidesTitles, neutral: "Latest Notes · summary ready") { $0 }
            .show(in: latestNotesItem)
    }

    private func updateNextMeeting() {
        nextMeeting = recorder.phase != .idle ? nil
            : NextMeeting(in: upcomingOccurrences(), now: now(), calendar: calendar, locale: locale)
        nextMeetingItem.isHidden = nextMeeting == nil
        guard let nextMeeting else { return }
        nextMeeting.text(hidesTitle: hidesTitles).show(in: nextMeetingItem)
        // Without an action, the menu also keeps the row off when it validates its items again.
        nextMeetingItem.action = nextMeeting.canRecord ? #selector(nextMeetingClicked) : nil
        nextMeetingItem.isEnabled = nextMeeting.canRecord
    }

    /// Only a listing that just arrived may decide. The last listing can be older than the folder
    /// of a meeting whose result was set since, and would drop that result. A failure stays for every
    /// meeting until its next job, because `jobStatus(for:)` is the only place that tells it.
    private func pruneSummaryResults() {
        let retained = Set(recentNotesMeetings + Array(notesSessions.keys) + queue.map(\.meeting)
            + awaitingNotes.map(\.folder) + [current?.job.meeting].compactMap { $0 })
        summaryResults = summaryResults.filter { meeting, result in
            if case .failed = result { true } else { retained.contains(meeting) }
        }
    }

    @objc private func checkWordsClicked() {
        onCheckWords?(nil)
    }

    @objc private func openFolderClicked() {
        let root = root()
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        openURL(root)
    }

    func meetingsFolderChanged() {
        reloadFromDisk()
    }

    private func enqueue(_ job: Job) {
        guard !queue.contains(job), current?.job != job else { return }
        queue.append(job)
        refreshNotesSessions()
        updateMenu()
        onMeetingsChanged?()
        guard processingTask == nil else { return }
        processingTask = Task { [weak self] in await self?.processQueue() }
    }

    private func processQueue() async {
        _ = sleepPreventer.begin(reason: "\(Bundle.main.appName) is processing a meeting", keepDisplayAwake: false)
        defer { sleepPreventer.end() }
        while !queue.isEmpty, !Task.isCancelled {
            let job = queue.removeFirst()
            let engines = summaryEngines()
            let defaultStyle = summaryStyle()
            let language = summaryLanguage()
            let jobID = String(UUID().uuidString.prefix(6))
            let started = ContinuousClock.now
            let outcomeName: String
            var style = defaultStyle
            if case .updateSummary(_, let override?) = job { style = override }
            Log.meeting.notice("Job \(jobID, privacy: .public) started: \(job.kind, privacy: .public), style \(style.rawValue, privacy: .public), tools \(engines.map(\.logLabel).joined(separator: ", "), privacy: .public)")
            unwrittenFailures.remove(job.meeting)
            current = (job, "Processing", nil)
            refreshNotesSessions()
            onMeetingsChanged?()
            let summaryInput: (String) -> Void = { [weak self] notes in
                self?.current?.snapshot = notes
                self?.refreshNotesSessions()
            }
            switch job {
            case .process(let recording):
                let meeting = recording.folder
                let outcome = await processor.process(meeting, speakers: recording.speakers, engines: engines,
                                                       style: style, summaryLanguage: language,
                                                       summaryInput: summaryInput) { [weak self] progress in
                    self?.current?.activity = progress.title
                    self?.updateMenu()
                    self?.onMeetingsChanged?()
                }
                let snapshot = current?.snapshot
                current = nil
                outcomeName = outcome.logName
                switch outcome {
                case .failed, .summaryToolFailed:
                    if case .pending = meeting.stage() { unwrittenFailures.insert(meeting) }
                case .done, .noSpeech, .cancelled, .busy, .gone: break
                }
                switch outcome {
                case .done: setSummaryResult(snapshot.map { .updated(snapshot: $0) }, for: meeting)
                case .noSpeech: setSummaryResult(.updated(snapshot: ""), for: meeting)
                case .failed(let step, let message) where unwrittenFailures.contains(meeting):
                    // Nothing else shows the reason, because there is no error.md.
                    setSummaryResult(.failed("\(step.failureHeading). \(message) Use Retry Failed Meeting in the \(Bundle.main.appName) menu."), for: meeting)
                case .failed: setSummaryResult(.failed("Processing failed. Use Retry Failed Meeting in the \(Bundle.main.appName) menu."), for: meeting)
                case .summaryToolFailed(let failures):
                    let next = switch failures.nextStep {
                    case .installTool: "Install one, then use Retry Failed Meeting in the \(Bundle.main.appName) menu."
                    case .doFirst(let action): "\(action), then use Retry Failed Meeting in the \(Bundle.main.appName) menu."
                    case .retry: "Use Retry Failed Meeting in the \(Bundle.main.appName) menu."
                    }
                    setSummaryResult(.failed("\(failures.shortReason). \(next)"), for: meeting)
                case .busy, .gone: setSummaryResult(.failed("The meeting folder is unavailable or in use."), for: meeting)
                case .cancelled: setSummaryResult(nil, for: meeting)
                }
                report(outcome, for: meeting)
            case .updateNotes(let meeting):
                current?.activity = "Updating notes"
                updateMenu()
                let outcome = await processor.updateNotes(meeting, engines: engines, style: style,
                                                          summaryLanguage: language, summaryInput: summaryInput)
                let snapshot = current?.snapshot
                current = nil
                outcomeName = outcome.logName
                finishSummaryUpdate(outcome, for: meeting, snapshot: snapshot)
                report(outcome, for: meeting)
            case .updateSummary(let meeting, _):
                current?.activity = "Updating summary"
                updateMenu()
                let outcome = await processor.updateSummary(meeting, engines: engines, style: style,
                                                            summaryLanguage: language, summaryInput: summaryInput)
                let snapshot = current?.snapshot
                current = nil
                outcomeName = outcome.logName
                finishSummaryUpdate(outcome, for: meeting, snapshot: snapshot)
                reportSummaryUpdate(outcome, for: meeting)
            }
            Log.meeting.notice("Job \(jobID, privacy: .public) ended: \(outcomeName, privacy: .public) after \(started.duration(to: .now).components.seconds) s")
            onMeetingsChanged?()
        }
        processingTask = nil
        updateMenu()
        reloadFromDisk()
    }

    private func finishSummaryUpdate(_ outcome: NotesUpdateOutcome, for meeting: MeetingFolder, snapshot: String?) {
        switch outcome {
        case .updated: setSummaryResult(snapshot.map { .updated(snapshot: $0) }, for: meeting)
        case .cancelled: setSummaryResult(nil, for: meeting)
        case .busy: setSummaryResult(.failed("The meeting folder is in use. Try Update summary again."), for: meeting)
        case .notReady: setSummaryResult(.failed("The meeting is not ready, or its folder was moved or deleted."), for: meeting)
        case .knownWordsUnreadable:
            setSummaryResult(.failed("\(Bundle.main.appName) could not read your known-words list, so it did not change the notes. Check the file, then try again."), for: meeting)
        case .failed:
            setSummaryResult(.failed("The summary could not be updated. The previous summary is unchanged. Try again."), for: meeting)
        case .summaryToolFailed(let failures):
            let next = switch failures.nextStep {
            case .installTool: ""
            case .doFirst(let action): " \(action), then try again."
            case .retry: " Try again."
            }
            setSummaryResult(.failed("\(failures.shortReason). The previous summary is unchanged.\(next)"), for: meeting)
        }
    }

    private func report(_ outcome: MeetingOutcome, for meeting: MeetingFolder) {
        // The tool output stays in error.md; a notification is too short for it.
        switch outcome {
        case .done:
            switch wordsToCheck(meeting) {
            case 0:
                notifier.post(title: "Meeting Notes Ready", body: "\(meeting.title). Click to open the summary.",
                              onClick: .viewMeeting(meeting))
            case let open:
                notifier.post(title: "Meeting Notes Ready",
                              body: "\(meeting.title). \(Self.wordCount(open)). Click to check them.",
                              onClick: .checkWords(meeting))
            }
        case .failed(.transcribe, _):
            notifier.post(title: MeetingStep.transcribe.failureHeading,
                          body: "\(meeting.title). Choose Retry Failed Meeting in the \(Bundle.main.appName) menu to try again. Click to see what went wrong.",
                          onClick: .viewMeeting(meeting))
        case .failed(.summarize, _):
            notifier.post(title: MeetingStep.summarize.failureHeading,
                          body: "The transcript of \(meeting.title) is ready. Choose Retry Failed Meeting in the \(Bundle.main.appName) menu to try the summary again. Click to see what went wrong.",
                          onClick: .viewMeeting(meeting))
        case .summaryToolFailed(let failures):
            let next = switch failures.nextStep {
            case .installTool: "Click to see how to install one. Then choose Retry Failed Meeting in the \(Bundle.main.appName) menu."
            case .doFirst(let action): "\(action), then choose Retry Failed Meeting in the \(Bundle.main.appName) menu."
            case .retry: "Choose Retry Failed Meeting in the \(Bundle.main.appName) menu to try the summary again. Click to see what went wrong."
            }
            notifier.post(title: MeetingStep.summarize.failureHeading,
                          body: "The transcript of \(meeting.title) is ready. \(failures.shortReason). \(next)",
                          onClick: .viewMeeting(meeting))
        case .noSpeech:
            notifier.post(title: "No Speech Detected",
                          body: "\(meeting.title). The audio is in the meeting folder. Click to open it.",
                          onClick: .open(meeting.url))
        case .cancelled, .busy, .gone:
            break
        }
    }

    /// The review window said that a notification follows, so every outcome but a quit posts one.
    private func report(_ outcome: NotesUpdateOutcome, for meeting: MeetingFolder) {
        switch outcome {
        case .updated:
            notifier.post(title: "Notes Updated", body: "\(meeting.title). Click to open the summary.",
                          onClick: .viewMeeting(meeting))
        case .summaryToolFailed(let failures):
            // The offer of Update Notes goes away, because the transcript is new. Only the summary is old.
            notifier.post(title: "Notes Not Updated",
                          body: "\(meeting.title). \(failures.shortReason), so the summary did not change. The transcript has your answers. \(Self.updateSummaryHint(failures.nextStep))",
                          onClick: .viewMeeting(meeting))
        case .failed:
            // Update Notes, not Update Summary: here the transcript can still be the old one.
            notifier.post(title: "Notes Not Updated",
                          body: "\(meeting.title). Mysli could not update the notes, so the summary did not change. Choose Update Notes in the More menu to try again.",
                          onClick: .viewMeeting(meeting))
        case .knownWordsUnreadable:
            notifier.post(title: "Notes Not Updated",
                          body: "\(meeting.title). \(Bundle.main.appName) could not read your known-words list, so it did not change the notes. Check the file, then choose Update Notes in the More menu.",
                          onClick: .viewMeeting(meeting))
        case .busy:
            notifier.post(title: "Notes Not Updated",
                          body: "\(meeting.title). The meeting folder was in use, for example by another Mysli, so the notes did not change. Click to open the meeting, then choose Update Notes in the More menu.",
                          onClick: .viewMeeting(meeting))
        case .notReady:
            notifier.post(title: "Notes Not Updated",
                          body: "\(meeting.title). The meeting is not finished, or its folder was moved or deleted, so the notes did not change.",
                          onClick: nil)
        case .cancelled:
            break
        }
    }

    /// Only a failure posts one: after a success, the user already looks at the new summary.
    private func reportSummaryUpdate(_ outcome: NotesUpdateOutcome, for meeting: MeetingFolder) {
        let reason: String
        var click: NotificationClick? = .viewMeeting(meeting)
        switch outcome {
        case .updated, .cancelled: return
        case .summaryToolFailed(let failures):
            reason = "\(failures.shortReason), so the summary did not change. \(Self.updateSummaryHint(failures.nextStep))"
        case .failed, .knownWordsUnreadable:
            reason = "\(Bundle.main.appName) could not update the summary, so it did not change. \(Self.updateSummaryHint(.retry))"
        case .busy:
            reason = "The meeting folder was in use, for example by another \(Bundle.main.appName), so the summary did not change. \(Self.updateSummaryHint(.retry))"
        case .notReady:
            reason = "The meeting is not finished, or its folder was moved or deleted, so the summary did not change."
            click = nil
        }
        notifier.post(title: "Summary Not Updated", body: "\(meeting.title). \(reason)", onClick: click)
    }

    private static func updateSummaryHint(_ step: SummaryNextStep) -> String {
        switch step {
        case .installTool: "Install one, then choose Update Summary in the More menu."
        case .doFirst(let action): "\(action), then choose Update Summary in the More menu."
        case .retry: "Choose Update Summary in the More menu to try again."
        }
    }

    private var statusLine: String? {
        guard recorder.phase != .starting else { return "Starting Recording" }
        guard let recorded = recorder.recordedTime.map(RecordedTime.format) else { return nil }
        return recorder.phase == .paused ? "Paused · \(recorded)" : "● Recording · \(recorded)"
    }

    private func updateMenu() {
        let phase = recorder.phase
        let statusLine = statusLine
        statusLineItem.isHidden = statusLine == nil
        if let statusLine {
            MeetingMenuText(title: recorder.displayTitle, isHidden: hidesTitles, neutral: statusLine) {
                "\(statusLine) · \($0)"
            }.show(in: statusLineItem)
        }
        updateNextMeeting()
        recordItem.title = phase.isCapturing ? "Stop Recording Meeting" : "Start Recording Meeting"
        writeNotesItem.isHidden = !phase.isCapturing
        pauseItem.title = phase == .paused ? "Resume Recording" : "Pause Recording"
        showControlsItem.title = recorder.isControlsHidden ? "Show Meeting Controls" : "Hide Meeting Controls"
        for item in [pauseItem, showControlsItem, restorePositionItem, meterItem] { item.isHidden = !phase.isCapturing }
        reconcileMeterTimer()
        progressItem.isHidden = current == nil
        waitingItem.isHidden = current == nil || queue.isEmpty
        if let current {
            MeetingMenuText(title: current.job.meeting.title, isHidden: hidesTitles, neutral: current.activity) {
                "\(current.activity): \($0)"
            }.show(in: progressItem)
            waitingItem.title = queue.count == 1 ? "1 more meeting waiting" : "\(queue.count) more meetings waiting"
        }
    }

    private func reconcileMeterTimer() {
        let phase = recorder.phase
        guard menuIsOpen, phase.isCapturing else {
            meterTimer?.invalidate()
            meterTimer = nil
            if !phase.isCapturing { meterView.show(.silent) }
            return
        }
        refreshMeters()
        guard meterTimer == nil else { return }
        let timer = Timer(timeInterval: meterInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshMeters() }
        }
        // .common mode: the menu is open, and menu tracking does not fire default-mode timers.
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    private func refreshMeters() {
        guard menuIsOpen, let levels = recorder.audioLevels() else { return }
        meterView.show(levels)
    }

    /// Other processes can change failures and word reviews on disk. Only the newest request shows,
    /// so a listing that ends late, for example of the previous meetings folder, changes nothing.
    private func reloadFromDisk() {
        listingRequest += 1
        let request = listingRequest
        listMeetings(root()) { [weak self] listing in
            guard let self, request == listingRequest else { return }
            show(listing)
        }
    }

    private func show(_ listing: MeetingListing) {
        self.listing = listing
        pruneSummaryResults()
        updateLatestNotes()
        rebuildRecentNotesMenu()
        let failedCount = listing.failedCount + unwrittenFailures.count(where: canRetry)
        retryItem.isHidden = failedCount == 0
        retryItem.title = failedCount == 1 ? "Retry Failed Meeting" : "Retry \(failedCount) Failed Meetings"
        checkWordsItem.isHidden = listing.openQuestionCount == 0
        checkWordsItem.title = "Check Words (\(listing.openQuestionCount))…"
    }

    private static func wordCount(_ count: Int) -> String {
        count == 1 ? "1 word to check" : "\(count) words to check"
    }
}
