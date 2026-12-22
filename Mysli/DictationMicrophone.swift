import AudioToolbox
import AVFoundation
import os

protocol DictationAudioSource: AnyObject {
    /// `device` is a CoreAudio UID. Nil leaves the input that macOS chooses.
    /// `failed` tells that the device or its format changed, so this source gives no more sound.
    func start(device: String?, receive: @escaping (AVAudioPCMBuffer) -> Void, failed: @escaping () -> Void) throws
    func stop()
}

@MainActor
final class DictationMicrophone: DictationCapturing {
    typealias StartMeter = (@escaping @Sendable () -> Void) -> () -> Void
    private let microphones: any DictationMicrophoneListing
    private let selectedMicrophone: () -> DictationInputDevice?
    private let authorized: () -> Bool
    private let makeSource: () -> any DictationAudioSource
    private let queue: DispatchQueue
    private let startMeter: StartMeter
    private let now: @Sendable () -> Double

    init(microphones: any DictationMicrophoneListing, selectedMicrophone: @escaping () -> DictationInputDevice?,
         authorized: @escaping () -> Bool = { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
         makeSource: @escaping () -> any DictationAudioSource = { EngineMicrophone() },
         queue: DispatchQueue = DispatchQueue(label: "Mysli.dictation.audio", qos: .userInitiated),
         now: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
         startMeter: @escaping StartMeter = DictationMicrophone.startMeter) {
        self.microphones = microphones
        self.selectedMicrophone = selectedMicrophone
        self.authorized = authorized
        self.makeSource = makeSource
        self.queue = queue
        self.now = now
        self.startMeter = startMeter
    }

    func begin(started: @escaping @MainActor () -> Void,
               level: @escaping @MainActor (Float) -> Void,
               failed: @escaping @MainActor (DictationCaptureFailure) -> Void) throws -> any DictationCapture {
        guard authorized() else {
            Log.dictation.error("The microphone did not start: \(DictationCaptureFailure.permission)")
            throw DictationCaptureFailure.permission
        }
        let choice = DictationMicrophoneChoice(selected: selectedMicrophone(), devices: microphones.inputDevices())
        if choice.selectionMissing {
            Log.dictation.notice("The chosen microphone is not connected, so dictation uses the system default")
        }
        let storage = CaptureStorage(device: choice.engineDeviceUID, makeSource: makeSource, queue: queue, now: now,
                                     started: started, level: level, failed: failed)
        storage.start(startMeter: startMeter)
        return Capture(storage, microphone: choice.device)
    }

    private nonisolated static func startMeter(_ tick: @escaping @Sendable () -> Void) -> () -> Void {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: 0.1)
        timer.setEventHandler(handler: tick)
        timer.resume()
        return { timer.cancel() }
    }

    private final class Capture: DictationCapture {
        private let storage: CaptureStorage
        let microphone: DictationInputDevice?
        init(_ storage: CaptureStorage, microphone: DictationInputDevice?) {
            self.storage = storage
            self.microphone = microphone
        }
        func seal() { storage.seal() }
        func cancel() { storage.cancel() }
        func audio() async throws -> DictationAudio { try await storage.audio() }
        deinit { storage.cancel() }
    }
}

private final class CaptureStorage: @unchecked Sendable {
    // The callback makes this copy, then transfers its only mutable use to the audio queue.
    private struct CopiedPCM: @unchecked Sendable { let buffer: AVAudioPCMBuffer }
    private enum Admission { case open, sealed, completed, cancelled, failed(DictationCaptureFailure) }
    private struct Gate {
        var admission = Admission.open
        var seconds: Double = 0
        var heard = false
    }
    private let gate = OSAllocatedUnfairLock(initialState: Gate())
    private let device: String?
    private let makeSource: () -> any DictationAudioSource
    private let queue: DispatchQueue
    private let now: @Sendable () -> Double
    private let openedAt: Double
    private let started: @MainActor () -> Void
    private let level: @MainActor (Float) -> Void
    private let failed: @MainActor (DictationCaptureFailure) -> Void
    // Only the audio queue owns the engine, converter, samples, and meter.
    private var source: (any DictationAudioSource)?
    private var restarted = false
    private var accumulator = DictationPCMAccumulator()
    private var meter = RecordingAudioMeter()
    private var stopMeter: (() -> Void)?

    init(device: String?, makeSource: @escaping () -> any DictationAudioSource,
         queue: DispatchQueue, now: @escaping @Sendable () -> Double,
         started: @escaping @MainActor () -> Void,
         level: @escaping @MainActor (Float) -> Void,
         failed: @escaping @MainActor (DictationCaptureFailure) -> Void) {
        self.device = device
        self.makeSource = makeSource
        self.queue = queue
        self.now = now
        openedAt = now()
        self.started = started
        self.level = level
        self.failed = failed
    }

    func start(startMeter: @escaping DictationMicrophone.StartMeter) {
        queue.async { [self] in
            guard isOpen else { return }
            openSource()
            guard isOpen else { return }
            stopMeter = startMeter { [weak self] in
                guard let self else { return }
                self.queue.async { self.publishLevel() }
            }
        }
    }

    private func openSource() {
        let source = makeSource()
        self.source = source
        do {
            try source.start(device: device, receive: { [weak self] in self?.receive($0) },
                             failed: { [weak self, weak source] in
                guard let self else { return }
                self.queue.async { self.sourceChanged(source) }
            })
            if !isOpen { stop() }
        } catch {
            let reason = (error as? EngineMicrophone.Failure)?.description ?? ErrorTag(error).description
            Log.dictation.error("The microphone did not start: \(reason, privacy: .public)")
            fail(.device)
        }
    }

    /// A Bluetooth headset changes its format when its microphone opens, and that stops the engine. One restart
    /// takes the new format. The sound from before it stays.
    private func sourceChanged(_ changed: (any DictationAudioSource)?) {
        guard let source, source === changed, isOpen else { return }
        guard !restarted else { fail(.device); return }
        restarted = true
        Log.dictation.notice("The audio configuration changed, so the microphone starts again")
        source.stop()
        openSource()
    }

    private var isOpen: Bool { gate.withLock { if case .open = $0.admission { true } else { false } } }

    private func receive(_ input: AVAudioPCMBuffer) {
        guard isOpen, input.frameLength > 0, input.format.sampleRate > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: input.frameLength) else { return }
        copy.frameLength = input.frameLength
        let from = UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList)
        let to = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard from.count == to.count else { fail(.conversion); return }
        for index in from.indices {
            guard let source = from[index].mData, let destination = to[index].mData,
                  from[index].mDataByteSize >= to[index].mDataByteSize else { fail(.conversion); return }
            memcpy(destination, source, Int(to[index].mDataByteSize))
        }
        let receivedAt = now()
        let owned = CopiedPCM(buffer: copy)
        // Enqueue under admission's lock so seal cannot overtake an accepted buffer.
        let isFirst = gate.withLock { state in
            guard case .open = state.admission, state.seconds < 120 else { return false }
            defer { state.heard = true }
            state.seconds += Double(copy.frameLength) / copy.format.sampleRate
            queue.async { [self] in
                if case .cancelled = gate.withLock({ $0.admission }) { return }
                do {
                    let copy = owned.buffer
                    let rms = try accumulator.append(copy)
                    meter.record(rms: rms, for: .microphone, at: receivedAt)
                } catch { fail(.conversion) }
            }
            return !state.heard
        }
        guard isFirst else { return }
        Log.dictation.info("Dictation started: \(input.format.sampleRate) Hz, \(input.format.channelCount) channels, first sound after \(Int((receivedAt - openedAt) * 1000)) ms")
        Task { @MainActor in started() }
    }

    func seal() {
        gate.withLock { state in
            if case .open = state.admission { state.admission = .sealed }
            queue.async { self.stop() }
        }
    }

    func cancel() {
        gate.withLock { state in
            state.admission = .cancelled
            queue.async { self.stop(); self.accumulator = DictationPCMAccumulator() }
        }
    }

    private func fail(_ failure: DictationCaptureFailure) {
        let notify = gate.withLock { state in
            switch state.admission {
            case .cancelled, .failed, .completed: return false
            case .open, .sealed: state.admission = .failed(failure); return true
            }
        }
        guard notify else { return }
        Log.dictation.error("The dictation microphone failed: \(failure)")
        queue.async { self.stop() }
        Task { @MainActor in failed(failure) }
    }

    private func stop() {
        stopMeter?()
        stopMeter = nil
        source?.stop()
        source = nil
    }

    private func publishLevel() {
        guard isOpen else { return }
        let value = Float(meter.levels(at: now()).microphone)
        Task { @MainActor in level(value) }
    }

    @concurrent
    func audio() async throws -> DictationAudio {
        let audio: DictationAudio = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    let admission = gate.withLock { $0.admission }
                    switch admission {
                    case .cancelled: continuation.resume(throwing: CancellationError())
                    case .failed(let error): continuation.resume(throwing: error)
                    case .sealed, .completed:
                        do {
                            let audio = try accumulator.finish()
                            let completion = gate.withLock { state in
                                if case .sealed = state.admission { state.admission = .completed }
                                return state.admission
                            }
                            switch completion {
                            case .cancelled: throw CancellationError()
                            case .failed(let error): throw error
                            case .completed: continuation.resume(returning: audio)
                            case .open, .sealed: throw DictationCaptureFailure.device
                            }
                        } catch { continuation.resume(throwing: error) }
                    case .open: continuation.resume(throwing: DictationCaptureFailure.device)
                    }
                }
            }
        } onCancel: { self.cancel() }
        try Task.checkCancellation()
        if case .cancelled = gate.withLock({ $0.admission }) { throw CancellationError() }
        return audio
    }
}

private final class EngineMicrophone: DictationAudioSource {
    enum Failure: String, Error, PublicLogValue {
        case notConnected = "the device is not connected"
        case deviceRefused = "the audio engine did not take the device"
        case noFormat = "the device has no input format"
        var description: String { rawValue }
    }

    private let engine = AVAudioEngine()
    private var observation: NSObjectProtocol?
    private var installed = false

    func start(device: String?, receive: @escaping (AVAudioPCMBuffer) -> Void, failed: @escaping () -> Void) throws {
        let input = engine.inputNode
        if let device { try use(device, for: input) }
        // Read the format after the device change. A tap in a format that differs from the device raises an exception.
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw Failure.noFormat }
        input.installTap(onBus: 0, bufferSize: 1_024, format: format) { buffer, _ in receive(buffer) }
        installed = true
        try engine.start()
        observation = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                              object: engine, queue: nil) { _ in failed() }
        // A change between the start and the observer stops the engine without a notification.
        if !engine.isRunning { failed() }
    }

    /// Sets the device of this engine's own input unit only. The macOS default input does not change.
    private func use(_ uid: String, for input: AVAudioInputNode) throws {
        guard var id = CoreAudioInput.deviceID(uid: uid) else { throw Failure.notConnected }
        guard let unit = input.audioUnit else { throw Failure.deviceRefused }
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { throw Failure.deviceRefused }
    }

    func stop() {
        if let observation { NotificationCenter.default.removeObserver(observation) }
        observation = nil
        if installed { engine.inputNode.removeTap(onBus: 0); installed = false }
        engine.stop()
    }
}
