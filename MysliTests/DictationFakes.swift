import XCTest
@testable import Mysli

@MainActor
final class DictationTestGate<Value> {
    private var continuation: CheckedContinuation<Value, Never>?
    private var buffered: [Value] = []
    private var entered: (() -> Void)?

    func value() async -> Value {
        if !buffered.isEmpty {
            return buffered.removeFirst()
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            entered?()
            entered = nil
        }
    }

    func waitUntilEntered() async {
        if continuation != nil { return }
        await withCheckedContinuation { continuation in
            entered = { continuation.resume() }
        }
    }

    func resume(_ value: Value) {
        if let pending = continuation {
            continuation = nil
            pending.resume(returning: value)
        } else {
            buffered.append(value)
        }
    }
}

@MainActor
final class DictationTestClock {
    var now: Double = 0
    var callbacks: [(deadline: Double, work: @MainActor () -> Void, cancelled: Bool)] = []

    func schedule(_ delay: Double, _ work: @escaping @MainActor () -> Void) -> () -> Void {
        let index = callbacks.count
        callbacks.append((now + delay, work, false))
        return { self.callbacks[index].cancelled = true }
    }

    func advance(to time: Double) {
        now = time
        for index in callbacks.indices where !callbacks[index].cancelled && callbacks[index].deadline <= time {
            callbacks[index].cancelled = true
            callbacks[index].work()
        }
    }
}

@MainActor
final class DictationTestKeys: DictationKeyInput {
    var receive: (@MainActor (DictationKeyEvent) -> Void)?
    var fails = false
    var cancellable = false
    var cancellationFails = false
    func start(_ receive: @escaping @MainActor (DictationKeyEvent) -> Void) throws {
        if fails { throw DictationTestError.failed }
        self.receive = receive
    }
    func setCancellable(_ cancellable: Bool) throws {
        if cancellable && cancellationFails { throw DictationTestError.failed }
        self.cancellable = cancellable
    }
    func stop() { receive = nil; cancellable = false }
}

enum DictationTestError: Error { case failed }

@MainActor
final class DictationTestCapture: DictationCapture {
    var sealed = false
    var cancelled = false
    var microphone: MicrophoneDevice?
    var gate: DictationTestGate<DictationAudio>?
    func seal() { sealed = true }
    func cancel() { cancelled = true }
    func audio() async throws -> DictationAudio {
        if let gate { return await gate.value() }
        return DictationAudio(samples: [0.25], evidence: .init(voicedSeconds: 1, peak: 0.25))
    }
}

@MainActor
final class DictationTestRecorder: DictationCapturing {
    var captures: [DictationTestCapture] = []
    var next = DictationTestCapture()
    var level: (@MainActor (Float) -> Void)?
    var failed: (@MainActor (DictationCaptureFailure) -> Void)?
    var started: (@MainActor () -> Void)?
    /// False stands for a microphone that needs time, such as a Bluetooth headset. The test calls `started`.
    var startsAtOnce = true
    func begin(started: @escaping @MainActor () -> Void,
               level: @escaping @MainActor (Float) -> Void,
               failed: @escaping @MainActor (DictationCaptureFailure) -> Void) throws -> any DictationCapture {
        self.started = started
        if startsAtOnce { started() }
        self.level = level
        self.failed = failed
        let capture = next
        captures.append(capture)
        next = DictationTestCapture()
        return capture
    }
}

/// Fake of `CoreAudioMicrophones` (`MicrophoneListing`).
/// Contract checked against real `CoreAudioMicrophones` in `CoreAudioMicrophonesContractTests` (real run).
@MainActor
final class TestMicrophones: MicrophoneListing {
    static let builtIn = MicrophoneDevice(uid: "built-in", name: "MacBook Pro Microphone")
    static let desk = MicrophoneDevice(uid: "desk", name: "Desk Mic")
    var devices = MicrophoneDevices(all: [builtIn, desk], systemDefault: builtIn)
    private(set) var reads = 0
    func inputDevices() -> MicrophoneDevices {
        reads += 1
        return devices
    }
}

@MainActor
final class DictationTestSession: DictationSpeechSession {
    var released = false
    var result = DictationSpeechResult.text("as heard")
    var gate: DictationTestGate<DictationSpeechResult>?
    var audioSamples: [Float]?
    func transcribe(_ audio: DictationAudio) async throws -> DictationSpeechResult {
        audioSamples = audio.samples
        if let gate { return await gate.value() }
        return result
    }
    func release() { released = true }
}

@MainActor
final class DictationTestSpeech: DictationSpeechPreparing {
    var session = DictationTestSession()
    var gate: DictationTestGate<any DictationSpeechSession>?
    var fails = false
    var failsWhileDownloading = false
    private(set) var loads = 0
    private(set) var downloading: (@MainActor (Bool) -> Void)?
    func prepare(downloading: @escaping @MainActor (Bool) -> Void) async throws -> any DictationSpeechSession {
        loads += 1
        self.downloading = downloading
        if fails {
            if failsWhileDownloading { downloading(true) }
            throw DictationTestError.failed
        }
        if let gate { return await gate.value() }
        return session
    }
}

@MainActor
final class DictationTestPolisher: DictationPolishing {
    var result = DictationPolishResult.polished(PasteText("polished")!)
    var requests: [DictationPolishRequest] = []
    var gate: DictationTestGate<DictationPolishResult>?
    var preparationGate: DictationTestGate<Void>?
    var stopped = false
    func prepare() async { if let preparationGate { await preparationGate.value() } }
    func polish(_ request: DictationPolishRequest) async -> DictationPolishResult {
        requests.append(request)
        if let gate { return await gate.value() }
        return result
    }
    func stop() { stopped = true }
}

@MainActor
final class DictationTestPaste: DictationPasting {
    var texts: [PasteText] = []
    var failure: Error?
    var gate: DictationTestGate<Void>?
    private(set) var isBusy = false
    private var idle: [CheckedContinuation<Void, Never>] = []
    func paste(_ text: PasteText) async throws {
        texts.append(text)
        isBusy = true
        defer {
            isBusy = false
            idle.forEach { $0.resume() }
            idle = []
        }
        if let gate { await gate.value() }
        if let failure { throw failure }
    }
    func whenIdle() async {
        guard isBusy else { return }
        await withCheckedContinuation { idle.append($0) }
    }
}

@MainActor
final class DictationTestTargeting: DictationTargeting {
    static func textField(_ id: Int) -> DictationField {
        DictationField(element: id, window: id, role: "AXTextArea", frame: CGRect(x: 0, y: 0, width: 300, height: 20))
    }

    var app: DictationFrontApp? = .init(pid: 1, name: "Editor")
    /// Nil stands for Accessibility off or a field that cannot be read.
    var field: DictationField? = textField(1)
    private(set) var targetReads: [Int32?] = []
    private(set) var fieldReads: [Int32] = []
    var fieldGate: DictationTestGate<Void>?
    func frontApp() -> DictationFrontApp? { app }
    func target(in app: DictationFrontApp?) async -> DictationTarget {
        targetReads.append(app?.pid)
        return DictationTarget(app: app, field: field, precedingText: nil)
    }
    func focusedField(pid: Int32) async -> DictationField? {
        fieldReads.append(pid)
        if let fieldGate { await fieldGate.value() }
        return field
    }
}

@MainActor
final class DictationFixture {
    let clock = DictationTestClock()
    let keys = DictationTestKeys()
    let recorder = DictationTestRecorder()
    let microphones = TestMicrophones()
    let speech = DictationTestSpeech()
    let polisher = DictationTestPolisher()
    let paste = DictationTestPaste()
    let targeting = DictationTestTargeting()
    var pasteOverride: (any DictationPasting)?
    var selectedMicrophones: [MicrophoneDevice?] = []
    var preparedHeard: [String] = []
    var textGate: DictationTestGate<Void>?
    var noContent = false
    var finalText: PasteText?
    var kept: [PasteText] = []
    /// False stands for Clipboard History that is off or refuses the text.
    var historyTakesText = true
    init() {
        microphones.devices = MicrophoneDevices(all: [], systemDefault: nil)
    }
    lazy var controller = DictationController(
        keys: keys, recorder: recorder, microphones: microphones,
        selectMicrophone: { self.selectedMicrophones.append($0) },
        speech: speech, polisher: polisher, paster: pasteOverride ?? paste,
        targeting: targeting, now: { self.clock.now }, schedule: clock.schedule,
        prepareText: { heard, _, target in
            self.preparedHeard.append(heard)
            if let textGate = self.textGate { await textGate.value() }
            if self.noContent { return nil }
            if let finalText = self.finalText { return .final(finalText) }
            return .polish(DictationPolishRequest(localText: PasteText("local")!, correctSpellings: ["Mysli"],
                                                appName: target.app?.name ?? "", precedingText: nil))
        },
        keepUnpasted: {
            self.kept.append($0)
            return self.historyTakesText
        }
    )

    func enable() async {
        let ready = DictationTestGate<Void>()
        controller.onChange = { if self.controller.presentation == .idle { ready.resume(()) } }
        controller.setEnabled(true)
        if controller.presentation != .idle { await ready.value() }
        controller.onChange = nil
    }

    func hold(_ seconds: Double = 0.3) {
        controller.receive(.pressed)
        clock.now += seconds
        release()
    }

    /// The recording goes on for a moment after the key release.
    func release() {
        controller.receive(.released)
        clock.advance(to: clock.now + 0.15)
    }

    func waitFor(_ expected: DictationPresentation) async {
        await waitUntil { $0 == expected }
    }

    /// Waits until the dictation ends, with or without a paste.
    func waitUntilDone() async {
        await waitUntil { ![.transcribing, .polishing, .stillWorking].contains($0) }
    }

    private func waitUntil(_ matches: @escaping (DictationPresentation) -> Bool) async {
        if matches(controller.presentation) { return }
        await withCheckedContinuation { continuation in
            controller.onChange = {
                if matches(self.controller.presentation) {
                    self.controller.onChange = nil
                    continuation.resume()
                }
            }
        }
    }
}
