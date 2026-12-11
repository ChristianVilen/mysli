import AVFAudio
import XCTest
@testable import Mysli

final class WhisperLiveTranscriberTests: XCTestCase {
    func testReportsUnavailableAndNeverLoadsWhenWhisperModelIsNotInstalled() async {
        let recognizer = FakeAutomaticRecognizer(available: false)
        let sut = WhisperLiveTranscriber(recognizer: recognizer)
        let feed = LiveAudioFeed()
        feed.finish()

        var updates: [LiveUpdate] = []
        for await update in sut.updates(audio: [.system: feed.audio]) {
            updates.append(update)
        }

        XCTAssertEqual(recognizer.loadCalls, 0)
        XCTAssertEqual(updates.count, 1)
        guard case .unavailable(let reason) = updates.first else {
            return XCTFail("Expected unavailable update, got \(updates)")
        }
        XCTAssertTrue(reason.contains("Whisper"))
    }

    func testSkipsSilenceEmitsSpeechOnPauseAndRetainsSingleSessionAcrossTracks() async throws {
        let recognizer = FakeAutomaticRecognizer(available: true)
        recognizer.session.replies = [
            LiveRemoteTranscription(text: "Moi kaikille", languageCode: "fi"),
            LiveRemoteTranscription(text: "Good morning", languageCode: "en"),
        ]
        let sut = WhisperLiveTranscriber(
            recognizer: recognizer,
            minSpeechDuration: 0.4,
            pauseGapDuration: 0.2,
            maxChunkDuration: 2.0,
            minFlushDuration: 0.3
        )

        let mic = LiveAudioFeed()
        let system = LiveAudioFeed()
        let stream = sut.updates(audio: [.microphone: mic.audio, .system: system.audio])

        // Leading silence should be ignored without loading the model.
        mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.3, amplitude: 0), filePosition: 0.0, rms: 0))
        // Spoken Finnish chunk followed by a pause gap triggers a flush.
        mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.5, amplitude: 0.25), filePosition: 0.3, rms: 0.25))
        mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.25, amplitude: 0), filePosition: 0.8, rms: 0))
        mic.finish()

        // Spoken English chunk on remote track flushed on stream end.
        system.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.5, amplitude: 0.25), filePosition: 1.5, rms: 0.25))
        system.finish()

        var updates: [LiveUpdate] = []
        for await update in stream {
            updates.append(update)
        }

        XCTAssertEqual(updates.first, .started)
        XCTAssertEqual(recognizer.loadCalls, 1)
        let results = updates.compactMap { update -> LiveResult? in
            if case .result(let result) = update { return result }
            return nil
        }
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(Set(results.map(\.track)), [.microphone, .system])
        let texts = Set(results.flatMap { $0.phrases.map(\.text) })
        XCTAssertEqual(texts, ["Moi kaikille", "Good morning"])
    }

    func testEmitsRollingDraftDuringContinuousSpeechBeforeFinalizing() async throws {
        let recognizer = FakeAutomaticRecognizer(available: true)
        recognizer.session.replies = [
            LiveRemoteTranscription(text: "We are talking about", languageCode: "en"),
            LiveRemoteTranscription(text: "We are talking about the release plan.", languageCode: "en"),
        ]
        let sut = WhisperLiveTranscriber(
            recognizer: recognizer,
            minSpeechDuration: 0.4,
            pauseGapDuration: 0.4,
            maxChunkDuration: 4.0,
            minFlushDuration: 0.3,
            draftInterval: 1.0
        )

        let mic = LiveAudioFeed()
        let stream = sut.updates(audio: [.microphone: mic.audio])

        // 1.2 s of continuous speech triggers a rolling draft, then stream end finalizes it.
        mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.6, amplitude: 0.25), filePosition: 0.0, rms: 0.25))
        mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.6, amplitude: 0.25), filePosition: 0.6, rms: 0.25))
        mic.finish()

        var results: [LiveResult] = []
        for await update in stream {
            if case .result(let result) = update { results.append(result) }
        }

        XCTAssertEqual(results.count, 2)
        XCTAssertFalse(results[0].isFinal)
        XCTAssertEqual(results[0].phrases.first?.text, "We are talking about")
        XCTAssertTrue(results[1].isFinal)
        XCTAssertEqual(results[1].phrases.first?.text, "We are talking about the release plan.")
    }

    func testExtractsNormalizedSamplesFromInt16PCMBuffer() throws {
        let buffer = try makeInt16Buffer(seconds: 0.01, amplitude: 0.5)
        let samples = WhisperLiveTranscriber.extractSamples(from: buffer)
        XCTAssertEqual(samples.count, 160)
        XCTAssertEqual(samples[0], 0.5, accuracy: 0.001)
    }

    private func makeInt16Buffer(seconds: Double, amplitude: Float) throws -> AVAudioPCMBuffer {
        let frameCount = AVAudioFrameCount((seconds * WhisperLiveTranscriber.sampleRate).rounded())
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: AudioTrackWriter.fileFormat, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let data = try XCTUnwrap(buffer.int16ChannelData?[0])
        let sample = Int16(max(-1, min(1, amplitude)) * 32767)
        for i in 0..<Int(frameCount) {
            data[i] = sample
        }
        return buffer
    }
}

private final class FakeAutomaticSession: LiveRemoteSession, @unchecked Sendable {
    private let lock = NSLock()
    var replies: [LiveRemoteTranscription] = []
    private var index = 0

    func transcribe(samples: [Float]) async throws -> LiveRemoteTranscription? {
        lock.withLock {
            guard index < replies.count else { return nil }
            let reply = replies[index]
            index += 1
            return reply
        }
    }

    func translateToEnglish(samples: [Float]) async throws -> String? { nil }
}

private final class FakeAutomaticRecognizer: LiveRemoteRecognizing, @unchecked Sendable {
    private let lock = NSLock()
    let available: Bool
    let session = FakeAutomaticSession()
    private(set) var loadCalls = 0

    init(available: Bool) {
        self.available = available
    }

    func isAvailable() async -> Bool { available }

    func loadSession() async throws -> any LiveRemoteSession {
        lock.withLock { loadCalls += 1 }
        return session
    }
}
