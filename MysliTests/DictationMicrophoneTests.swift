import AVFAudio
import XCTest
import os
@testable import Mysli

final class DictationMicrophoneTests: XCTestCase {
    @MainActor
    func testSealRetainsTheFinalSignalAtANonIntegralRate() async throws {
        let source = FakeDictationAudioSource()
        let queue = DispatchQueue(label: "dictation.test")
        let microphone = DictationMicrophone(microphones: DictationTestMicrophones(), selectedMicrophone: { nil },
                                             authorized: { true }, makeSource: { source }, queue: queue,
                                             startMeter: { _ in {} })
        let capture = try microphone.begin(started: {}, level: { _ in }, failed: { _ in XCTFail("Unexpected failure") })
        await source.started.value()
        XCTAssertNil(source.device)
        for index in 0..<10 {
            let buffer = try Self.pcm(frames: 1_024, rate: 44_100, channels: [0])
            if index == 9 {
                for frame in 1_008..<1_024 { buffer.floatChannelData![0][frame] = 0.8 }
            }
            source.receive?(buffer)
        }
        capture.seal()
        let audio = try await capture.audio()
        XCTAssertGreaterThan(audio.samples.suffix(16).map { abs($0) }.max() ?? 0, 0.5)
        XCTAssertGreaterThan(audio.evidence.peak, 0.5)
        XCTAssertGreaterThan(audio.evidence.voicedSeconds, 0)
        let repeated = try await capture.audio()
        XCTAssertEqual(repeated.samples, audio.samples)
        XCTAssertEqual(repeated.evidence.peak, audio.evidence.peak)
    }

    func testResamplingRetainsTheFrameCountAcrossBufferBoundaries() throws {
        let accumulator = DictationPCMAccumulator()
        try accumulator.append(Self.pcm(frames: 480, rate: 48_000, channels: [0.25]))
        try accumulator.append(Self.pcm(frames: 480, rate: 48_000, channels: [0.25]))
        let audio = try accumulator.finish()
        XCTAssertEqual(audio.samples.count, 331)
        XCTAssertEqual(audio.samples[160], 0.25, accuracy: 0.001)
    }

    @MainActor
    func testMeterUsesTheMeetingScaleAndExpiresAfterHalfASecond() async throws {
        let source = FakeDictationAudioSource()
        let queue = DispatchQueue(label: "dictation.test")
        let timer = ManualAudioMeter()
        let values = DictationTestGate<Float>()
        let microphone = DictationMicrophone(microphones: DictationTestMicrophones(), selectedMicrophone: { nil },
                                             authorized: { true }, makeSource: { source }, queue: queue,
                                             now: { timer.now }, startMeter: timer.start)
        let capture = try microphone.begin(started: {}, level: { values.resume($0) }, failed: { _ in XCTFail("Unexpected failure") })
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
        source.receive?(try Self.pcm(frames: 320, rate: 16_000, channels: [0.01]))
        timer.tick()
        let fresh = await values.value()
        XCTAssertEqual(fresh, 1.0 / 3, accuracy: 0.001)
        timer.now = 0.5
        timer.tick()
        let stale = await values.value()
        XCTAssertEqual(stale, 0)
        capture.cancel()
    }
    func testStereo48kIsConvertedToBoundedMono16kSamples() throws {
        let accumulator = DictationPCMAccumulator(maximumSamples: 320)
        try accumulator.append(Self.pcm(frames: 1_920, rate: 48_000, channels: [0.2, 0.4]))
        let audio = try accumulator.finish()
        XCTAssertEqual(audio.samples.count, 320)
        XCTAssertEqual(audio.samples[160], 0.3, accuracy: 0.001)
        XCTAssertEqual(audio.evidence.voicedSeconds, 0.02, accuracy: 0.0001)
        XCTAssertGreaterThan(audio.evidence.peak, 0.29)
    }

    func testEveryChannelOfAMultichannelMicrophoneIsHeardAndTheSumIsClamped() throws {
        for (levels, expected) in [([0, 0, 0.25, 0] as [Float], 0.25 as Float), ([0.5, 0.5, 0.5], 1)] {
            let accumulator = DictationPCMAccumulator()
            try accumulator.append(Self.discretePCM(frames: 320, rate: 16_000, channels: levels))
            let audio = try accumulator.finish()
            XCTAssertEqual(audio.samples.count, 320)
            XCTAssertEqual(audio.samples[160], expected, accuracy: 0.001)
        }
    }

    func testAcousticEvidenceUsesWindowsAndRejectsSilenceAndQuietNoise() throws {
        let silent = DictationPCMAccumulator()
        try silent.append(Self.pcm(frames: 320, rate: 16_000, channels: [0]))
        let silence = try silent.finish()
        XCTAssertEqual(silence.evidence.voicedSeconds, 0)
        XCTAssertEqual(silence.evidence.peak, 0)
        let quiet = DictationPCMAccumulator()
        try quiet.append(Self.pcm(frames: 320, rate: 16_000, channels: [0.0049]))
        XCTAssertEqual(try quiet.finish().evidence.voicedSeconds, 0)
        let speech = DictationPCMAccumulator()
        try speech.append(Self.pcm(frames: 160, rate: 16_000, channels: [0.005]))
        try speech.append(Self.pcm(frames: 160, rate: 16_000, channels: [0.005]))
        let audio = try speech.finish()
        XCTAssertEqual(audio.evidence.voicedSeconds, 0.02)
        XCTAssertEqual(audio.evidence.peak, 0.005, accuracy: 0.00001)
    }

    @MainActor
    func testSealBeforeStartupReturnsEmptyAudioWithoutOpeningTheDevice() async throws {
        let source = FakeDictationAudioSource()
        let queue = DispatchQueue(label: "dictation.test")
        queue.suspend()
        let microphone = DictationMicrophone(microphones: DictationTestMicrophones(), selectedMicrophone: { nil },
                                             authorized: { true }, makeSource: { source }, queue: queue,
                                             startMeter: { _ in {} })
        let capture = try microphone.begin(started: {}, level: { _ in }, failed: { _ in XCTFail("Unexpected failure") })
        capture.seal()
        queue.resume()
        let audio = try await capture.audio()
        XCTAssertEqual(audio.samples, [])
        XCTAssertEqual(source.starts, 0)
    }

    @MainActor
    func testStartupFailureAndASecondDeviceChangeNotifyTheOwnerWithoutRelease() async throws {
        for failsDuringStart in [true, false] {
            let source = FakeDictationAudioSource()
            source.failsDuringStart = failsDuringStart
            let failure = DictationTestGate<DictationCaptureFailure>()
            let microphone = DictationMicrophone(microphones: DictationTestMicrophones(), selectedMicrophone: { nil },
                                                 authorized: { true }, makeSource: { source }, startMeter: { _ in {} })
            let capture = try microphone.begin(started: {}, level: { _ in }, failed: { failure.resume($0) })
            if !failsDuringStart {
                await source.started.value()
                source.failed?()
                source.failed?()
            }
            let error = await failure.value()
            guard case .device = error else { XCTFail("Wrong failure"); return }
            do { _ = try await capture.audio(); XCTFail("Failed capture returned audio") }
            catch DictationCaptureFailure.device {}
            XCTAssertEqual(source.starts, failsDuringStart ? 1 : 2)
            XCTAssertEqual(source.stops, source.starts)
        }
    }

    @MainActor
    func testADeviceChangeRestartsTheMicrophoneOnceAndKeepsTheSoundFromBeforeIt() async throws {
        let first = FakeDictationAudioSource(), second = FakeDictationAudioSource()
        var sources = [first, second]
        let queue = DispatchQueue(label: "dictation.test")
        let microphone = DictationMicrophone(microphones: DictationTestMicrophones(), selectedMicrophone: { nil },
                                             authorized: { true }, makeSource: { sources.removeFirst() }, queue: queue,
                                             startMeter: { _ in {} })
        let heard = DictationTestGate<Void>()
        var starts = 0
        let capture = try microphone.begin(started: { starts += 1; heard.resume(()) }, level: { _ in },
                                           failed: { _ in XCTFail("Unexpected failure") })
        await first.started.value()
        first.receive?(try Self.pcm(frames: 320, rate: 16_000, channels: [0.25]))
        await heard.value()
        first.failed?()
        await second.started.value()
        // A late notification of the old engine must not use up the new one.
        first.failed?()
        second.receive?(try Self.pcm(frames: 480, rate: 24_000, channels: [0.5]))
        capture.seal()
        let audio = try await capture.audio()
        XCTAssertGreaterThan(audio.samples.count, 600)
        XCTAssertEqual(audio.samples[160], 0.25, accuracy: 0.001)
        XCTAssertEqual(audio.samples[480], 0.5, accuracy: 0.01)
        XCTAssertEqual([first.stops, second.stops, starts], [1, 1, 1])
    }

    @MainActor
    func testCaptureOpensTheResolvedMicrophoneAndNamesIt() async throws {
        let source = FakeDictationAudioSource()
        let microphones = DictationTestMicrophones()
        let microphone = DictationMicrophone(microphones: microphones, selectedMicrophone: { DictationTestMicrophones.desk },
                                             authorized: { true }, makeSource: { source }, startMeter: { _ in {} })
        XCTAssertEqual(microphones.reads, 0)
        let capture = try microphone.begin(started: {}, level: { _ in }, failed: { _ in XCTFail("Unexpected failure") })
        await source.started.value()
        XCTAssertEqual(microphones.reads, 1)
        XCTAssertEqual(source.device, "desk")
        XCTAssertEqual(capture.microphoneName, "Desk Mic")
        capture.cancel()
    }

    @MainActor
    func testMissingGrantDoesNotCreateASource() throws {
        let microphone = DictationMicrophone(microphones: DictationTestMicrophones(), selectedMicrophone: { nil },
                                             authorized: { false }, makeSource: {
            XCTFail("Permission check opened microphone")
            return FakeDictationAudioSource()
        })
        XCTAssertThrowsError(try microphone.begin(started: {}, level: { _ in }, failed: { _ in })) { error in
            guard case DictationCaptureFailure.permission = error else { XCTFail("Wrong error"); return }
        }
    }

    @MainActor
    func testSealPreservesAcceptedBuffersAndRejectsLaterBuffers() async throws {
        let source = FakeDictationAudioSource()
        let queue = DispatchQueue(label: "dictation.test")
        let microphone = DictationMicrophone(microphones: DictationTestMicrophones(), selectedMicrophone: { nil },
                                             authorized: { true }, makeSource: { source }, queue: queue,
                                             startMeter: { _ in {} })
        let capture = try microphone.begin(started: {}, level: { _ in }, failed: { _ in XCTFail("Unexpected capture failure") })
        await source.started.value()
        queue.suspend()
        source.receive?(try Self.pcm(frames: 320, rate: 16_000, channels: [0.25]))
        capture.seal()
        source.receive?(try Self.pcm(frames: 320, rate: 16_000, channels: [0.5]))
        queue.resume()
        let audio = try await capture.audio()
        XCTAssertEqual(audio.samples.count, 320)
        XCTAssertEqual(audio.samples[160], 0.25, accuracy: 0.001)
        XCTAssertEqual(source.stops, 1)
        source.failed?()
        let completed = try await capture.audio()
        XCTAssertEqual(completed.samples.count, 320)
    }

    @MainActor
    func testCancellationDiscardsAcceptedAudioBeforeConversion() async throws {
        let source = FakeDictationAudioSource()
        let queue = DispatchQueue(label: "dictation.test")
        let microphone = DictationMicrophone(microphones: DictationTestMicrophones(), selectedMicrophone: { nil },
                                             authorized: { true }, makeSource: { source }, queue: queue,
                                             startMeter: { _ in {} })
        let capture = try microphone.begin(started: {}, level: { _ in }, failed: { _ in XCTFail("Unexpected failure") })
        await source.started.value()
        queue.suspend()
        source.receive?(try Self.pcm(frames: 320, rate: 16_000, channels: [0.25]))
        capture.cancel()
        queue.resume()
        do { _ = try await capture.audio(); XCTFail("Cancelled samples returned") } catch is CancellationError {}
        XCTAssertEqual(source.stops, 1)
    }

    @MainActor
    func testCancelBeforeStartupCannotReopenTheMicrophone() async throws {
        let source = FakeDictationAudioSource()
        let queue = DispatchQueue(label: "dictation.test")
        queue.suspend()
        let microphone = DictationMicrophone(microphones: DictationTestMicrophones(), selectedMicrophone: { nil },
                                             authorized: { true }, makeSource: { source }, queue: queue,
                                             startMeter: { _ in {} })
        let capture = try microphone.begin(started: {}, level: { _ in }, failed: { _ in XCTFail("Unexpected capture failure") })
        capture.cancel()
        queue.resume()
        do { _ = try await capture.audio(); XCTFail("Cancelled audio returned") }
        catch is CancellationError {}
        XCTAssertEqual(source.starts, 0)
    }

    @MainActor
    func testZeroFrameCallbacksAreIgnoredWithoutFailingConversion() async throws {
        let source = FakeDictationAudioSource()
        let queue = DispatchQueue(label: "dictation.test")
        let microphone = DictationMicrophone(microphones: DictationTestMicrophones(), selectedMicrophone: { nil },
                                             authorized: { true }, makeSource: { source }, queue: queue,
                                             startMeter: { _ in {} })
        let capture = try microphone.begin(started: {}, level: { _ in }, failed: { _ in XCTFail("Zero-frame buffer must not fail capture") })
        await source.started.value()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let zeroCapacity = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 0))
        source.receive?(zeroCapacity)
        source.receive?(try Self.pcm(frames: 0, rate: 16_000, channels: [0.5]))
        source.receive?(try Self.pcm(frames: 320, rate: 16_000, channels: [0.25]))
        source.receive?(zeroCapacity)
        capture.seal()
        let audio = try await capture.audio()
        XCTAssertEqual(audio.samples.count, 320)
        XCTAssertEqual(audio.samples[160], 0.25, accuracy: 0.001)
    }

    static func pcm(frames: Int, rate: Double, channels: [Float]) throws -> AVAudioPCMBuffer {
        try pcm(frames: frames, channels: channels, format: XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels.count))))
    }

    /// The layout of a microphone with more than two channels.
    static func discretePCM(frames: Int, rate: Double, channels: [Float]) throws -> AVAudioPCMBuffer {
        let layout = try XCTUnwrap(AVAudioChannelLayout(
            layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | AudioChannelLayoutTag(channels.count)))
        return try pcm(frames: frames, channels: channels, format: AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: rate, interleaved: false, channelLayout: layout))
    }

    private static func pcm(frames: Int, channels: [Float], format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        for (index, value) in channels.enumerated() {
            buffer.floatChannelData![index].initialize(repeating: value, count: frames)
        }
        return buffer
    }
}

private final class ManualAudioMeter: @unchecked Sendable {
    private let time = OSAllocatedUnfairLock(initialState: 0.0)
    private let callback = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    var now: Double {
        get { time.withLock { $0 } }
        set { time.withLock { $0 = newValue } }
    }
    func start(_ tick: @escaping @Sendable () -> Void) -> () -> Void {
        callback.withLock { $0 = tick }
        return { self.callback.withLock { $0 = nil } }
    }
    func tick() { callback.withLock { $0 }?() }
}

private final class FakeDictationAudioSource: DictationAudioSource, @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var receive: ((AVAudioPCMBuffer) -> Void)?
        var starts = 0
        var stops = 0
        var device: String?
        var failsDuringStart = false
        var failed: (() -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    let started = AudioTestSignal()

    var receive: ((AVAudioPCMBuffer) -> Void)? {
        get { state.withLockUnchecked { $0.receive } }
        set { state.withLockUnchecked { $0.receive = newValue } }
    }
    var starts: Int {
        get { state.withLock { $0.starts } }
        set { state.withLock { $0.starts = newValue } }
    }
    var stops: Int {
        get { state.withLock { $0.stops } }
        set { state.withLock { $0.stops = newValue } }
    }
    var device: String? {
        get { state.withLock { $0.device } }
        set { state.withLock { $0.device = newValue } }
    }
    var failsDuringStart: Bool {
        get { state.withLock { $0.failsDuringStart } }
        set { state.withLock { $0.failsDuringStart = newValue } }
    }
    var failed: (() -> Void)? {
        get { state.withLockUnchecked { $0.failed } }
        set { state.withLockUnchecked { $0.failed = newValue } }
    }

    func start(device: String?, receive: @escaping (AVAudioPCMBuffer) -> Void, failed: @escaping () -> Void) throws {
        let shouldFail = state.withLockUnchecked { state in
            state.starts += 1
            state.device = device
            state.receive = receive
            state.failed = failed
            return state.failsDuringStart
        }
        if shouldFail { throw DictationCaptureFailure.device }
        Task { await started.send() }
    }
    func stop() { state.withLock { $0.stops += 1 } }
}
