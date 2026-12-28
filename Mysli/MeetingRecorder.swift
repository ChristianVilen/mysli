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
    var microphoneWarning: MicrophoneWarning? = nil
    /// The meeting that ended waits, because its typed notes are not on disk.
    var hasUnsavedNotes = false
}

/// Who started or stopped a recording. For the log.
enum RecordingCommandSource: String, PublicLogValue {
    case menu, home, launcher, panel, reminder, autoRecord, quit, unknown

    var description: String { rawValue }
}

/// Why nothing useful comes from the microphone.
struct MicrophoneFault {
    /// `rawValue` is for the log.
    enum Kind: String {
        case noBuffers = "no buffers"
        case digitalSilence = "digital silence"
    }

    static let noBuffersLimit: TimeInterval = 10
    static let digitalSilenceLimit: TimeInterval = 30

    let kind: Kind
    /// When it became a fault. A change of `kind` during one fault does not move it.
    let began: HostTime

    /// `since` is the last start, resume, or change of microphone: nothing is expected from before it.
    init?(_ activity: MicrophoneActivity, since: HostTime, now: HostTime) {
        let noBuffersFrom = max(activity.lastBuffer ?? since, since) + Self.noBuffersLimit
        let silenceFrom = max(activity.lastSound ?? since, since) + Self.digitalSilenceLimit
        guard let began = [noBuffersFrom, silenceFrom].filter({ $0 <= now }).min() else { return nil }
        self.began = began
        kind = noBuffersFrom <= now ? .noBuffers : .digitalSilence
    }
}

/// Why the user's side is missing now, for the panel.
struct MicrophoneWarning: Equatable {
    /// Nil when the Mac has no input device.
    let microphone: String?
    let isLidClosed: Bool
    /// True for the first seconds; after that only the mark shows.
    let showsText: Bool
    static let textDuration: TimeInterval = 10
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
    }

    /// A share is about the screen, not about one meeting, so it outlasts a recording.
    private enum Sharing {
        case none
        case hiding
        case shownByUser
    }

    enum StartFailureAction: Equatable {
        case dismiss
        case openPermissions
        case reportProblem
    }

    private enum EndNotice {
        case saved(MeetingFolder)
        /// Stays until the user closes it, so the end of a recording is never missed.
        case interrupted(RecordingInterruption)
    }

    private struct Session {
        let id: UUID
        let title: String?
        let seriesID: String?
    }

    /// Dropped at Stop, interruption, or quit to release the folder lock and all live state.
    private struct ActiveMeeting {
        struct State: Equatable {
            /// The only clock that changes. `handle` gets a copy after each change.
            var clock: RecordingClock
            /// When the recording started or resumed, or the microphone changed, last.
            var listeningSince: HostTime
            /// The device in use. The warning takes its name from here, so CoreAudio is not polled.
            var microphone: MicrophoneDevice?
            var ignoresMicrophoneWarning = false
            var live = LiveTranscript()
            var liveEngine: LiveEngine?
            var isUserHidden = false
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
    /// The microphone to record now.
    private let microphone: @MainActor () -> MicrophoneChoice
    private let isLidClosed: () -> Bool
    private let capture: MeetingAudioCapturing
    private let liveTranscriber: LiveTranscribing
    private let automaticLiveTranscriber: (any AutomaticLiveTranscribing)?
    private let teamsSpeakerNamesEnabled: () -> Bool
    private let teamsSpeakerObserver: any TeamsSpeakerObserving
    private let notifier: Notifying
    private let sleepPreventer: SleepPreventing
    private let alertStartFailure: @MainActor (_ reason: String, _ offersPermissions: Bool) -> StartFailureAction
    private let now: () -> Date
    private let hostNow: () -> HostTime
    private let closeSavedNoticeLater: @MainActor (@escaping @MainActor () -> Void) -> Void
    private let limitStart: @MainActor (@escaping @MainActor () -> Void) -> Void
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
    private var sharing: Sharing = .none {
        didSet { if sharing != oldValue { onControlsChange?() } }
    }
    /// The meeting that the end notice is about.
    private var ended: (session: Session, folder: MeetingFolder)?
    /// The fault that the log already has.
    private var loggedMicrophoneFault: MicrophoneFault.Kind?
    /// The last interruption or failed start, for a problem report. It stays until a recording starts,
    /// because the user can report the problem long after its notice or alert closed.
    private(set) var lastProblem: ReportedProblem?
    /// Runs only while recording; the displayed time stops while paused.
    private var displayTimer: Timer?

    /// Fires on every change of `phase`, Starting and quit included: what the menu and the
    /// status icon show. The menu reads the recorded time at each tick.
    var onChange: (() -> Void)?
    var onShowPermissions: (() -> Void)?
    var onReportProblem: (() -> Void)?
    /// A meeting stopped or was interrupted, so its notes can be made. A quit leaves the meeting
    /// for the next launch and calls nothing.
    var onEnded: ((RecordedMeeting) -> Void)?
    /// The meeting controls panel: anything it draws changed.
    var onControlsChange: (@MainActor () -> Void)?
    var onControlsRequest: (@MainActor (MeetingControlsRequest) -> Void)?
    var hasUnsavedNotes: ((MeetingFolder) -> Bool)?
    /// Starts the recording for the one calendar event that runs now. Returns false, and starts
    /// nothing, when there is no such event.
    var startForRunningEvent: ((RecordingCommandSource) async -> Bool)?

    var phase: RecorderPhase { state.phase }
    var isControlsHidden: Bool {
        switch state {
        case .idle: return false
        case .starting: return hidesMeetingText
        case .active(let meeting): return meeting.state.isUserHidden || hidesMeetingText
        }
    }
    /// True while the user shares the screen: no notes and no transcript may show.
    var hidesMeetingText: Bool { sharing == .hiding }
    /// The meeting of the end notice, while its typed notes are not on disk.
    var endedMeetingWithUnsavedNotes: MeetingFolder? {
        guard case .idle(_?) = state, let folder = ended?.folder, hasUnsavedNotes?(folder) == true else { return nil }
        return folder
    }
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
        stopRecording(source: .reminder)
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
            guard !hidesMeetingText else { return nil }
            status = .saved
        case .idle(.interrupted(let interruption)?):
            // Also on a shared screen: the user must know that nothing is recorded now.
            status = .interrupted(reason: interruption.reason)
        case .starting:
            guard !hidesMeetingText else { return nil }
            status = .starting
        case .active(let meeting):
            guard !isControlsHidden else { return nil }
            let clock = meeting.state.clock
            return MeetingControls(status: clock.isPaused ? .paused : .recording,
                                   recordedTime: clock.recordedTime(at: hostNow()),
                                   microphoneWarning: microphoneWarning(in: meeting))
        }
        return MeetingControls(status: status, recordedTime: nil, hasUnsavedNotes: endedMeetingWithUnsavedNotes != nil)
    }

    private func microphoneFault(in meeting: ActiveMeeting) -> MicrophoneFault? {
        guard !meeting.state.clock.isPaused else { return nil }
        return MicrophoneFault(meeting.handle.microphoneActivity(), since: meeting.state.listeningSince, now: hostNow())
    }

    private func microphoneWarning(in meeting: ActiveMeeting) -> MicrophoneWarning? {
        guard !meeting.state.ignoresMicrophoneWarning, let fault = microphoneFault(in: meeting) else { return nil }
        let device = meeting.state.microphone
        return MicrophoneWarning(microphone: device?.name,
                                 isLidClosed: device?.uid == MacLid.builtInMicrophoneUID && isLidClosed(),
                                 showsText: hostNow() - fault.began < MicrophoneWarning.textDuration)
    }

    init(permissions: PermissionsManager,
         root: @escaping () -> URL,
         language: @escaping () -> MeetingLanguage = { .default },
         microphone: @escaping @MainActor () -> MicrophoneChoice = {
             MicrophoneChoice(selected: nil, devices: MicrophoneDevices(all: [], systemDefault: nil))
         },
         isLidClosed: @escaping () -> Bool = { false },
         capture: MeetingAudioCapturing = ScreenCaptureMeetingAudio(),
         liveTranscriber: LiveTranscribing = AppleLiveTranscriber(),
         automaticLiveTranscriber: (any AutomaticLiveTranscribing)? = nil,
         teamsSpeakerNamesEnabled: @escaping () -> Bool = { false },
         teamsSpeakerObserver: any TeamsSpeakerObserving = TeamsSpeakerObserver(),
         notifier: Notifying = SystemNotifier.shared,
         sleepPreventer: SleepPreventing = IOKitSleepPreventer(log: .meeting),
         alertStartFailure: @escaping @MainActor (String, Bool) -> StartFailureAction = MeetingRecorder.showStartFailureAlert,
         now: @escaping () -> Date = { Date() },
         hostNow: @escaping () -> HostTime = HostTime.now,
         closeSavedNoticeLater: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { MeetingRecorder.after(6, $0) },
         limitStart: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { MeetingRecorder.after(15, $0) },
         displayTickInterval: TimeInterval = 1,
         earlyTranscript: (@MainActor (MeetingFolder, MeetingLanguage) -> EarlyTranscriptWorker)? = nil,
         log: Log = .meeting) {
        self.permissions = permissions
        self.root = root
        self.language = language
        self.microphone = microphone
        self.isLidClosed = isLidClosed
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
        self.limitStart = limitStart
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

    /// Call after the user chooses a microphone, and after a device is connected or removed.
    func microphoneMayHaveChanged() {
        guard case .active(let meeting) = state else { return }
        let choice = microphone()
        meeting.handle.useMicrophone(choice.deviceUID)
        guard choice.device?.uid != meeting.state.microphone?.uid else { return }
        let time = hostNow()
        // As at a pause, so that the log does not say the audio is back before the new device sends any.
        loggedMicrophoneFault = nil
        updateActive {
            $0.microphone = choice.device
            $0.listeningSince = time
        }
    }

    /// Hides the warning for this meeting. The recording and the log go on.
    func ignoreMicrophoneWarning() {
        updateActive { $0.ignoresMicrophoneWarning = true }
    }

    func toggleRecording() async {
        switch state {
        case .idle: await startManually(from: .menu)
        case .active: stopRecording(source: .menu)
        case .starting: break
        }
    }

    /// For a start that names no event. It links the calendar event that runs now, if there is one.
    func startManually(from source: RecordingCommandSource) async {
        guard case .idle = state else { return }
        if let startForRunningEvent, await startForRunningEvent(source) { return }
        _ = await startRecording(source: source)
    }

    /// After an interruption: a new recording with the same title and series.
    func recordRest() async {
        guard case .idle(.interrupted?) = state, let session = ended?.session else { return }
        _ = await startRecording(title: session.title, seriesID: session.seriesID, source: .panel)
    }

    func startRecording(title: String? = nil, seriesID: String? = nil, initialNotes: String? = nil,
                        source: RecordingCommandSource = .unknown) async -> UUID? {
        guard case .idle = state else { return nil }
        log.notice("Meeting recording start requested: source=\(source)")
        let seedNotes = Self.validatedSeedNotes(initialNotes)
        let session = Session(id: UUID(), title: title.flatMap(MeetingTitle.normalized),
                              seriesID: seriesID.flatMap(MeetingFolder.normalizedSeriesID))
        let namesEnabled = teamsSpeakerNamesEnabled()
        state = .starting(session, folder: nil)
        notifier.requestPermission()
        let missing = await missingGrant()
        guard activeSessionID == session.id else { return nil }
        guard !Task.isCancelled else {
            state = .idle(notice: nil)
            return nil
        }
        if let missing {
            state = .idle(notice: nil)
            log.error("Meeting recording did not start: missing permission=\(missing.rawValue, privacy: .public)")
            if alertStartFailure(missing.reason, true) == .openPermissions { onShowPermissions?() }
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
                let choice = microphone()
                // Read the origin just before starting capture to align both tracks and click times.
                let clock = RecordingClock(origin: hostNow())
                let handle: ActiveRecording
                do {
                    handle = try await startCapture(into: meeting, clock: clock, microphoneID: choice.deviceUID)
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
                if let interruption = handle.endInterruption {
                    endRecording(meeting, session: session, interruptedBecause: interruption)
                } else {
                    Log.teams.notice(TeamsSpeakerRecording.startLine(enabled: namesEnabled,
                                                                     accessibilityGranted: permissions.accessibility))
                    let speakers = namesEnabled ? TeamsSpeakerRecording(observer: teamsSpeakerObserver) : nil
                    speakers?.resume(at: hostNow())
                    let meetingLanguage = language()
                    loggedMicrophoneFault = nil
                    var activeState = ActiveMeeting.State(clock: clock, listeningSince: hostNow(), microphone: choice.device)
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
                    lastProblem = nil
                    state = .active(ActiveMeeting(session: session, folder: meeting, lock: lock, handle: handle,
                                                  liveTask: liveTask, language: meetingLanguage,
                                                  isAutomaticLiveLanguage: isAutoLive,
                                                  liveLanguageOverride: liveOverride, speakers: speakers, early: early,
                                                  state: activeState))
                    log.notice("Meeting recording started: language=\(meetingLanguage.rawValue, privacy: .public), live=\(liveLabel, privacy: .public)")
                    // The choice or the devices can change while the capture starts.
                    microphoneMayHaveChanged()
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
            let captureError = error as? MeetingCaptureError
            log.error("Meeting recording did not start: cause=\(captureError?.rawValue ?? ErrorTag(error).description, privacy: .public)")
            lastProblem = ReportedProblem(kind: .recordingStartFailed, code: SafeProblemCode(error: error), date: now())
            switch alertStartFailure(error.localizedDescription, captureError == .screenRecordingDeclined) {
            case .openPermissions: onShowPermissions?()
            case .reportProblem: onReportProblem?()
            case .dismiss: break
            }
        }
        return nil
    }

    /// ScreenCaptureKit can fail to answer at all. The limit covers only the capture: before it, the
    /// user can take a long time to answer the microphone prompt.
    private func startCapture(into meeting: MeetingFolder, clock: RecordingClock,
                              microphoneID: String?) async throws -> ActiveRecording {
        try await withCheckedThrowingContinuation { continuation in
            var waiting: CheckedContinuation<ActiveRecording, any Error>? = continuation
            Task.immediate { @MainActor in
                do {
                    let handle = try await capture.start(into: meeting, clock: clock, microphoneID: microphoneID) { [weak self] interruption in
                        self?.handleInterruption(of: meeting, interruption: interruption)
                    }
                    guard let caller = waiting else {
                        log.error("The capture started after its time limit, so it was stopped.")
                        handle.stop()
                        return
                    }
                    waiting = nil
                    caller.resume(returning: handle)
                } catch {
                    waiting?.resume(throwing: error)
                    waiting = nil
                }
            }
            limitStart {
                waiting?.resume(throwing: MeetingCaptureError.startTimedOut)
                waiting = nil
            }
        }
    }

    private enum MissingGrant: String {
        case screenRecording, microphone

        var reason: String {
            switch self {
            case .screenRecording:
                "\(Bundle.main.appName) needs Screen Recording permission to record the other people on the call."
            case .microphone:
                "\(Bundle.main.appName) needs Microphone permission to record your side of the call."
            }
        }
    }

    private func missingGrant() async -> MissingGrant? {
        permissions.refresh()
        guard permissions.screenRecording else { return .screenRecording }
        guard permissions.microphone != .denied, await permissions.requestMicrophone() else { return .microphone }
        return nil
    }

    /// The one Stop, for the menu and the meeting controls. Never starts a meeting.
    func stopRecording(source: RecordingCommandSource = .unknown) {
        guard case .active(let meeting) = state else { return }
        let recordedSeconds = meeting.state.clock.recordedTime(at: hostNow())
        let speakers = meeting.speakers?.finish(clock: meeting.state.clock, endingAt: hostNow()) ?? .empty
        meeting.endBackgroundWork()
        // Not `meeting`: it holds the folder lock, which processing needs now.
        let folder = meeting.folder
        ended = (meeting.session, folder)
        state = .idle(notice: .saved(folder))
        log.notice("Meeting recording stopped: recorded=\(Int(recordedSeconds)) s, source=\(source)")
        meeting.handle.stop()
        closeSavedNoticeLater { [weak self] in self?.closeNotice(ifSavedFor: folder) }
        onEnded?(RecordedMeeting(folder: folder, speakers: speakers))
    }

    /// The notice stays while the notes are not saved, because it has the way to open them.
    private func closeNotice(ifSavedFor meeting: MeetingFolder) {
        guard case .idle(.saved(let saved)?) = state, saved == meeting else { return }
        guard endedMeetingWithUnsavedNotes == nil else {
            closeSavedNoticeLater { [weak self] in self?.closeNotice(ifSavedFor: meeting) }
            return
        }
        state = .idle(notice: nil)
    }

    /// Quit: the recording stops, and the meeting waits for the next launch.
    func shutDown() {
        if case .active(let meeting) = state {
            meeting.speakers?.pause()
            meeting.endBackgroundWork()
            log.notice("Meeting recording stopped: recorded=\(Int(meeting.state.clock.recordedTime(at: hostNow()))) s, source=\(RecordingCommandSource.quit)")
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
            loggedMicrophoneFault = nil
            log.notice("Meeting recording paused.")
        }
    }

    func resume() {
        let time = hostNow()
        updateActive {
            guard $0.clock.resume(at: time) else { return }
            $0.listeningSince = time
            log.notice("Meeting recording resumed.")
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
            updateActive { $0.isUserHidden = true }
            if sharing == .shownByUser { sharing = .hiding }
        case .idle(_?): state = .idle(notice: nil)
        case .idle(nil), .starting: break
        }
    }

    func showControls() {
        updateActive { $0.isUserHidden = false }
        if phase != .idle, sharing == .hiding { sharing = .shownByUser }
        if controls != nil { onControlsRequest?(.focus) }
    }

    func setScreenSharing(_ active: Bool) {
        if !active {
            sharing = .none
        } else if sharing == .none {
            sharing = .hiding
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

    private func handleInterruption(of meeting: MeetingFolder, interruption: RecordingInterruption) {
        guard case .active(let active) = state, active.folder == meeting else { return }
        let recordedSeconds = active.state.clock.recordedTime(at: hostNow())
        let speakers = active.speakers?.finish(clock: active.state.clock, endingAt: hostNow()) ?? .empty
        active.endBackgroundWork()
        endRecording(meeting, session: active.session, interruptedBecause: interruption, recordedSeconds: recordedSeconds,
                     speakers: speakers)
    }

    private func endRecording(_ meeting: MeetingFolder, session: Session, interruptedBecause interruption: RecordingInterruption,
                              recordedSeconds: TimeInterval = 0,
                              speakers: TeamsSpeakerEvidence = .empty) {
        log.notice("Meeting recording stopped (interrupted): recorded=\(Int(recordedSeconds)) s")
        ended = (session, meeting)
        lastProblem = ReportedProblem(kind: .recordingInterrupted, code: interruption.safeCode, date: now())
        state = .idle(notice: .interrupted(interruption))
        notifier.post(title: "Recording Stopped", body: MeetingPanelCopy.interruptedNotification(interruption.reason), onClick: nil)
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
            MainActor.assumeIsolated {
                self?.logMicrophoneFault()
                self?.onControlsChange?()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        displayTimer = timer
    }

    private func logMicrophoneFault() {
        guard case .active(let meeting) = state else { return }
        let fault = microphoneFault(in: meeting)?.kind
        guard fault != loggedMicrophoneFault else { return }
        loggedMicrophoneFault = fault
        if let fault {
            log.error("No microphone audio: \(fault.rawValue, privacy: .public)")
        } else {
            log.notice("Microphone audio is back.")
        }
    }

    static func after(_ seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in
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

    static func showStartFailureAlert(reason: String, offersPermissions: Bool) -> StartFailureAction {
        let alert = NSAlert()
        alert.messageText = "Recording Did Not Start"
        alert.informativeText = reason
        if offersPermissions {
            alert.addButton(withTitle: "Open Permissions")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate()
            return alert.runModal() == .alertFirstButtonReturn ? .openPermissions : .dismiss
        }
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Report Problem…")
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn ? .reportProblem : .dismiss
    }
}
