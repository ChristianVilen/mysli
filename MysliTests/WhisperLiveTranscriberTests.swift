import AVFAudio
import os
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
            SampleTranscription(text: "Moi kaikille", languageCode: "fi"),
            SampleTranscription(text: "Good morning", languageCode: "en"),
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
            SampleTranscription(text: "We are talking about", languageCode: "en"),
            SampleTranscription(text: "We are talking about the release plan.", languageCode: "en"),
        ]
        let sut = WhisperLiveTranscriber(
            recognizer: recognizer,
            minSpeechDuration: 0.4,
            pauseGapDuration: 0.4,
            maxChunkDuration: 4.0,
            minFlushDuration: 0.3,
            draftInterval: 1.0
        )

        let results = try await draftThenFinal(sut)

        XCTAssertEqual(results.count, 2)
        XCTAssertFalse(results[0].isFinal)
        XCTAssertEqual(results[0].phrases.first?.text, "We are talking about")
        XCTAssertTrue(results[1].isFinal)
        XCTAssertEqual(results[1].phrases.first?.text, "We are talking about the release plan.")
    }

    func testWithoutAPinEachFinalChunkIsMeasuredAndTranscribedInTheLiveMajorityLanguage() async throws {
        let recognizer = FakeAutomaticRecognizer(available: true)
        recognizer.session.detections = Array(repeating: .success(finnish), count: 4)

        _ = try await finals(4, from: recognizer)

        XCTAssertEqual(recognizer.session.detectCount, 4)
        XCTAssertEqual(recognizer.session.requestedLanguages, ["en", "en", "fi", "fi"])
    }

    func testAFailedDetectionSkipsOnlyItsChunk() async throws {
        let recognizer = FakeAutomaticRecognizer(available: true)
        recognizer.session.detections = [.failure(MeetingStepError("Detection failed."))]
            + Array(repeating: .success(finnish), count: 3)

        let results = try await finals(4, from: recognizer)

        XCTAssertEqual(results.map(\.phrases.isEmpty), [true, false, false, false])
        XCTAssertEqual(recognizer.session.requestedLanguages, ["en", "en", "fi"])
    }

    func testAPinnedLanguageWinsAndNothingIsMeasured() async throws {
        let recognizer = FakeAutomaticRecognizer(available: true)

        _ = try await finals(2, from: recognizer, pinned: "sv")

        XCTAssertEqual(recognizer.session.detectCount, 0)
        XCTAssertEqual(recognizer.session.requestedLanguages, ["sv", "sv"])
    }

    func testADraftIsNotMeasured() async throws {
        let recognizer = FakeAutomaticRecognizer(available: true)
        recognizer.session.replies = [SampleTranscription(text: "We are", languageCode: "en"),
                                      SampleTranscription(text: "We are here.", languageCode: "en")]
        let sut = WhisperLiveTranscriber(recognizer: recognizer, minSpeechDuration: 0.4, pauseGapDuration: 0.4,
                                         maxChunkDuration: 4.0, minFlushDuration: 0.3, draftInterval: 1.0)

        let results = try await draftThenFinal(sut)

        XCTAssertEqual(results.map(\.isFinal), [false, true])
        XCTAssertEqual(recognizer.session.detectCount, 1)
    }

    private let finnish = LanguageDetection(topLanguage: "fi", logProbabilities: ["fi": log(0.99)])

    /// `count` final chunks of 0.5 s of speech on the microphone, one each second, and every result.
    private func finals(_ count: Int, from recognizer: FakeAutomaticRecognizer,
                        pinned: String? = nil) async throws -> [LiveResult] {
        recognizer.session.replies = Array(repeating: SampleTranscription(text: "Hello", languageCode: nil), count: count)
        let sut = WhisperLiveTranscriber(recognizer: recognizer, minSpeechDuration: 0.4, pauseGapDuration: 0.2,
                                         maxChunkDuration: 2.0, minFlushDuration: 0.3)
        let mic = LiveAudioFeed()
        let stream = sut.updates(audio: [.microphone: mic.audio], languageOverride: { pinned })
        for index in 0..<count {
            let start = Double(index)
            mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.5, amplitude: 0.25), filePosition: start, rms: 0.25))
            mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.25, amplitude: 0), filePosition: start + 0.5, rms: 0))
        }
        mic.finish()
        var results: [LiveResult] = []
        for await update in stream {
            if case .result(let result) = update { results.append(result) }
        }
        return results
    }

    func testAFinalChunkWithoutTextStillSendsAnEmptyFinalSoItsDraftEnds() async throws {
        let recognizer = FakeAutomaticRecognizer(available: true)
        recognizer.session.replies = [SampleTranscription(text: "We are talking about", languageCode: "en")]
        let sut = WhisperLiveTranscriber(recognizer: recognizer, minSpeechDuration: 0.4, pauseGapDuration: 0.4,
                                         maxChunkDuration: 4.0, minFlushDuration: 0.3, draftInterval: 1.0)

        let results = try await draftThenFinal(sut)

        XCTAssertEqual(results.map(\.isFinal), [false, true])
        XCTAssertEqual(results.last?.phrases, [])
        XCTAssertEqual(results.last?.start, results.first?.start)
    }

    func testAFinalChunkThatIsQuietOverallStillGoesOutWhenItsDraftWasSent() async throws {
        let recognizer = FakeAutomaticRecognizer(available: true)
        recognizer.session.replies = [SampleTranscription(text: "We are talking about", languageCode: "en"),
                                      SampleTranscription(text: "We are talking about it.", languageCode: "en")]
        let sut = WhisperLiveTranscriber(recognizer: recognizer, minSpeechDuration: 0.4, pauseGapDuration: 4.4,
                                         maxChunkDuration: 10.0, minFlushDuration: 0.3, draftInterval: 1.0,
                                         silencePeakThreshold: 0.24)
        let mic = LiveAudioFeed()
        let stream = sut.updates(audio: [.microphone: mic.audio])
        mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.6, amplitude: 0.25), filePosition: 0.0, rms: 0.25))
        mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.6, amplitude: 0.25), filePosition: 0.6, rms: 0.25))

        var results: [LiveResult] = []
        for await update in stream {
            guard case .result(let result) = update else { continue }
            results.append(result)
            guard results.count == 1 else { continue }
            // 4.8 s of silence ends the chunk, and makes its RMS less than half the threshold.
            let silence = try makeInt16Buffer(seconds: 0.4, amplitude: 0)
            for index in 0..<12 {
                mic.offer(WrittenAudio(buffer: silence, filePosition: 1.2 + Double(index) * 0.4, rms: 0))
            }
            mic.finish()
        }

        XCTAssertEqual(results.map(\.isFinal), [false, true])
        XCTAssertEqual(results.last?.phrases.first?.text, "We are talking about it.")
    }

    func testThePendingQueueKeepsEveryFinalAndOnlyTheNewestWaitingDraftOfEachTrack() {
        let queue = WhisperLiveTranscriber.PendingChunks()
        func chunk(_ track: MeetingTrack, _ start: TimeInterval, isFinal: Bool) -> WhisperLiveTranscriber.PendingChunk {
            WhisperLiveTranscriber.PendingChunk(track: track, start: start, end: start + 1, samples: [], isFinal: isFinal)
        }
        for start in 0..<12 { queue.add(chunk(.microphone, TimeInterval(start), isFinal: true)) }
        queue.add(chunk(.system, 20, isFinal: false))
        queue.add(chunk(.microphone, 12, isFinal: false))
        queue.add(chunk(.system, 20, isFinal: false))
        queue.add(chunk(.microphone, 12, isFinal: true))

        var taken: [WhisperLiveTranscriber.PendingChunk] = []
        while let next = queue.next() { taken.append(next) }

        XCTAssertEqual(taken.filter { $0.track == .microphone }.map(\.start), (0...12).map(TimeInterval.init))
        XCTAssertTrue(taken.filter { $0.track == .microphone }.allSatisfy(\.isFinal))
        XCTAssertEqual(taken.filter { $0.track == .system }.map(\.isFinal), [false])
    }

    func testPendingChunksCapsBufferedFinalSamplesAndPreservesOverflowedFinalsAsEmptyMarkers() {
        let queue = WhisperLiveTranscriber.PendingChunks(maxBufferedFinals: 2)
        for start in 0..<4 {
            queue.add(WhisperLiveTranscriber.PendingChunk(track: .microphone, start: TimeInterval(start),
                                                          end: TimeInterval(start + 1), samples: [0.25], isFinal: true))
        }

        var taken: [WhisperLiveTranscriber.PendingChunk] = []
        while let next = queue.next() { taken.append(next) }

        XCTAssertEqual(taken.map(\.start), [0, 1, 2, 3])
        XCTAssertTrue(taken.allSatisfy(\.isFinal))
        XCTAssertEqual(taken.map { $0.samples.isEmpty }, [true, true, false, false])
    }

    func testOverflowedEmptyFinalSkipsRecognitionAndStillEmitsAnEmptyFinal() async throws {
        let recognizer = FakeAutomaticRecognizer(available: true)
        recognizer.session.replies = [
            SampleTranscription(text: "First", languageCode: "en"),
            SampleTranscription(text: "Third", languageCode: "en"),
        ]
        let (firstStarted, markFirstStarted) = AsyncStream.makeStream(of: Void.self)
        let (releaseFirst, allowFirstToFinish) = AsyncStream.makeStream(of: Void.self)
        recognizer.session.onFirstTranscribe = {
            markFirstStarted.yield()
            markFirstStarted.finish()
            for await _ in releaseFirst { break }
        }
        let sut = WhisperLiveTranscriber(
            recognizer: recognizer,
            minSpeechDuration: 0.4,
            pauseGapDuration: 0.2,
            maxChunkDuration: 2.0,
            minFlushDuration: 0.3,
            maxBufferedFinals: 1
        )
        let speech = try makeInt16Buffer(seconds: 0.5, amplitude: 0.25)
        let pause = try makeInt16Buffer(seconds: 0.25, amplitude: 0)
        let items: [WrittenAudio] = [
            WrittenAudio(buffer: speech, filePosition: 0.0, rms: 0.25),
            WrittenAudio(buffer: pause, filePosition: 0.5, rms: 0),
            WrittenAudio(buffer: speech, filePosition: 1.0, rms: 0.25),
            WrittenAudio(buffer: pause, filePosition: 1.5, rms: 0),
            WrittenAudio(buffer: speech, filePosition: 2.0, rms: 0.25),
            WrittenAudio(buffer: pause, filePosition: 2.5, rms: 0),
        ]
        let pulls = OSAllocatedUnfairLock(initialState: 0)
        let audio = AsyncStream<WrittenAudio>(unfolding: {
            let index = pulls.withLock { current -> Int in
                defer { current += 1 }
                return current
            }
            if index == 2 {
                for await _ in firstStarted { break }
            }
            guard index < items.count else {
                allowFirstToFinish.yield()
                allowFirstToFinish.finish()
                return nil
            }
            return items[index]
        })

        var results: [LiveResult] = []
        for await update in sut.updates(audio: [.microphone: audio]) {
            if case .result(let result) = update { results.append(result) }
        }

        XCTAssertEqual(results.count, 3)
        XCTAssertEqual(results.map(\.isFinal), [true, true, true])
        XCTAssertEqual(results.map { $0.phrases.first?.text }, ["First", nil, "Third"])
        XCTAssertEqual(recognizer.session.detectCount, 2)
        XCTAssertEqual(recognizer.session.requestedLanguages.count, 2)
    }

    func testQuietChunksBelowSpeechPeakDoNotCallDetectLanguageOrDiluteMajority() async throws {
        let recognizer = FakeAutomaticRecognizer(available: true)
        recognizer.session.detections = Array(repeating: .success(finnish), count: 3)
        recognizer.session.replies = Array(repeating: SampleTranscription(text: "Hello", languageCode: nil), count: 6)
        let sut = WhisperLiveTranscriber(recognizer: recognizer, minSpeechDuration: 0.4, pauseGapDuration: 0.2,
                                         maxChunkDuration: 2.0, minFlushDuration: 0.3)
        let mic = LiveAudioFeed()
        let stream = sut.updates(audio: [.microphone: mic.audio])

        for index in 0..<3 {
            let start = Double(index)
            mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.5, amplitude: 0.005), filePosition: start, rms: 0.005))
            mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.25, amplitude: 0), filePosition: start + 0.5, rms: 0))
        }
        for index in 3..<6 {
            let start = Double(index)
            mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.5, amplitude: 0.25), filePosition: start, rms: 0.25))
            mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.25, amplitude: 0), filePosition: start + 0.5, rms: 0))
        }
        mic.finish()

        for await _ in stream {}

        XCTAssertEqual(recognizer.session.detectCount, 3)
        XCTAssertEqual(recognizer.session.requestedLanguages, ["en", "en", "en", "en", "en", "fi"])
    }

    /// 1.2 s of continuous speech makes a draft. The stream ends only after the draft result, so its
    /// final chunk cannot replace the draft while the draft waits.
    private func draftThenFinal(_ sut: WhisperLiveTranscriber) async throws -> [LiveResult] {
        let mic = LiveAudioFeed()
        let stream = sut.updates(audio: [.microphone: mic.audio])
        mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.6, amplitude: 0.25), filePosition: 0.0, rms: 0.25))
        mic.offer(WrittenAudio(buffer: try makeInt16Buffer(seconds: 0.6, amplitude: 0.25), filePosition: 0.6, rms: 0.25))

        var results: [LiveResult] = []
        for await update in stream {
            guard case .result(let result) = update else { continue }
            results.append(result)
            if results.count == 1 { mic.finish() }
        }
        return results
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
    var replies: [SampleTranscription] = []
    /// What each `detectLanguage` returns or throws, in order. Nil when it runs out.
    var detections: [Result<LanguageDetection?, Error>] = []
    var onFirstTranscribe: (@Sendable () async -> Void)?
    private(set) var detectCount = 0
    private(set) var requestedLanguages: [String?] = []
    private var index = 0

    func detectLanguage(samples: [Float]) async throws -> LanguageDetection? {
        try lock.withLock {
            detectCount += 1
            return try detections.isEmpty ? nil : detections.removeFirst().get()
        }
    }

    func transcribeLive(samples: [Float], languageCode: String?) async throws -> SampleTranscription? {
        let hook: (@Sendable () async -> Void)? = lock.withLock {
            let current = onFirstTranscribe
            onFirstTranscribe = nil
            return current
        }
        if let hook { await hook() }
        return lock.withLock {
            requestedLanguages.append(languageCode)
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
