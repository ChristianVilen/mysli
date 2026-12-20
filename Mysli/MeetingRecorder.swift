import Cocoa
import os

enum RecorderPhase: Equatable {
    case idle
    case starting
    case recording
    case paused

    /// The stream runs and the folder lock is held.
    var isCapturing: Bool { self == .recording || self == .paused }

    /// For the status item's accessibility label and tooltip. Nil when there is nothing to say.
    var statusDescription: String? {
        switch self {
        case .recording: return "recording meeting"
        case .paused: return "recording paused"
        case .idle, .starting: return nil
        }
    }

    var recordingMark: RecordingMark? {
        switch self {
        case .recording: return .recording
        case .paused: return .paused
        case .idle, .starting: return nil
        }
    }
}

/// Built on demand from recorder state; the panel keeps no copy.
struct MeetingControls: Equatable {
    enum Status: Equatable {
        case starting
        case recording
        case paused
        case saved
        case interrupted(reason: String)
    }

    let status: Status
    /// Recorded seconds. Nil outside a meeting.
    let recordedTime: TimeInterval?
}

/// One-shot requests from the recorder to the panel, for things that are not state.
enum MeetingControlsRequest: Equatable {
    /// Show Meeting Controls: make the panel key, so Tab reaches its buttons.
    case focus
    case restoreDefaultPosition
}

@MainActor
final class MeetingRecorder {
    private enum State {
        /// `notice` is what the panel says about the meeting that just ended, until it closes.
        case idle(notice: EndNotice?)
        case starting(Session, folder: MeetingFolder?)
        case active(ActiveMeeting)

        var phase: RecorderPhase {
            switch self {
            case .idle: return .idle
            case .starting: return .starting
            case .active(let meeting): return meeting.state.clock.isPaused ? .paused : .recording
            }
        }

        var isControlsHidden: Bool {
            guard case .active(let meeting) = self else { return false }
            return meeting.state.isHidden
        }
    }

    private enum EndNotice {
        case saved(MeetingFolder)
        /// Stays until the user closes it, so the end of a recording is never missed.
        case interrupted(reason: String)
    }

    private struct Session {
        let id: UUID
        let title: String?
        let seriesID: String?
    }

    /// Dropped at Stop, interruption, or quit to release the folder lock and all live state.
    private struct ActiveMeeting {
        struct State: Equatable {
            enum Sharing: Equatable {
                case none
                case hiding
                case shownByUser
            }

            /// The only clock that changes. `handle` gets a copy after each change.
            var clock: RecordingClock
            var live = LiveTranscript()
            var liveEngine: LiveEngine?
            var isUserHidden = false
            var sharing: Sharing = .none

            var isHidden: Bool { isUserHidden || sharing == .hiding }
        }

        let session: Session
        let folder: MeetingFolder
        let lock: FileLock
        let handle: ActiveRecording
        let liveTask: Task<Void, Never>?
        let language: MeetingLanguage
        let isAutomaticLiveLanguage: Bool
        let liveLanguageOverride: OSAllocatedUnfairLock<String?>
        let speakers: TeamsSpeakerRecording?
        let early: EarlyTranscriptWorker?
        var state: State

        /// Before the lock goes and before the folder goes to the processor: the early worker
        /// writes into the folder under `lock`.
        @MainActor
        func endBackgroundWork() {
            liveTask?.cancel()
            early?.cancel()
        }
    }

    private let permissions: PermissionsManager
    private let root: () -> URL
    private let language: () -> MeetingLanguage
    private let capture: MeetingAudioCapturing
    private let liveTranscriber: LiveTranscribing
    private let automaticLiveTranscriber: (any AutomaticLiveTranscribing)?
    private let teamsSpeakerNamesEnabled: () -> Bool
    private let teamsSpeakerObserver: any TeamsSpeakerObserving
    private let notifier: Notifying
    private let sleepPreventer: SleepPreventing
    /// Returns true when the user chose Open Permissions.
    private let alertStartFailure: @MainActor (_ reason: String, _ offersPermissions: Bool) -> Bool
    private let now: () -> Date
    private let hostNow: () -> HostTime
    private let closeSavedNoticeLater: @MainActor (@escaping @MainActor () -> Void) -> Void
    private let displayTickInterval: TimeInterval
    /// Nil: the recording gets no early transcript.
    private let earlyTranscript: (@MainActor (MeetingFolder, MeetingLanguage) -> EarlyTranscriptWorker)?
    private let log: Log

    private static let sleepAssertionReason = "Mysli Meeting Recording"

    private var state: State = .idle(notice: nil) {
        didSet {
            // Within Starting only the folder changes, and no callback needs to hear of that.
            if case .starting = oldValue, case .starting = state { return }
            reconcileDisplayTimer()
            if oldValue.phase != state.phase {
                reconcileSleepAssertion()
                // Before `onControlsChange`: `onChange` reaches `MeetingNotesHosting`, which must move
                // the last meeting's notes out of the panel before the panel draws the new recording.
                onChange?()
            }
            onControlsChange?()
        }
    }
    /// Runs only while recording; the displayed time stops while paused.
    private var displayTimer: Timer?

    /// Fires on every change of `phase`, Starting and quit included: what the menu and the
    /// status icon show. The menu reads the recorded time at each tick.
    var onChange: (() -> Void)?
    var onShowPermissions: (() -> Void)?
    /// A meeting stopped or was interrupted, so its notes can be made. A quit leaves the meeting
    /// for the next launch and calls nothing.
    var onEnded: ((RecordedMeeting) -> Void)?
    /// The meeting controls panel: anything it draws changed.
    var onControlsChange: (@MainActor () -> Void)?
    var onControlsRequest: (@MainActor (MeetingControlsRequest) -> Void)?

    var phase: RecorderPhase { state.phase }
    var isControlsHidden: Bool { state.isControlsHidden }
    var activeMeeting: MeetingFolder? {
        guard case .active(let meeting) = state else { return nil }
        return meeting.folder
    }
    /// The folder of a recording that has not started yet. The capture makes its track files before
    /// the meeting is active.
    var startingMeeting: MeetingFolder? {
        guard case .starting(_, let folder) = state else { return nil }
        return folder
    }
    var activeSessionID: UUID? {
        switch state {
        case .idle: return nil
        case .starting(let session, _): return session.id
        case .active(let meeting): return meeting.session.id
        }
    }

    var displayTitle: String? {
        switch state {
        case .idle: return nil
        case .starting(let session, _): return session.title
        case .active(let meeting): return meeting.session.title
        }
    }

    func stopRecording(ifSession session: UUID) {
        guard activeSessionID == session else { return }
        stopRecording()
    }

    /// Nil outside a meeting. It stands still while paused.
    var recordedTime: TimeInterval? {
        guard case .active(let meeting) = state else { return nil }
        return meeting.state.clock.recordedTime(at: hostNow())
    }

    /// The meeting language at the start of the active recording. A change in Settings applies to the next one.
    var activeLanguage: MeetingLanguage? {
        guard case .active(let meeting) = state else { return nil }
        return meeting.language
    }

    /// True when the active recording started in Automatic language mode and supports live override.
    var isAutomaticLiveLanguage: Bool {
        guard case .active(let meeting) = state else { return false }
        return meeting.isAutomaticLiveLanguage
    }

    /// True when Apple Speech drives the live transcript of the active recording.
    var usesAppleLiveTranscript: Bool {
        guard case .active(let meeting) = state else { return false }
        return meeting.state.liveEngine == .apple
    }

    /// Current live-only language override (Whisper code such as `"fi"`), or `nil` for Automatic.
    var liveLanguageOverride: String? {
        guard case .active(let meeting) = state else { return nil }
        return meeting.liveLanguageOverride.withLock { $0 }
    }

    /// Pins or clears the live transcript language for the active recording only.
    func setLiveLanguageOverride(_ code: String?) {
        guard case .active(let meeting) = state, meeting.isAutomaticLiveLanguage else { return }
        let normalized = code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let next = (normalized?.isEmpty == false) ? normalized : nil
        let changed = meeting.liveLanguageOverride.withLock { current -> Bool in
            guard current != next else { return false }
            current = next
            return true
        }
        if changed {
            log.notice("Live language pin changed: \(next ?? "auto", privacy: .public)")
            onControlsChange?()
        }
    }

    /// Built only when a caller needs it. Available even when the controls are hidden.
    var livePreview: LivePreview? {
        guard case .active(let meeting) = state else { return nil }
        let clock = meeting.state.clock
        let transcript = meeting.state.live
        return meeting.speakers?.preview(transcript, on: clock) ?? transcript.preview(on: clock)
    }

    func noteTime(for folder: MeetingFolder) -> MeetingNoteTime {
        guard case .active(let meeting) = state, meeting.folder == folder else { return .afterRecording }
        return .recording(meeting.state.clock.notePosition(at: hostNow()))
    }

    /// Nil when the panel is off screen.
    var controls: MeetingControls? {
        let status: MeetingControls.Status
        switch state {
        case .idle(nil):
            return nil
        case .idle(.saved?):
            status = .saved
        case .idle(.interrupted(let reason)?):
            status = .interrupted(reason: reason)
        case .starting:
            status = .starting
        case .active(let meeting):
            let current = meeting.state
            guard !current.isHidden else { return nil }
            return MeetingControls(status: current.clock.isPaused ? .paused : .recording,
                                   recordedTime: current.clock.recordedTime(at: hostNow()))
        }
        return MeetingControls(status: status, recordedTime: nil)
    }

    init(permissions: PermissionsManager,
         root: @escaping () -> URL,
         language: @escaping () -> MeetingLanguage = { .default },
         capture: MeetingAudioCapturing = ScreenCaptureMeetingAudio(),
         liveTranscriber: LiveTranscribing = AppleLiveTranscriber(),
         automaticLiveTranscriber: (any AutomaticLiveTranscribing)? = nil,
         teamsSpeakerNamesEnabled: @escaping () -> Bool = { false },
         teamsSpeakerObserver: any TeamsSpeakerObserving = TeamsSpeakerObserver(),
         notifier: Notifying = SystemNotifier.shared,
         sleepPreventer: SleepPreventing = IOKitSleepPreventer(log: .meeting),
         alertStartFailure: @escaping @MainActor (String, Bool) -> Bool = MeetingRecorder.showStartFailureAlert,
         now: @escaping () -> Date = { Date() },
         hostNow: @escaping () -> HostTime = HostTime.now,
         closeSavedNoticeLater: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = MeetingRecorder.afterSixSeconds,
         displayTickInterval: TimeInterval = 1,
         earlyTranscript: (@MainActor (MeetingFolder, MeetingLanguage) -> EarlyTranscriptWorker)? = nil,
         log: Log = .meeting) {
        self.permissions = permissions
        self.root = root
        self.language = language
        self.capture = capture
        self.liveTranscriber = liveTranscriber
        self.automaticLiveTranscriber = automaticLiveTranscriber
        self.teamsSpeakerNamesEnabled = teamsSpeakerNamesEnabled
        self.teamsSpeakerObserver = teamsSpeakerObserver
        self.notifier = notifier
        self.sleepPreventer = sleepPreventer
        self.alertStartFailure = alertStartFailure
        self.now = now
        self.hostNow = hostNow
        self.closeSavedNoticeLater = closeSavedNoticeLater
        self.displayTickInterval = displayTickInterval
        self.earlyTranscript = earlyTranscript
        self.log = log
    }

    isolated deinit {
        displayTimer?.invalidate()
        sleepPreventer.end()
        if case .active(let meeting) = state {
            meeting.speakers?.pause()
            meeting.endBackgroundWork()
        }
    }

    /// The recording's audio levels, for the menu's meters. Nil outside a meeting.
    func audioLevels() -> RecordingAudioLevels? {
        guard case .active(let meeting) = state else { return nil }
        return meeting.handle.audioLevels()
    }

    func toggleRecording() async {
        switch state {
        case .idle: _ = await startRecording()
        case .active: stopRecording()
        case .starting: break
        }
    }

    func startRecording(title: String? = nil, seriesID: String? = nil, initialNotes: String? = nil) async -> UUID? {
        guard case .idle = state else { return nil }
        let seedNotes = Self.validatedSeedNotes(initialNotes)
        let session = Session(id: UUID(), title: title.flatMap(MeetingTitle.normalized),
                              seriesID: seriesID.flatMap(MeetingFolder.normalizedSeriesID))
        let namesEnabled = teamsSpeakerNamesEnabled()
        state = .starting(session, folder: nil)
        notifier.requestPermission()
        let reason = await missingGrant()
        guard activeSessionID == session.id else { return nil }
        guard !Task.isCancelled else {
            state = .idle(notice: nil)
            return nil
        }
        if let reason {
            state = .idle(notice: nil)
            if alertStartFailure(reason, true) { onShowPermissions?() }
            return nil
        }
        do {
            let meeting = try MeetingFolder.create(in: root(), startingAt: now())
            state = .starting(session, folder: meeting)
            do {
                let lock = try meeting.lock()
                try meeting.saveMetadata(title: session.title, seriesID: session.seriesID)
                if let seedNotes {
                    try meeting.write(seedNotes, to: .notes)
                }
                // Read the origin just before starting capture to align both tracks and click times.
                let clock = RecordingClock(origin: hostNow())
                let handle: ActiveRecording
                do {
                    handle = try await capture.start(into: meeting, clock: clock) { [weak self] reason in
                        self?.handleInterruption(of: meeting, reason: reason)
                    }
                } catch {
                    // The capture never ran, so the track files that it made hold no audio. Without
                    // them the folder has no stage, and the catch below removes it before recovery sees it.
                    for track in MeetingTrack.allCases { try? FileManager.default.removeItem(at: meeting.audioURL(track)) }
                    throw error
                }
                guard activeSessionID == session.id, !Task.isCancelled else {
                    handle.stop()
                    if activeSessionID == session.id {
                        state = .idle(notice: nil)
                    }
                    return nil
                }
                if let reason = handle.endReason {
                    endRecording(meeting, interruptedBecause: reason)
                } else {
                    Log.teams.notice(TeamsSpeakerRecording.startLine(enabled: namesEnabled,
                                                                     accessibilityGranted: permissions.accessibility))
                    let speakers = namesEnabled ? TeamsSpeakerRecording(observer: teamsSpeakerObserver) : nil
                    speakers?.resume(at: hostNow())
                    let meetingLanguage = language()
                    var activeState = ActiveMeeting.State(clock: clock)
                    let liveTask: Task<Void, Never>?
                    let liveOverride = OSAllocatedUnfairLock<String?>(initialState: nil)
                    let isAutoLive: Bool
                    switch meetingLanguage {
                    case .automatic:
                        isAutoLive = automaticLiveTranscriber != nil
                        if let automaticLiveTranscriber {
                            activeState.liveEngine = .whisper
                            let updates = automaticLiveTranscriber.updates(
                                audio: handle.writtenAudio,
                                languageOverride: { [liveOverride] in liveOverride.withLock { $0 } }
                            )
                            liveTask = Task { [weak self] in
                                for await update in updates { self?.applyLive(update, to: meeting) }
                            }
                        } else {
                            liveTask = nil
                            activeState.live.apply(
                                .unavailable("Live transcript is not available with Automatic. The full transcript still uses Whisper."),
                                now: hostNow(), clock: clock)
                        }
                    case .locale(let meetingLocale):
                        isAutoLive = false
                        let engineSync = OSAllocatedUnfairLock(initialState: (started: false, initial: nil as LiveEngine?))
                        let updates = liveTranscriber.updates(locale: meetingLocale, audio: handle.writtenAudio) { [weak self] engine in
                            let capturedBeforeStart = engineSync.withLock { sync -> Bool in
                                guard !sync.started else { return false }
                                sync.initial = engine
                                return true
                            }
                            guard !capturedBeforeStart else { return }
                            Task { @MainActor [weak self] in
                                self?.setLiveEngine(engine, for: meeting)
                            }
                        }
                        activeState.liveEngine = engineSync.withLock { sync in
                            sync.started = true
                            return sync.initial
                        }
                        liveTask = Task { [weak self] in
                            for await update in updates { self?.applyLive(update, to: meeting) }
                        }
                    }
                    let liveLabel: String = switch activeState.liveEngine {
                    case .some(let engine): engine.rawValue
                    case nil: meetingLanguage == .automatic ? "off" : "pending"
                    }
                    let early = earlyTranscript?(meeting, meetingLanguage)
                    early?.start()
                    state = .active(ActiveMeeting(session: session, folder: meeting, lock: lock, handle: handle,
                                                  liveTask: liveTask, language: meetingLanguage,
                                                  isAutomaticLiveLanguage: isAutoLive,
                                                  liveLanguageOverride: liveOverride, speakers: speakers, early: early,
                                                  state: activeState))
                    log.notice("Meeting recording started: language=\(meetingLanguage.rawValue, privacy: .public), live=\(liveLabel, privacy: .public)")
                    return session.id
                }
            } catch {
                if meeting.stage() == nil { try? FileManager.default.removeItem(at: meeting.url) }
                throw error
            }
        } catch {
            guard activeSessionID == session.id else { return nil }
            state = .idle(notice: nil)
            guard !Task.isCancelled else { return nil }
            _ = alertStartFailure(error.localizedDescription, false)
        }
        return nil
    }

    private func missingGrant() async -> String? {
        permissions.refresh()
        guard permissions.screenRecording else {
            return "Mysli needs Screen Recording permission to record the other people on the call."
        }
        guard permissions.microphone != .denied, await permissions.requestMicrophone() else {
            return "Mysli needs Microphone permission to record your side of the call."
        }
        return nil
    }

    /// The one Stop, for the menu and the meeting controls. Never starts a meeting.
    func stopRecording() {
        guard case .active(let meeting) = state else { return }
        let recordedSeconds = meeting.state.clock.recordedTime(at: hostNow())
        let speakers = meeting.speakers?.finish(clock: meeting.state.clock, endingAt: hostNow()) ?? .empty
        meeting.endBackgroundWork()
        // Not `meeting`: it holds the folder lock, which processing needs now.
        let folder = meeting.folder
        state = .idle(notice: .saved(folder))
        log.notice("Meeting recording stopped: recorded=\(Int(recordedSeconds)) s")
        meeting.handle.stop()
        closeSavedNoticeLater { [weak self] in self?.closeNotice(ifSavedFor: folder) }
        onEnded?(RecordedMeeting(folder: folder, speakers: speakers))
    }

    private func closeNotice(ifSavedFor meeting: MeetingFolder) {
        guard case .idle(.saved(let saved)?) = state, saved == meeting else { return }
        state = .idle(notice: nil)
    }

    /// Quit: the recording stops, and the meeting waits for the next launch.
    func shutDown() {
        if case .active(let meeting) = state {
            meeting.speakers?.pause()
            meeting.endBackgroundWork()
            state = .idle(notice: nil)
            meeting.handle.stop()
            return
        }
        state = .idle(notice: nil)
    }

    /// Changes only the clock. The stream, files, and folder lock stay, so Resume cannot fail,
    /// and the system microphone indicator stays on while paused.
    func pause() {
        let time = hostNow()
        updateActive { state in
            guard state.clock.pause(at: time) else { return }
            if case .active(let meeting) = self.state { meeting.speakers?.pause() }
            state.live.settleTails()
        }
    }

    func resume() {
        let time = hostNow()
        updateActive {
            guard $0.clock.resume(at: time) else { return }
            if case .active(let meeting) = self.state { meeting.speakers?.resume(at: time) }
        }
    }

    func togglePause() {
        phase == .paused ? resume() : pause()
    }

    /// The panel's Hide while recording, or its Close on a notice.
    func dismissControls() {
        switch state {
        case .active:
            updateActive {
                $0.isUserHidden = true
                if $0.sharing == .shownByUser { $0.sharing = .hiding }
            }
        case .idle(_?): state = .idle(notice: nil)
        case .idle(nil), .starting: break
        }
    }

    func showControls() {
        updateActive {
            $0.isUserHidden = false
            if $0.sharing == .hiding { $0.sharing = .shownByUser }
        }
        if controls != nil { onControlsRequest?(.focus) }
    }

    func setScreenSharing(_ active: Bool) {
        updateActive {
            if active {
                if $0.sharing == .none { $0.sharing = .hiding }
            } else {
                $0.sharing = .none
            }
        }
    }

    func restoreDefaultPosition() {
        onControlsRequest?(.restoreDefaultPosition)
    }

    /// The live task can already hold an update when Stop cancels it, and apply it once a
    /// later meeting is active. The folder check drops it.
    private func applyLive(_ update: LiveUpdate, to meeting: MeetingFolder) {
        var transition: (status: LiveTranscript.Status, engine: LiveEngine?)?
        updateActive(of: meeting) { state in
            let previous = state.live.status
            state.live.apply(update, now: hostNow(), clock: state.clock)
            if state.live.status != previous {
                transition = (state.live.status, state.liveEngine)
            }
        }
        guard let transition else { return }
        switch transition.status {
        case .live:
            let engine = transition.engine?.rawValue ?? "unknown"
            log.notice("Live transcript ready: engine=\(engine, privacy: .public)")
        case .unavailable:
            let engine = transition.engine?.rawValue ?? "none"
            log.notice("Live transcript unavailable: engine=\(engine, privacy: .public)")
        case .failed:
            let engine = transition.engine?.rawValue ?? "unknown"
            log.error("Live transcript failed: engine=\(engine, privacy: .public)")
        case .preparing:
            break
        }
    }

    private func setLiveEngine(_ engine: LiveEngine, for meeting: MeetingFolder) {
        updateActive(of: meeting) { $0.liveEngine = engine }
    }

    /// With `meeting`, only while it is the active meeting. A change that leaves the state as it
    /// was, such as a Pause the clock refuses, tells no one. A changed clock goes to the recording.
    private func updateActive(of meeting: MeetingFolder? = nil, _ change: (inout ActiveMeeting.State) -> Void) {
        guard case .active(var active) = state, meeting == nil || active.folder == meeting else { return }
        let before = active.state
        change(&active.state)
        guard active.state != before else { return }
        if active.state.clock != before.clock { active.handle.apply(active.state.clock) }
        state = .active(active)
    }

    private func handleInterruption(of meeting: MeetingFolder, reason: String) {
        guard case .active(let active) = state, active.folder == meeting else { return }
        let recordedSeconds = active.state.clock.recordedTime(at: hostNow())
        let speakers = active.speakers?.finish(clock: active.state.clock, endingAt: hostNow()) ?? .empty
        active.endBackgroundWork()
        endRecording(meeting, interruptedBecause: reason, recordedSeconds: recordedSeconds, speakers: speakers)
    }

    private func endRecording(_ meeting: MeetingFolder, interruptedBecause reason: String,
                              recordedSeconds: TimeInterval = 0,
                              speakers: TeamsSpeakerEvidence = .empty) {
        log.notice("Meeting recording stopped (interrupted): recorded=\(Int(recordedSeconds)) s")
        state = .idle(notice: .interrupted(reason: reason))
        notifier.post(title: "Recording Stopped", body: MeetingPanelCopy.interruptedNote(reason), onClick: nil)
        onEnded?(RecordedMeeting(folder: meeting, speakers: speakers))
    }

    private func reconcileSleepAssertion() {
        if state.phase == .recording {
            _ = sleepPreventer.begin(reason: Self.sleepAssertionReason, keepDisplayAwake: false)
        } else {
            sleepPreventer.end()
        }
    }

    private func reconcileDisplayTimer() {
        guard case .active(let meeting) = state, !meeting.state.clock.isPaused else {
            displayTimer?.invalidate()
            displayTimer = nil
            return
        }
        guard displayTimer == nil else { return }
        // The first tick comes on the next whole recorded second, so the shown seconds change on time.
        let recorded = meeting.state.clock.recordedTime(at: hostNow())
        let interval = displayTickInterval
        let firstTick = Date().addingTimeInterval(interval - recorded.truncatingRemainder(dividingBy: interval))
        let timer = Timer(fire: firstTick, interval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.onControlsChange?() }
        }
        RunLoop.main.add(timer, forMode: .common)
        displayTimer = timer
    }

    static func afterSixSeconds(_ work: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: 6, repeats: false) { _ in
            MainActor.assumeIsolated { work() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Renders `initialNotes` into a valid `notes.md` document (stripping NUL bytes and staying
    /// within `MeetingTypedNotesFile.maximumBytes`), or nil when empty.
    private static func validatedSeedNotes(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw.replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let rendered = MeetingNoteDocument.render([MeetingNoteEntry(time: .recording(0), text: cleaned)])
        if (try? MeetingTypedNotesFile.validate(rendered)) != nil {
            return rendered
        }
        let overhead = MeetingNoteDocument.render([MeetingNoteEntry(time: .recording(0), text: "")]).utf8.count
        let budget = max(32, MeetingTypedNotesFile.maximumBytes - overhead)
        let bounded = KnowledgeBaseContextProvider.truncateUTF8(cleaned, maxBytes: budget)
        let boundedRendered = MeetingNoteDocument.render([MeetingNoteEntry(time: .recording(0), text: bounded)])
        return (try? MeetingTypedNotesFile.validate(boundedRendered)) != nil ? boundedRendered : nil
    }

    static func showStartFailureAlert(reason: String, offersPermissions: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Recording Did Not Start"
        alert.informativeText = reason
        alert.addButton(withTitle: offersPermissions ? "Open Permissions" : "OK")
        if offersPermissions { alert.addButton(withTitle: "Cancel") }
        NSApp.activate()
        // Not inside the `&&`: that skipped the alert for every failure without a Permissions button.
        let response = alert.runModal()
        return offersPermissions && response == .alertFirstButtonReturn
    }
}
