import Foundation

@MainActor
final class DictationController {
    @MainActor private final class Work {
        var capture: (any DictationCapture)?
        var task: Task<Void, Never>?
        var timers: [() -> Void] = []
        var pasting = false
        /// Hides "Still working…" again. Nil while the pill does not show it.
        var hideStillWorking: (() -> Void)?

        init(capture: (any DictationCapture)? = nil) { self.capture = capture }
        func cancel() {
            task?.cancel()
            capture?.cancel()
            cancelTimers()
        }
        func cancelTimers() {
            timers.forEach { $0() }
            timers = []
            hideStillWorking?()
            hideStillWorking = nil
        }
    }

    private final class Hold {
        let work: Work
        let startedAt: Double
        /// The microphone gave its first sound.
        var started = false
        var level: Float = 0
        var warning = false
        init(work: Work, startedAt: Double) { self.work = work; self.startedAt = startedAt }
    }

    /// One start of key input. A key callback from an older start holds a different object.
    private final class Input {
        var polishTask: Task<Void, Never>?
    }

    private final class Preparation {
        var task: Task<Void, Never>?
        var input: Input?
        var downloading = false
        /// The key is down. The pill tells why nothing records.
        var held = false
        /// The input runs, but macOS does not give the key now.
        var keysPaused = false
    }

    /// The speech model did not load. The key input goes on, and its next press loads the model again.
    private final class LoadFailure {
        let preparation: Preparation
        /// Nil after the pill showed it.
        var notice: Notice?
        init(preparation: Preparation, notice: Notice) {
            self.preparation = preparation
            self.notice = notice
        }
    }

    private final class Ready {
        let speech: any DictationSpeechSession
        let preparation: Preparation
        init(speech: any DictationSpeechSession, preparation: Preparation) {
            self.speech = speech
            self.preparation = preparation
        }
    }

    private final class Notice {
        let presentation: DictationPresentation
        var cancelExpiry: (() -> Void)?
        init(_ presentation: DictationPresentation) { self.presentation = presentation }
    }

    private enum Phase {
        case idle, listening(Hold), transcribing(Work), polishing(Work), notice(Notice)

        var work: Work? {
            switch self {
            case .listening(let hold): return hold.work
            case .transcribing(let work), .polishing(let work): return work
            case .idle, .notice: return nil
            }
        }
    }

    private enum State {
        case disabled
        case loading(Preparation)
        case ready(Ready, Phase)
        case failed(LoadFailure)
    }

    private enum IgnoredPress: String, PublicLogValue {
        case modelLoading = "the speech model loads"
        case working = "the last dictation is not finished"
        case clipboard = "the old clipboard is not back yet"
        var description: String { rawValue }
    }

    /// A person often releases the key during the last sound.
    private static let releaseTail: Double = 0.15
    private static let stillWorkingDuration: Double = 1.5

    private let keys: any DictationKeyInput
    private let recorder: any DictationCapturing
    private let microphones: any MicrophoneListing
    private let selectMicrophone: (MicrophoneDevice?) -> Void
    private let speech: any DictationSpeechPreparing
    private let polisher: any DictationPolishing
    private let paster: any DictationPasting
    private let targeting: any DictationTargeting
    private let now: () -> Double
    private let schedule: DictationSchedule
    private let prepareText: (String, String?, DictationTarget) async throws -> DictationPreparation?
    /// Returns whether the text is now in Clipboard History.
    private let keepUnpasted: (PasteText) -> Bool
    private var state = State.disabled
    private var hasAccess = true
    private var terminating = false

    private(set) var lastDictation: LastDictation?
    var onChange: (() -> Void)?

    var canPasteLast: Bool {
        guard hasAccess, lastDictation != nil, !paster.isBusy, case .ready(let ready, let phase) = state,
              ready.preparation.input != nil else { return false }
        switch phase {
        case .idle, .notice: return true
        default: return false
        }
    }

    var isListening: Bool {
        if case .ready(_, .listening) = state { return true }
        return false
    }

    init(keys: any DictationKeyInput, recorder: any DictationCapturing,
         microphones: any MicrophoneListing,
         selectMicrophone: @escaping (MicrophoneDevice?) -> Void,
         speech: any DictationSpeechPreparing, polisher: any DictationPolishing,
         paster: any DictationPasting, targeting: any DictationTargeting, now: @escaping () -> Double,
         schedule: @escaping DictationSchedule,
         prepareText: @escaping (String, String?, DictationTarget) async throws -> DictationPreparation?,
         keepUnpasted: @escaping (PasteText) -> Bool) {
        self.keys = keys
        self.recorder = recorder
        self.microphones = microphones
        self.selectMicrophone = selectMicrophone
        self.speech = speech
        self.polisher = polisher
        self.paster = paster
        self.targeting = targeting
        self.now = now
        self.schedule = schedule
        self.prepareText = prepareText
        self.keepUnpasted = keepUnpasted
    }

    var presentation: DictationPresentation {
        switch state {
        case .disabled: return .disabled
        case .loading(let preparation):
            guard preparation.held else { return .loading }
            return preparation.downloading ? .downloadingModel : .preparingModel
        case .failed(let failure): return failure.notice?.presentation ?? .disabled
        case .ready(_, let phase):
            switch phase {
            case .idle: return .idle
            case .listening(let hold):
                guard hold.started else { return .startingMicrophone }
                return .listening(level: hold.level, warning: hold.warning, microphone: hold.work.capture?.microphoneName)
            case .transcribing(let work): return work.hideStillWorking == nil ? .transcribing : .stillWorking
            case .polishing(let work): return work.hideStillWorking == nil ? .polishing : .stillWorking
            case .notice(let notice): return notice.presentation
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        if !enabled || terminating { disable(); return }
        switch state {
        case .disabled: load(Preparation())
        // A refresh follows every change of the speech models, also a failed load. So only a failed download, which
        // the user can start again in Settings, loads here. Any other failure waits for the next press.
        case .failed(let failure) where failure.notice == nil && failure.preparation.downloading: load(failure.preparation)
        case .loading, .ready, .failed: return
        }
    }

    private func load(_ preparation: Preparation) {
        preparation.downloading = false
        state = .loading(preparation)
        try? startInput(preparation)
        preparation.task = Task { [weak self, speech] in
            do {
                let session = try await speech.prepare(downloading: { [weak self] downloading in
                    guard let self, case .loading(let current) = self.state,
                          current === preparation else { return }
                    preparation.downloading = downloading
                    if preparation.held { self.publish() }
                })
                guard let self, case .loading(let current) = self.state,
                      current === preparation else { session.release(); return }
                // A key that is down since the load records nothing. The next press does.
                preparation.held = false
                let ready = Ready(speech: session, preparation: preparation)
                self.state = .ready(ready, .idle)
                if self.hasAccess, preparation.input == nil || preparation.keysPaused {
                    self.showNotice(.error(.shortcut), ready: ready)
                } else { self.publish() }
            } catch {
                guard let self, case .loading(let current) = self.state,
                      current === preparation else { return }
                Log.dictation.error("The speech model did not load (\(ErrorTag(error)), downloading=\(preparation.downloading)): \(error.localizedDescription)")
                preparation.held = false
                self.showLoadFailure(preparation)
            }
        }
        publish()
    }

    func setAccess(_ allowed: Bool) {
        let changed = allowed != hasAccess
        hasAccess = allowed
        guard let preparation else { return }
        if allowed {
            guard preparation.input == nil else { return }
            do { try startInput(preparation) }
            catch { inputLost(); return }
        } else {
            guard changed else { return }
            stopInput(preparation)
            cancel()
        }
        publish()
    }

    /// Starts key input again, for example after a key mode change. The speech session stays loaded.
    func restartInput() {
        guard let preparation else { return }
        stopInput(preparation)
        cancel()
        do { try startInput(preparation) }
        catch { inputLost(); return }
        publish()
    }

    private var preparation: Preparation? {
        switch state {
        case .loading(let preparation): return preparation
        case .ready(let ready, _): return ready.preparation
        case .failed(let failure): return failure.preparation
        case .disabled: return nil
        }
    }

    /// Does nothing without access. Throws when the keys cannot start.
    private func startInput(_ preparation: Preparation) throws {
        guard hasAccess, preparation.input == nil else { return }
        let input = Input()
        preparation.input = input
        do {
            try keys.start { [weak self, weak preparation, weak input] event in
                guard let self, let input, preparation?.input === input else { return }
                self.receive(event)
            }
        } catch {
            stopInput(preparation)
            throw error
        }
        input.polishTask = Task { [weak preparation, weak input, polisher] in
            guard !Task.isCancelled, let input, preparation?.input === input else { return }
            await polisher.prepare()
        }
    }

    private func stopInput(_ preparation: Preparation) {
        preparation.input?.polishTask?.cancel()
        preparation.input = nil
        preparation.held = false
        preparation.keysPaused = false
        polisher.stop()
        keys.stop()
    }

    private func inputLost() {
        guard let preparation else { return }
        stopInput(preparation)
        guard case .ready(let ready, let phase) = state else { return }
        // A paste in progress still restores the clipboard, so it ends quietly.
        if paster.isBusy { cancel() }
        else { showNotice(.error(.shortcut), ready: ready, cancelling: phase.work) }
    }

    private func setKeysPaused(_ paused: Bool) {
        guard let preparation else { return }
        preparation.keysPaused = paused
        guard paused, case .ready(let ready, let phase) = state, phase.work == nil, !paster.isBusy else { return }
        if case .notice(let notice) = phase { notice.cancelExpiry?() }
        showNotice(.error(.shortcut), ready: ready)
    }

    func receive(_ event: DictationKeyEvent) {
        switch event {
        case .pressed: press()
        case .released: releaseHold()
        case .cancelled: cancel()
        case .unavailable: inputLost()
        case .paused: setKeysPaused(true)
        case .resumed: setKeysPaused(false)
        }
    }

    private func press() {
        guard hasAccess, let preparation, preparation.input != nil, !preparation.held else { return }
        switch state {
        case .disabled: return
        case .loading:
            logIgnored(.modelLoading)
            preparation.held = true
            publish()
        case .failed(let failure):
            Log.dictation.notice("Loading the speech model again after a failure")
            failure.notice?.cancelExpiry?()
            preparation.held = true
            load(preparation)
        case .ready(let ready, let phase):
            switch phase {
            case .listening: return
            case .transcribing(let work), .polishing(let work): showStillWorking(work)
            case .idle: begin(ready)
            case .notice(let notice):
                notice.cancelExpiry?()
                begin(ready)
            }
        }
    }

    private func logIgnored(_ reason: IgnoredPress) {
        Log.dictation.notice("Dictation press ignored: \(reason)")
    }

    private func showStillWorking(_ work: Work) {
        logIgnored(.working)
        work.hideStillWorking?()
        work.hideStillWorking = schedule(Self.stillWorkingDuration) { [weak self, weak work] in
            guard let self, let work, self.owns(work) else { return }
            work.hideStillWorking = nil
            self.publish()
        }
        publish()
    }

    private func begin(_ ready: Ready) {
        guard !paster.isBusy else {
            logIgnored(.clipboard)
            showNotice(.stillWorking, ready: ready, duration: Self.stillWorkingDuration)
            return
        }
        let startedAt = now()
        let work = Work()
        let hold = Hold(work: work, startedAt: startedAt)
        do {
            try keys.setCancellable(true)
            guard case .ready(let current, let currentPhase) = state,
                  current === ready, currentPhase.work == nil else { return }
            let capture = try recorder.begin(started: { [weak self, weak hold] in
                guard let self, let hold else { return }
                hold.started = true
                if self.owns(hold.work) { self.publish() }
            }, level: { [weak self, weak hold] level in
                guard let self, let hold, case .ready(_, .listening(let current)) = self.state,
                      current === hold else { return }
                hold.level = level
                self.publish()
            }, failed: { [weak self, weak work] failure in
                guard let self, let work, self.owns(work) else { return }
                self.showNotice(.error(DictationProblem(failure)), ready: ready, cancelling: work)
            })
            work.capture = capture
            state = .ready(ready, .listening(hold))
            work.timers.append(schedule(110) { [weak self, weak hold] in
                guard let self, let hold, self.owns(hold.work) else { return }
                hold.warning = true
                self.publish()
            })
            work.timers.append(schedule(120) { [weak self, weak hold] in
                guard let self, let hold, self.owns(hold.work) else { return }
                self.releaseHold()
            })
            publish()
        } catch let failure as DictationCaptureFailure {
            showNotice(.error(DictationProblem(failure)), ready: ready)
        } catch { showNotice(.error(.shortcut), ready: ready) }
    }

    /// A key that went down during the load records nothing, so its release only hides the pill.
    private func endHoldDuringLoad() -> Bool {
        guard case .loading(let preparation) = state, preparation.held else { return false }
        preparation.held = false
        publish()
        return true
    }

    private func releaseHold() {
        if endHoldDuringLoad() { return }
        guard case .ready(let ready, .listening(let hold)) = state else { return }
        let work = hold.work
        work.cancelTimers()
        guard now() >= hold.startedAt + 0.3 else {
            state = .ready(ready, .idle)
            work.cancel()
            publish()
            return
        }
        let target = readTarget()
        state = .ready(ready, .transcribing(work))
        work.timers.append(schedule(Self.releaseTail) { [weak self, weak work] in
            guard let self, let work, self.owns(work) else { return }
            work.capture?.seal()
            work.task = Task { [weak self] in await self?.process(work, ready: ready, target: target) }
        })
        publish()
    }

    /// Records the front app before the user can switch away, and reads its field beside the transcription.
    private func readTarget() -> Task<DictationTarget, Never> {
        let app = targeting.frontApp()
        return Task { [targeting] in await targeting.target(in: app) }
    }

    private func process(_ work: Work, ready: Ready, target targetRead: Task<DictationTarget, Never>) async {
        guard owns(work) else { return }
        do {
            guard let capture = work.capture else { return }
            let audio = try await capture.audio()
            guard owns(work) else { return }
            let result = try await ready.speech.transcribe(audio)
            guard owns(work) else { return }
            switch result {
            case .noSpeech:
                showNoSpeech(capture: capture, ready: ready)
            case .text(let heard, let languageCode):
                let target = await targetRead.value
                guard owns(work) else { return }
                let preparation = try await prepareText(heard, languageCode, target)
                guard owns(work) else { return }
                guard let preparation else {
                    Log.dictation.notice("Nothing to paste: the heard text was empty after local cleaning")
                    showNoSpeech(capture: capture, ready: ready)
                    return
                }
                let selected: PasteText
                let notice: DictationPresentation?
                switch preparation {
                case .final(let text): selected = text; notice = nil
                case .polish(let request):
                    state = .ready(ready, .polishing(work))
                    publish()
                    guard owns(work) else { return }
                    let result = await polisher.polish(request)
                    guard owns(work) else { return }
                    switch result {
                    case .polished(let text): selected = text; notice = nil
                    case .unavailable(let failure):
                        if [.notReady, .cancelled].contains(failure) {
                            Log.dictation.notice("Pasted without polish: \(failure)")
                        } else {
                            Log.dictation.error("Pasted without polish: \(failure)")
                        }
                        selected = request.localText
                        if case .keyRejected(let provider) = failure {
                            notice = .keyRejected(provider)
                        } else {
                            notice = .unpolished
                        }
                    }
                }
                lastDictation = LastDictation(heardText: heard, selectedText: selected)
                if let change = await focusChange(since: target) {
                    guard owns(work) else { return }
                    let inHistory = keepUnpasted(selected)
                    Log.dictation.notice("Not pasted: \(change), kept in clipboard history=\(inHistory)")
                    showNotice(.notPasted(.focusChanged, inHistory: inHistory), ready: ready,
                               duration: NoticeDuration.instruction)
                    return
                }
                await deliver(selected, work: work, ready: ready, notice: notice)
            }
        } catch {
            guard owns(work) else { return }
            Log.dictation.error("Failed before the paste (\(ErrorTag(error))): \(error.localizedDescription)")
            let problem = (error as? DictationCaptureFailure).map(DictationProblem.init) ?? .transcription
            showNotice(.error(problem), ready: ready)
        }
    }

    private enum FocusChange: String, PublicLogValue {
        case app = "the front app changed"
        case field = "the focused field changed"
        var description: String { rawValue }
    }

    /// Nil while the app and the field from the key release still have focus. Without a field from then, only the app counts.
    private func focusChange(since target: DictationTarget) async -> FocusChange? {
        let app = targeting.frontApp()
        guard app?.pid == target.app?.pid else { return .app }
        guard let pid = app?.pid, let field = target.field,
              let current = await targeting.focusedField(pid: pid) else { return nil }
        return field.isSame(as: current) ? nil : .field
    }

    private func deliver(_ text: PasteText, work: Work, ready: Ready, notice: DictationPresentation?) async {
        guard owns(work) else { return }
        if !work.pasting {
            work.pasting = true
            updateCancellable()
            guard owns(work) else { return }
        }
        do {
            try await paster.paste(text)
            guard owns(work) else { return }
            Log.dictation.info("Paste sent")
            if let notice { showNotice(notice, ready: ready) }
            else { showNotice(.pasted, ready: ready, duration: NoticeDuration.pasted) }
        } catch {
            guard owns(work) else { return }
            let step = (error as? DictationPasteError).map { String(describing: $0) } ?? String(describing: type(of: error))
            guard let block = DictationPasteBlock(error) else {
                Log.dictation.error("Paste failed (\(step, privacy: .public))")
                showNotice(.error(.clipboardNotRestored), ready: ready, duration: NoticeDuration.instruction)
                return
            }
            let inHistory = keepUnpasted(text)
            Log.dictation.error("Paste failed (\(step, privacy: .public)), kept in clipboard history=\(inHistory)")
            showNotice(.notPasted(block, inHistory: inHistory), ready: ready, duration: NoticeDuration.instruction)
        }
    }

    func pasteLastAgain() {
        guard canPasteLast, let lastDictation, case .ready(let ready, let phase) = state else { return }
        switch phase {
        case .idle: break
        case .notice(let notice): notice.cancelExpiry?()
        default: return
        }
        let work = Work()
        work.pasting = true
        state = .ready(ready, .transcribing(work))
        work.task = Task { [weak self] in
            await self?.deliver(lastDictation.selectedText, work: work, ready: ready, notice: nil)
        }
        publish()
    }

    private enum NoticeDuration {
        static let pasted: Double = 0.75
        static let brief: Double = 2
        /// A text that tells the user what to do.
        static let instruction: Double = 4
        static let switchable: Double = 6
    }

    func pauseNoticeExpiry() {
        guard case .ready(_, .notice(let notice)) = state else { return }
        notice.cancelExpiry?()
        notice.cancelExpiry = nil
    }

    func resumeNoticeExpiry() {
        guard case .ready(_, .notice(let notice)) = state, notice.cancelExpiry == nil else { return }
        scheduleExpiry(for: notice, duration: NoticeDuration.brief)
    }

    func switchMicrophone(to device: MicrophoneDevice?) {
        selectMicrophone(device)
        Log.dictation.info("Dictation microphone switched from no-speech notice")
        // The key can start a dictation while the menu of the notice is open. The choice applies to the next one.
        guard case .ready(let ready, let phase) = state, phase.work == nil else { return }
        if case .notice(let notice) = phase { notice.cancelExpiry?() }
        let label = device?.name ?? microphones.inputDevices().systemDefault?.name ?? "System Default"
        showNotice(.microphoneSwitched(label), ready: ready)
    }

    func cancel() {
        if endHoldDuringLoad() { return }
        guard case .ready(let ready, let phase) = state, let work = phase.work else { return }
        state = .ready(ready, .idle)
        work.cancel()
        publish()
    }

    func shutdown() { disable() }

    /// Keeps dictation off while quit waits for the paster, even if a refresh tries to turn it on.
    func shutDownForTermination() {
        terminating = true
        disable()
    }

    private func disable() {
        let old = state
        state = .disabled
        switch old {
        case .loading(let preparation):
            stopInput(preparation)
            preparation.task?.cancel()
        case .ready(let ready, let phase):
            stopInput(ready.preparation)
            phase.work?.cancel()
            if case .notice(let notice) = phase { notice.cancelExpiry?() }
            ready.speech.release()
        case .failed(let failure):
            stopInput(failure.preparation)
            failure.notice?.cancelExpiry?()
        case .disabled: break
        }
        publish()
    }

    private func owns(_ work: Work) -> Bool {
        guard !Task.isCancelled, case .ready(_, let phase) = state else { return false }
        return phase.work === work
    }

    private func showLoadFailure(_ preparation: Preparation) {
        let notice = Notice(.error(.speechModel))
        let failure = LoadFailure(preparation: preparation, notice: notice)
        state = .failed(failure)
        notice.cancelExpiry = schedule(NoticeDuration.instruction) { [weak self, weak failure] in
            guard let self, let failure, case .failed(let current) = self.state,
                  current === failure else { return }
            failure.notice = nil
            self.publish()
        }
        publish()
    }

    private func showNoSpeech(capture: any DictationCapture, ready: Ready) {
        let canSwitch = microphones.inputDevices().hasAlternative(to: capture.microphone)
        showNotice(.noSpeech(microphone: capture.microphoneName, canSwitchMicrophone: canSwitch),
                   ready: ready, duration: canSwitch ? NoticeDuration.switchable : NoticeDuration.brief)
    }

    private func showNotice(_ presentation: DictationPresentation, ready: Ready,
                            cancelling work: Work? = nil, duration: Double = NoticeDuration.brief) {
        let notice = Notice(presentation)
        state = .ready(ready, .notice(notice))
        work?.cancel()
        scheduleExpiry(for: notice, duration: duration)
        publish()
    }

    private func scheduleExpiry(for notice: Notice, duration: Double) {
        notice.cancelExpiry = schedule(duration) { [weak self, weak notice] in
            guard let self, let notice, case .ready(let currentReady, .notice(let current)) = self.state,
                  current === notice else { return }
            self.state = .ready(currentReady, .idle)
            self.publish()
        }
    }

    private func updateCancellable() {
        let cancellable: Bool
        if case .ready(_, let phase) = state {
            switch phase {
            case .listening: cancellable = true
            case .transcribing(let work), .polishing(let work): cancellable = !work.pasting
            default: cancellable = false
            }
        } else { cancellable = false }
        do { try keys.setCancellable(cancellable) }
        catch { receive(.unavailable) }
    }

    private func publish() {
        updateCancellable()
        onChange?()
    }
}
