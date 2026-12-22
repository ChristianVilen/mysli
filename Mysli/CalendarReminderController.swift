import Foundation

/// Which events get a start offer, and when. Read from the saved preferences at each check.
private struct StartOfferRule {
    /// A start this far in the past still gets its offer or auto-record start, for a Mac that wakes late.
    static let grace: TimeInterval = 120
    let lead: TimeInterval
    let needsVideoLink: Bool

    init(_ settings: Settings) {
        lead = TimeInterval(settings.calendarReminderLeadMinutes * 60)
        needsVideoLink = settings.calendarRemindersNeedVideoLink
    }

    func wants(_ event: CalendarOccurrence) -> Bool {
        event.eligible && (event.videoLink || !needsVideoLink)
    }

    func offerTime(_ event: CalendarOccurrence) -> Date { event.start.addingTimeInterval(-lead) }

    func isDue(_ event: CalendarOccurrence, at now: Date) -> Bool {
        wants(event) && offerTime(event) <= now && event.start >= now.addingTimeInterval(-Self.grace)
            && event.end > now
    }
}

@MainActor
final class CalendarReminderController {
    enum Status: Equatable {
        case off, requestingAccess, ready, calendarAccessRequired, notificationsRequired, readFailed
        /// The last refresh could not show a due reminder. The next refresh tries again.
        case notificationFailed
    }

    private enum AccessMode {
        case inactive
        case scheduleOnly
        case remindersAndSchedule
    }

    private(set) var status: Status = .off
    var onStatusChange: (() -> Void)?
    private(set) var upcomingOccurrences: [CalendarOccurrence] = []
    var onUpcomingChange: (() -> Void)?
    var autoRecordIDs: Set<CalendarOccurrence.ID> { Set(autoRecord.keys) }
    /// Read-only lookup for prep notes before starting a recording.
    var prepNotesForEvent: ((CalendarOccurrence.ID) -> String?)?
    /// Called only after a recording session actually starts so failed starts never lose user drafts.
    var clearPrepNotes: ((CalendarOccurrence.ID) -> Void)?

    var calendarAccess: CalendarAccess { source.authorization }

    private let source: CalendarEventSource
    private let notifications: CalendarReminderNotifying
    private let recorder: CalendarReminderRecording
    private let driver: CalendarReminderDriving
    private let settings: Settings
    private let store: CalendarReminderStore
    private let notifier: Notifying
    private let now: () -> Date
    private let calendar: Calendar
    private struct Offer {
        enum Kind {
            case start(CalendarOccurrence)
            case end(CalendarOccurrence, session: UUID)
        }
        let token: UUID
        let kind: Kind
        var claimed = false
        var event: CalendarOccurrence {
            switch kind { case .start(let event), .end(let event, _): event }
        }
        var session: UUID? {
            switch kind { case .start: nil; case .end(_, let session): session }
        }
    }
    private enum EndReminder: Equatable { case waiting, offered(Date), continued }
    private struct Association {
        var event: CalendarOccurrence
        let session: UUID
        var endReminder: EndReminder = .waiting
    }
    private enum RecordingLink {
        case validating(CalendarOccurrence, session: UUID), associated(Association)
        var event: CalendarOccurrence {
            switch self { case .validating(let event, _): event; case .associated(let link): link.event }
        }
        var session: UUID {
            switch self { case .validating(_, let session): session; case .associated(let link): link.session }
        }
    }
    private var offer: Offer?
    private var recordingLink: RecordingLink?
    private var remindersEnabled = false
    private var isShutDown = false
    private var isWatching = false
    private var generation = UUID()
    private var permissionRequest: UUID?
    private var worker: Task<Void, Never>?
    private var workerID: UUID?
    private var refreshRevision = 0
    private var dirty = false
    private var unshownEvents: Set<CalendarOccurrence.ID> = []
    private var lastEvents: [CalendarOccurrence] = []
    private struct AutoRecord {
        /// Last known, to drop it after the event.
        var end: Date?
        /// The event started while another recording ran, and the user got a notification about it.
        /// It starts when the recorder is free, however late that is.
        var waitsForRecorder = false
    }
    private enum AutoRecordSkip: String {
        case notEligible, tooLate, ended, recorderBusy, oneRecordingForBoth
    }
    /// The occurrences that the user opted into auto-record.
    private var autoRecord: [CalendarOccurrence.ID: AutoRecord] = [:]
    /// Its recording is starting, so it is not a second meeting that waits for the recorder.
    private var startingEventID: CalendarOccurrence.ID?
    private var loggedReadFailure = false
    /// A start without an event links an event that starts this soon.
    private static let manualStartLead: TimeInterval = 300

    private var scheduleActive: Bool {
        !isShutDown && settings.meetingsEnabled && source.authorization == .full
    }

    private var shouldRun: Bool {
        remindersEnabled || scheduleActive
    }

    init(source: CalendarEventSource, notifications: CalendarReminderNotifying,
         recorder: CalendarReminderRecording, driver: CalendarReminderDriving,
         settings: Settings, store: CalendarReminderStore, notifier: Notifying,
         now: @escaping () -> Date = Date.init,
         calendar: Calendar = .autoupdatingCurrent) {
        self.source = source
        self.notifications = notifications
        self.recorder = recorder
        self.driver = driver
        self.settings = settings
        self.store = store
        self.notifier = notifier
        self.now = now
        self.calendar = calendar
    }

    func setEnabled(_ enabled: Bool) async {
        isShutDown = false
        let enabled = enabled && settings.meetingsEnabled
        settings.calendarRecordingRemindersEnabled = enabled
        reset(keepSchedule: settings.meetingsEnabled && source.authorization == .full)
        remindersEnabled = enabled
        guard enabled else {
            setStatus(.off)
            if scheduleActive {
                watch()
                rescheduleDriver(canPostReminders: false)
            } else {
                clearScheduleIfNeeded(clearAutoRecord: !settings.meetingsEnabled)
            }
            return
        }
        let stamp = generation
        permissionRequest = stamp
        defer { if permissionRequest == stamp { permissionRequest = nil } }
        setStatus(.requestingAccess)
        _ = await source.requestAccess()
        guard valid(stamp) else { return }
        guard source.authorization == .full else {
            watch()
            clearScheduleIfNeeded(stopDriver: false)
            setStatus(.calendarAccessRequired)
            return
        }
        _ = await notifications.requestAccess()
        guard valid(stamp) else { return }
        permissionRequest = nil
        await activate()
    }

    func resume() async {
        isShutDown = false
        reset(keepSchedule: false)
        remindersEnabled = settings.meetingsEnabled && settings.calendarRecordingRemindersEnabled
        if remindersEnabled {
            await activate()
            return
        }
        setStatus(.off)
        guard scheduleActive else {
            clearScheduleIfNeeded(clearAutoRecord: !settings.meetingsEnabled)
            return
        }
        watch()
        await refresh()
    }

    private func activate() async {
        watch()
        await refresh()
    }

    private func watch() {
        isWatching = true
        driver.start { [weak self] in
            guard let self else { return }
            Task { await self.refresh() }
        }
    }

    func refresh() async {
        guard !isShutDown, permissionRequest == nil else { return }
        if !remindersEnabled {
            guard scheduleActive else {
                clearScheduleIfNeeded(clearAutoRecord: !settings.meetingsEnabled)
                return
            }
            if !isWatching { watch() }
        }
        refreshRevision += 1
        dirty = true
        if let worker { await worker.value; return }
        let id = UUID()
        workerID = id
        let task = Task { [weak self] in
            guard let self else { return }
            while self.workerID == id && self.dirty && self.shouldRun {
                self.dirty = false
                await self.reconcile()
            }
            if self.workerID == id {
                self.worker = nil
                self.workerID = nil
            }
        }
        worker = task
        await task.value
    }

    func isAutoRecordEnabled(for id: CalendarOccurrence.ID) -> Bool {
        autoRecord[id] != nil
    }

    func setAutoRecord(_ enabled: Bool, for id: CalendarOccurrence.ID) {
        let changed: Bool
        if enabled {
            changed = autoRecord[id] == nil
            if changed {
                autoRecord[id] = AutoRecord(end: lastEvents.first(where: { $0.id == id })?.end)
                notifier.requestPermission()
            }
        } else {
            changed = autoRecord.removeValue(forKey: id) != nil
        }
        guard changed else { return }
        Log.meeting.notice("Auto-record turned \(enabled ? "on" : "off", privacy: .public) for one event.")
        if enabled, scheduleActive, !isWatching {
            watch()
        }
        rescheduleDriver()
        onUpcomingChange?()
    }

    /// For a start that names no event. Returns false, and starts nothing, unless exactly one event
    /// runs now or starts soon. It uses the events of the last refresh, so a start never waits for the
    /// calendar, and it never asks for access.
    func startRecordingForRunningEvent(source: RecordingCommandSource) async -> Bool {
        guard scheduleActive, recorder.activeSessionID == nil else { return false }
        let current = now()
        let running = lastEvents.filter {
            $0.eligible && $0.start <= current.addingTimeInterval(Self.manualStartLead) && $0.end > current
        }
        guard running.count == 1 else { return false }
        _ = await startRecording(for: running[0], source: source)
        return true
    }

    func startRecording(for event: CalendarOccurrence, initialNotes: String? = nil,
                        source: RecordingCommandSource = .home) async -> UUID? {
        guard recorder.activeSessionID == nil else { return nil }
        let stamp = generation
        let session = await beginRecording(
            for: event,
            initialNotes: initialNotes,
            consumeReminder: remindersEnabled,
            source: source,
            stamp: stamp
        )
        if let session, case .associated(let link) = recordingLink, link.session == session {
            await refresh()
        }
        return session
    }

    private func reconcile() async {
        let stamp = generation
        guard !isShutDown else { return }
        let mode = await resolveAccess(stamp: stamp, allowScheduleWithoutNotifications: true)
        guard mode != .inactive else { return }
        let canPostReminders = (mode == .remindersAndSchedule)
        let activeStamp = generation
        let revision = refreshRevision

        do {
            let date = now()
            let queryEnd = max(date.addingTimeInterval(86_400), upcomingCutoff(for: date))
            let events = try await source.occurrences(from: date.addingTimeInterval(-StartOfferRule.grace),
                                                      to: queryEnd)
            guard await checkStillActive(stamp: activeStamp, revision: revision,
                                         requireNotifications: canPostReminders) else { return }
            var associatedEvent: CalendarOccurrence?
            if let event = recordingLink?.event {
                associatedEvent = try await source.occurrence(id: event.id)
                guard await checkStillActive(stamp: activeStamp, revision: revision,
                                             requireNotifications: canPostReminders) else { return }
            }

            loggedReadFailure = false
            let current = now()
            updateSchedule(from: events, at: current)
            reconcileRecorder()
            if case .validating(let event, _) = recordingLink, associatedEvent != event {
                recordingLink = nil
            }
            if case .associated(var link) = recordingLink {
                if let event = associatedEvent, event.eligible {
                    link.event = event
                    recordingLink = .associated(link)
                } else {
                    recordingLink = nil
                }
            }

            if let autoEvent = dueAutoRecordEvent(in: events, at: current) {
                clearAutoRecord(autoEvent.id)
                invalidate { $0.session == nil }
                _ = await beginRecording(
                    for: autoEvent,
                    initialNotes: nil,
                    consumeReminder: false,
                    source: .autoRecord,
                    stamp: activeStamp
                )
                guard !isShutDown, generation == activeStamp else { return }
                if revision != refreshRevision {
                    dirty = true
                    return
                }
            }

            guard canPostReminders else {
                rescheduleDriver(canPostReminders: false)
                return
            }

            // An end reminder retries for the linked event, which can be outside `events`.
            unshownEvents.formIntersection(events.map(\.id) + [associatedEvent?.id].compactMap { $0 })
            let rule = StartOfferRule(settings)
            invalidate { item in
                switch item.kind {
                case .end(let event, let session):
                    guard case .associated(let link) = recordingLink else { return true }
                    return link.session != session || link.event != event
                        || link.endReminder == .continued || event.end > current
                case .start(let event):
                    return recorder.activeSessionID != nil || event.end <= current
                        // The fresh copy decides, because the offer holds the link fact from when it was posted.
                        || !events.contains { $0 == event && rule.wants($0) }
                }
            }
            let consumed = store.consumed(at: current)
            let due = events.filter { rule.isDue($0, at: current) && !consumed.contains($0.id) }
                .sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
            let offered = recorder.activeSessionID == nil && offer == nil ? due.first : nil
            store.consume(due.filter { $0.id != offered?.id } + events.filter { consumed.contains($0.id) }, at: current)
            var allShown = true
            if let offered {
                // A reminder that could not be shown stays due, so the next refresh tries it again.
                allShown = await post(.start(offered))
                if allShown { store.consume([offered], at: current) }
            }
            guard await checkStillActive(stamp: activeStamp, revision: revision, requireNotifications: true) else { return }
            if case .associated(var link) = recordingLink, link.endReminder != .continued,
               link.endReminder != .offered(link.event.end), link.event.end <= now(), offer == nil {
                link.endReminder = .offered(link.event.end)
                recordingLink = .associated(link)
                let shown = await post(.end(link.event, session: link.session))
                if !shown, case .associated(var currentLink) = recordingLink, currentLink.session == link.session,
                   currentLink.endReminder == link.endReminder {
                    currentLink.endReminder = .waiting
                    recordingLink = .associated(currentLink)
                }
                allShown = allShown && shown
            }
            guard valid(activeStamp), revision == refreshRevision else { return }
            rescheduleDriver(canPostReminders: true)
            setStatus(allShown ? .ready : .notificationFailed)
        } catch {
            guard !isShutDown, generation == activeStamp, revision == refreshRevision else { return }
            logReadFailure(error)
            if case .validating = recordingLink { recordingLink = nil }
            if canPostReminders {
                invalidate { _ in true }
                driver.schedule(at: nil)
                setStatus(.readFailed)
            } else {
                driver.schedule(at: nil)
            }
        }
    }

    /// Once until a read works again, because each refresh tries again.
    private func logReadFailure(_ error: any Error) {
        guard !loggedReadFailure else { return }
        loggedReadFailure = true
        Log.meeting.error("Could not read the calendar: \(ErrorTag(error))")
    }

    private func resolveAccess(stamp: UUID, allowScheduleWithoutNotifications: Bool) async -> AccessMode {
        guard !isShutDown, generation == stamp else { return .inactive }
        if !remindersEnabled {
            guard scheduleActive else {
                clearScheduleIfNeeded(clearAutoRecord: !settings.meetingsEnabled)
                return .inactive
            }
            return .scheduleOnly
        }
        guard settings.meetingsEnabled else { return .inactive }
        if source.authorization != .full {
            transitionToMissingAccess(.calendarAccessRequired)
            clearScheduleIfNeeded(stopDriver: false)
            return .inactive
        }
        let granted = await notifications.authorizationGranted()
        guard valid(stamp) else { return .inactive }
        if source.authorization != .full {
            transitionToMissingAccess(.calendarAccessRequired)
            clearScheduleIfNeeded(stopDriver: false)
            return .inactive
        }
        if !granted {
            transitionToMissingAccess(.notificationsRequired)
            return allowScheduleWithoutNotifications ? .scheduleOnly : .inactive
        }
        return .remindersAndSchedule
    }

    private func checkStillActive(stamp: UUID, revision: Int, requireNotifications: Bool) async -> Bool {
        guard !isShutDown, generation == stamp, revision == refreshRevision, settings.meetingsEnabled else {
            return false
        }
        let mode = await resolveAccess(stamp: stamp, allowScheduleWithoutNotifications: !requireNotifications)
        guard !isShutDown, generation == stamp, revision == refreshRevision else { return false }
        return requireNotifications ? mode == .remindersAndSchedule : mode != .inactive
    }

    private func transitionToMissingAccess(_ newStatus: Status) {
        let wasAlreadyMissing = (status == newStatus)
        if !wasAlreadyMissing {
            generation = UUID()
            recordingLink = nil
            invalidate { _ in true }
            driver.schedule(at: nil)
            setStatus(newStatus)
        } else {
            invalidate { _ in true }
        }
    }

    /// Starts recording for `event`, clears any stored prep draft and auto-record opt-in only after
    /// the recorder accepts the session, and validates/links the occurrence for end-of-meeting reminders.
    private func beginRecording(for event: CalendarOccurrence,
                                initialNotes: String?,
                                consumeReminder: Bool,
                                source commandSource: RecordingCommandSource,
                                stamp: UUID) async -> UUID? {
        let notes = initialNotes ?? prepNotesForEvent?(event.id)
        startingEventID = event.id
        let session = await recorder.startRecording(title: event.displayTitle,
                                                    seriesID: event.seriesID,
                                                    initialNotes: notes,
                                                    source: commandSource)
        startingEventID = nil
        guard let session else { return nil }
        clearPrepNotes?(event.id)
        clearAutoRecord(event.id)
        guard recorder.activeSessionID == session else { return nil }
        reconcileRecorder()
        guard !isShutDown, generation == stamp, settings.meetingsEnabled,
              source.authorization == .full else { return session }
        if consumeReminder {
            store.consume([event], at: now())
        }
        await associateRecording(event: event, session: session, stamp: stamp)
        return session
    }

    private func clearAutoRecord(_ id: CalendarOccurrence.ID) {
        guard autoRecord.removeValue(forKey: id) != nil else { return }
        onUpcomingChange?()
    }

    private func skipAutoRecord(_ id: CalendarOccurrence.ID, because reason: AutoRecordSkip) {
        Log.meeting.notice("Auto-record skipped an event: \(reason.rawValue, privacy: .public)")
        clearAutoRecord(id)
    }

    private func upcomingCutoff(for date: Date) -> Date {
        let startOfToday = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? date.addingTimeInterval(86_400)
    }

    private func updateSchedule(from events: [CalendarOccurrence], at current: Date) {
        lastEvents = events
        for event in events where autoRecord[event.id] != nil {
            autoRecord[event.id]?.end = event.end
        }
        let cutoff = upcomingCutoff(for: current)
        let nextUpcoming = events
            .filter { $0.eligible && $0.end > current && $0.start < cutoff }
            .sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
        let changed = upcomingDiffers(upcomingOccurrences, nextUpcoming)
        upcomingOccurrences = nextUpcoming
        if changed { onUpcomingChange?() }
        for (id, entry) in autoRecord {
            if let end = entry.end, end <= current {
                skipAutoRecord(id, because: entry.waitsForRecorder ? .recorderBusy : .ended)
            }
        }
    }

    /// The event to record now. Never stops a recording that runs: a due event waits for its end,
    /// and the user gets one notification about that.
    private func dueAutoRecordEvent(in events: [CalendarOccurrence], at current: Date) -> CalendarOccurrence? {
        let running = events
            .filter { autoRecord[$0.id] != nil && $0.start <= current && $0.end > current && $0.id != startingEventID }
            .sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
        for event in running {
            let waits = autoRecord[event.id]?.waitsForRecorder == true
            if !event.eligible {
                skipAutoRecord(event.id, because: .notEligible)
            } else if !waits, event.start < current.addingTimeInterval(-StartOfferRule.grace) {
                skipAutoRecord(event.id, because: .tooLate)
            } else if recorder.activeSessionID == nil {
                return event
            } else if !waits {
                autoRecord[event.id]?.waitsForRecorder = true
                Log.meeting.notice("Auto-record waits: another recording runs.")
                let app = Bundle.main.appName
                notifier.post(title: event.displayTitle,
                              body: "This meeting has started. \(app) still records the other one. When that recording stops, \(app) records this meeting.",
                              onClick: nil)
            }
        }
        return nil
    }

    private func associateRecording(event: CalendarOccurrence, session: UUID, stamp: UUID) async {
        guard !isShutDown, generation == stamp, settings.meetingsEnabled,
              source.authorization == .full, recorder.activeSessionID == session else { return }
        recordingLink = .validating(event, session: session)
        defer {
            if case .validating(_, let pending) = recordingLink, pending == session {
                recordingLink = nil
            }
        }
        guard let fresh = try? await source.occurrence(id: event.id),
              !isShutDown, generation == stamp, settings.meetingsEnabled,
              source.authorization == .full, recorder.activeSessionID == session,
              case .validating(_, let pending) = recordingLink, pending == session,
              fresh == event, fresh.eligible else { return }
        recordingLink = .associated(Association(event: event, session: session))
    }

    private func rescheduleDriver(canPostReminders: Bool? = nil) {
        guard isWatching, !isShutDown else { return }
        let includeReminders = canPostReminders
            ?? (remindersEnabled && status != .calendarAccessRequired && status != .notificationsRequired)
        let current = now()
        var dates: [Date] = []
        if includeReminders {
            let rule = StartOfferRule(settings)
            let linkedID = recordingLink?.event.id
            dates.append(contentsOf: lastEvents
                .filter { $0.id != linkedID && rule.wants($0) }
                .map(rule.offerTime)
                .filter { $0 > current })
            if case .associated(let link) = recordingLink, link.endReminder != .continued, link.event.end > current {
                dates.append(link.event.end)
            }
            if let offerEnd = offer.flatMap({ $0.session == nil ? $0.event.end : nil }) {
                dates.append(offerEnd)
            }
        }
        dates.append(contentsOf: lastEvents
            .filter { autoRecord[$0.id] != nil && $0.eligible && $0.start > current }
            .map(\.start))
        dates.append(contentsOf: upcomingOccurrences.map(\.end).filter { $0 > current })
        driver.schedule(at: dates.min())
    }

    private func upcomingDiffers(_ lhs: [CalendarOccurrence], _ rhs: [CalendarOccurrence]) -> Bool {
        lhs != rhs || zip(lhs, rhs).contains { $0.videoLink != $1.videoLink || $0.seriesID != $1.seriesID }
    }

    private func clearScheduleIfNeeded(clearAutoRecord: Bool = false, stopDriver: Bool = true) {
        let hadUpcoming = !upcomingOccurrences.isEmpty
        let hadAuto = clearAutoRecord && !autoRecord.isEmpty
        upcomingOccurrences = []
        lastEvents = []
        if clearAutoRecord {
            autoRecord = [:]
        }
        if stopDriver {
            driver.stop()
            isWatching = false
        } else if isWatching {
            driver.schedule(at: nil)
        }
        if hadUpcoming || hadAuto { onUpcomingChange?() }
    }

    /// False when the notification center refused the reminder. The refusal is logged once for
    /// each event, because the next refresh tries again.
    private func post(_ kind: Offer.Kind) async -> Bool {
        let token = UUID()
        let item = Offer(token: token, kind: kind)
        offer = item
        let reminderKind: CalendarReminder.Kind
        switch kind {
        case .start(let event):
            let wait = event.start.timeIntervalSince(now())
            reminderKind = .start(minutesUntilStart: max(0, Int((wait / 60).rounded(.up))))
        case .end: reminderKind = .end
        }
        do {
            try await notifications.add(CalendarReminder(token: token, kind: reminderKind,
                                                         title: item.event.displayTitle))
            unshownEvents.remove(item.event.id)
            return true
        } catch {
            if offer?.token == token { offer = nil }
            if unshownEvents.insert(item.event.id).inserted {
                Log.meeting.error("Could not show a calendar reminder (code \((error as NSError).code)): \(error.localizedDescription)")
            }
            return false
        }
    }

    func recorderDidChange() {
        reconcileRecorder()
        guard shouldRun else { return }
        Task { await self.refresh() }
    }

    private func reconcileRecorder() {
        if recordingLink?.session != recorder.activeSessionID { recordingLink = nil }
        invalidate { item in
            item.session.map { $0 != recorder.activeSessionID } ?? (recorder.activeSessionID != nil)
        }
    }

    func shutDown() {
        isShutDown = true
        remindersEnabled = false
        reset(keepSchedule: false)
        clearScheduleIfNeeded(clearAutoRecord: true)
        setStatus(.off)
    }

    private func reset(keepSchedule: Bool) {
        generation = UUID()
        permissionRequest = nil
        refreshRevision += 1
        dirty = false
        worker = nil
        workerID = nil
        recordingLink = nil
        invalidate { _ in true }
        driver.stop()
        isWatching = false
        if !keepSchedule {
            lastEvents = []
        }
    }

    private func valid(_ stamp: UUID) -> Bool { !isShutDown && remindersEnabled && generation == stamp }

    private func setStatus(_ value: Status) {
        guard status != value else { return }
        status = value
        onStatusChange?()
    }

    private func invalidate(where predicate: (Offer) -> Bool) {
        guard let offer, predicate(offer) else { return }
        self.offer = nil
        notifications.cancel(tokens: [offer.token])
    }

    func handle(_ action: CalendarReminderAction, token: UUID) async {
        let stamp = generation
        guard remindersEnabled, var item = offer, item.token == token, !item.claimed else { return }
        item.claimed = true
        offer = item
        notifications.cancel(tokens: [token])
        guard await resolveAccess(stamp: stamp, allowScheduleWithoutNotifications: false) == .remindersAndSchedule,
              offer?.token == token else { return }
        do {
            let event = try await source.occurrence(id: item.event.id)
            guard await resolveAccess(stamp: stamp, allowScheduleWithoutNotifications: false) == .remindersAndSchedule,
                  offer?.token == token else { return }
            offer = nil
            guard let event, event == item.event, item.event.eligible else { return }
            switch item.kind {
            case .end(_, let session):
                guard case .associated(var link) = recordingLink, link.session == session,
                      recorder.activeSessionID == session, item.event.end <= now(),
                      link.endReminder != .continued else { return }
                switch action {
                case .stop: recorder.stopRecording(ifSession: session); reconcileRecorder()
                case .continueRecording:
                    link.endReminder = .continued
                    recordingLink = .associated(link)
                    // The user keeps one recording for this meeting and the next one.
                    for (id, entry) in autoRecord where entry.waitsForRecorder {
                        skipAutoRecord(id, because: .oneRecordingForBoth)
                    }
                case .showControls: recorder.showControls()
                default: break
                }
            case .start:
                // No start-time check: an early reminder records at once, and a moved event has
                // already failed the comparison above. The rule checks the video link, which that
                // comparison leaves out.
                guard action == .start, StartOfferRule(settings).wants(event), item.event.end > now(),
                      recorder.activeSessionID == nil else { return }
                guard let session = await beginRecording(
                    for: item.event,
                    initialNotes: nil,
                    consumeReminder: false,
                    source: .reminder,
                    stamp: stamp
                ) else { return }
                guard await resolveAccess(stamp: stamp, allowScheduleWithoutNotifications: false) == .remindersAndSchedule,
                      case .associated(let link) = recordingLink, link.session == session else { return }
                await refresh()
            }
        } catch {
            guard valid(stamp) else { return }
            logReadFailure(error)
            invalidate { _ in true }
            setStatus(.readFailed)
        }
    }
}
