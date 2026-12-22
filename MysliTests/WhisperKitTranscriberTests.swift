import AVFAudio
import WhisperKit
import Speech
import XCTest
@testable import Mysli

final class WhisperKitTranscriberTests: XCTestCase {
    private let english = MeetingLanguage.default
    private var root: URL!
    private var client: FakeWhisperKitClient!
    private var sut: WhisperKitTranscriber!
    private var downloadsReported = 0

    override func setUpWithError() throws {
        root = try makeTemporaryDirectory().appendingPathComponent("whisper-models", isDirectory: true)
        client = FakeWhisperKitClient()
        sut = WhisperKitTranscriber(client: client, modelsFolder: root)
        downloadsReported = 0
    }

    private func download() async throws {
        try await sut.download(for: english, onStart: { self.downloadsReported += 1 })
    }

    private func errorMessage(_ work: () async throws -> Void) async -> String? {
        do {
            try await work()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func makeAudioFile(named name: String, seconds: Int, sample: Int16 = 0) throws -> URL {
        let url = try makeTemporaryDirectory().appendingPathComponent(name)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: false)
        let frames = AVAudioFrameCount(16_000 * seconds)
        if frames > 0 {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            let samples = try XCTUnwrap(buffer.int16ChannelData?[0])
            samples.initialize(repeating: sample, count: Int(frames))
            try file.write(from: buffer)
        }
        return url
    }

    func testLanguageCodeIsWhispersSpellingOfTheLanguagePart() {
        let rows: [(tag: String, code: String?)] = [
            ("en-US", "en"), ("en-GB", "en"), ("fi-FI", "fi"), ("de-DE", "de"), ("nb-NO", "no"),
            ("jv-ID", "jw"), ("fil-PH", "tl"), ("yue-HK", "yue"), ("zh-Hans-CN", "zh"), ("eo", nil),
        ]
        for row in rows {
            XCTAssertEqual(WhisperKitTranscriber.languageCode(for: Locale(identifier: row.tag)), row.code, row.tag)
        }
    }

    func testSampleAndFileSessionsShareTheLoadedModelUntilTheLastSessionEnds() async throws {
        client.segments = [TranscriptionSegment(start: 0, end: 0.5, text: " Thank you.")]
        var sampleSession: (any SampleTranscriptionSession)? = try await sut.loadSamples(for: english)
        var fileSession: (any TranscriptionSession)? = try await sut.load(for: english)
        let result = try await sampleSession!.transcribe(samples: [0.1, 0.2], languageCode: "en")
        XCTAssertEqual(result, SampleTranscription(text: " Thank you.", languageCode: "en"))
        XCTAssertEqual(client.loads.count, 1)
        sampleSession = nil
        let audio = try makeAudioFile(named: "me.caf", seconds: 1)
        let transcript = try await fileSession!.transcribe(audio)
        XCTAssertEqual(transcript.segments.map(\.text), [" Thank you."])
        XCTAssertEqual(client.sampleInputs, [[0.1, 0.2]])
        fileSession = nil
        _ = try await sut.loadSamples(for: english)
        XCTAssertEqual(client.loads.count, 2)
    }

    func testAnAutomaticDictationUsesTheLanguageOfItsFirstWindowOnlyWhenWhisperIsSure() async throws {
        client.windowSamples = 4
        client.segments = [TranscriptionSegment(start: 0, end: 1, text: "Dictation.")]
        let session = try await sut.loadSamples(for: .automatic)
        let rows: [(name: String, samples: Int, heard: LanguageDetection, language: String)] = [
            ("long and sure", 6, LanguageDetection(topLanguage: "en", logProbabilities: ["en": -0.05]), "en"),
            ("short and unsure", 3, LanguageDetection(topLanguage: "fi", logProbabilities: ["fi": log(0.6)]), "en"),
            ("short and sure", 3, LanguageDetection(topLanguage: "fi", logProbabilities: ["fi": log(0.95)]), "fi"),
        ]
        for row in rows {
            client.detections = [row.heard]
            let result = try await session.transcribe(samples: Array(repeating: 0.1, count: row.samples), languageCode: nil)
            XCTAssertEqual(result, SampleTranscription(text: "Dictation.", languageCode: row.language), row.name)
        }
        _ = try await session.transcribe(samples: [0.1], languageCode: "sv")

        XCTAssertEqual(client.detectInputs, [4, 3, 3])
        XCTAssertEqual(client.sampleLanguageCodes, ["en", "en", "fi", "sv"])
    }

    func testConcurrentAcquisitionCoalescesAndCancelledLoadDoesNotPoisonRetry() async throws {
        let loading = ControlledWhisperClient()
        let transcriber = WhisperKitTranscriber(client: loading, modelsFolder: root)
        let first = Task { try await transcriber.loadSamples(for: english) }
        await loading.entered.value()
        let second = Task { try await transcriber.load(for: english) }
        await transcriber.waitForPendingLoads(2)
        let pending = await transcriber.pendingLoads
        XCTAssertEqual(pending, 2)
        first.cancel()
        await loading.finish.send()
        do { _ = try await first.value; XCTFail("Cancelled acquisition succeeded") } catch is CancellationError {}
        var session: (any TranscriptionSession)? = try await second.value
        let audio = try makeAudioFile(named: "me.caf", seconds: 1)
        let result = try await session!.transcribe(audio)
        XCTAssertEqual(result.segments.map(\.text), ["Shared speech"])
        let loads = await loading.loads
        XCTAssertEqual(loads, 1)
        session = nil
    }

    func testCancellingWaitForPendingLoadsFinishesWithoutHanging() async {
        let transcriber = WhisperKitTranscriber(client: ControlledWhisperClient(), modelsFolder: root)
        let started = AudioTestSignal()
        let waiter = Task {
            await started.send()
            await transcriber.waitForPendingLoads(1)
        }
        await started.value()
        for _ in 0..<10 { await Task.yield() }
        waiter.cancel()
        await waiter.value
        let pending = await transcriber.pendingLoads
        XCTAssertEqual(pending, 0)
    }

    func testFailedSharedLoadCanBeRetried() async throws {
        let loading = ControlledWhisperClient()
        await loading.setFailure(true)
        await loading.finish.send()
        let transcriber = WhisperKitTranscriber(client: loading, modelsFolder: root)
        do { _ = try await transcriber.loadSamples(for: english); XCTFail("Load did not fail") }
        catch { XCTAssertEqual(error.localizedDescription, "Load failed.") }
        await loading.setFailure(false)
        let session = try await transcriber.loadSamples(for: english)
        let result = try await session.transcribe(samples: [0.2], languageCode: nil)
        XCTAssertEqual(result.text, "Shared speech")
        let loads = await loading.loads
        XCTAssertEqual(loads, 2)
    }

    func testThankYouCountsAsSilenceFromEightSecondsOn() {
        let transcript = WhisperKitTranscriber.trackTranscript([
            TranscriptSegment(start: 60, end: 61.5, text: " my weekend was pretty good"),
            TranscriptSegment(start: 70, end: 78, text: " Thank you!"),
            TranscriptSegment(start: 80, end: 87.75, text: " THANK YOU"),
            TranscriptSegment(start: 90, end: 100, text: " Thank you so much."),
            TranscriptSegment(start: 100, end: 101.25, text: " 42"),
            TranscriptSegment(start: 110, end: 111, text: " ..."),
        ], duration: 120.25)

        XCTAssertEqual(transcript, TrackTranscript(segments: [
            TranscriptSegment(start: 60, end: 61.5, text: " my weekend was pretty good"),
            TranscriptSegment(start: 80, end: 87.75, text: " THANK YOU"),
            TranscriptSegment(start: 90, end: 100, text: " Thank you so much."),
            TranscriptSegment(start: 100, end: 101.25, text: " 42"),
        ], duration: 120.25))
    }

    func testTheDecodingOptionsHaveNoPromptAndNoFirstTokenThreshold() {
        let options = WhisperKitLibrary.decodingOptions(languageCode: "fi")

        XCTAssertEqual(options.language, "fi")
        XCTAssertEqual(options.detectLanguage, false)
        XCTAssertNil(options.promptTokens)
        XCTAssertNil(options.firstTokenLogProbThreshold)
        XCTAssertEqual(options.chunkingStrategy, .vad)
        XCTAssertTrue(options.skipSpecialTokens)

        let auto = WhisperKitLibrary.decodingOptions(languageCode: nil)
        XCTAssertNil(auto.language)
        XCTAssertEqual(auto.detectLanguage, true)
    }

    func testADownloadGivesTheClientThePartialFolderAndReportsItsStartOnce() async throws {
        let neededBefore = try await sut.needsDownload(for: english)

        try await download()

        let neededAfter = try await sut.needsDownload(for: english)
        XCTAssertEqual([neededBefore, neededAfter], [true, false])
        XCTAssertEqual(downloadsReported, 1)
        XCTAssertEqual(client.downloads, [root.path + "/.large-v3-v20240930_turbo.partial"])
    }

    func testAnUnsupportedLanguageThrowsWhetherOrNotTheModelIsInstalled() async throws {
        let esperanto = MeetingLanguage.locale(Locale(identifier: "eo"))
        let beforeInstall = await errorMessage { _ = try await sut.needsDownload(for: esperanto) }
        try await download()

        let afterInstall = await errorMessage { _ = try await sut.needsDownload(for: esperanto) }

        XCTAssertEqual([beforeInstall, afterInstall], ["Whisper does not support eo.", "Whisper does not support eo."])
    }

    func testADownloadFailsWhileAnotherMysliHoldsTheLock() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let otherMysli = try FileLock.acquire(at: root.appendingPathComponent(".lock"))

        let message = await errorMessage { try await download() }

        XCTAssertEqual(message, "Another Mysli is downloading the Whisper model.")
        XCTAssertEqual(downloadsReported, 0)
        XCTAssertEqual(client.downloads, [])
        otherMysli.release()
    }

    func testLoadingExcludesTheModelCacheFromBackupsAgain() async throws {
        try await download()
        var folder = try XCTUnwrap(root)
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try folder.setResourceValues(values)

        _ = try await sut.load(for: english)

        // A new URL, because `root` can still hold the false from above (seen on macOS 27.3).
        let written = URL(fileURLWithPath: root.path, isDirectory: true)
        XCTAssertEqual(try written.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testTheSessionTranscribesInWhispersLanguageCode() async throws {
        try await download()
        client.segments = [TranscriptionSegment(start: 0.5, end: 1.25, text: " Hyvää huomenta"),
                           TranscriptionSegment(start: 1.5, end: 1.75, text: " .")]
        let audio = try makeAudioFile(named: "them.caf", seconds: 2)

        let session = try await sut.load(for: .locale(Locale(identifier: "fi-FI")))
        let transcript = try await session.transcribe(audio)

        XCTAssertEqual(client.loads, [root.path + "/large-v3-v20240930_turbo"])
        XCTAssertEqual(client.transcriptions, ["them.caf 0..<32000 in fi"])
        XCTAssertEqual(transcript, TrackTranscript(segments: [TranscriptSegment(start: 0.5, end: 1.25, text: " Hyvää huomenta")],
                                                   duration: 2))
    }

    func testAnAutomaticSessionHearsTheSpeechWindowsOfEveryTrackAndTranscribesThemAllInOneLanguage() async throws {
        let me = try makeAudioFile(named: "me.caf", seconds: 60, sample: 1_000)
        let them = try makeAudioFile(named: "them.caf", seconds: 30)
        let finnish = LanguageDetection(topLanguage: "fi", logProbabilities: ["fi": log(0.99)])
        client.detections = Array(repeating: finnish, count: 4)

        let (session, automatic) = try await sut.load(for: .automatic).fixingLanguage(from: [me, them])
        _ = try await session.transcribe(me)
        _ = try await session.transcribe(them)
        let early = try await sut.loadEarly(for: .automatic).fixingLanguage(from: [me, them]).extend(nil, of: me)

        XCTAssertEqual(automatic, "fi")
        XCTAssertEqual(client.detectInputs, [480_000, 480_000, 480_000, 480_000])
        XCTAssertEqual(client.transcriptions, ["me.caf 0..<960000 in fi", "them.caf 0..<480000 in fi", "me.caf 0..<960000 in fi"])
        XCTAssertEqual(early.source, EarlyTranscriptSource(transcriber: sut.name, language: "fi"))
    }

    func testAnAutomaticSessionSkipsAShortTrailingWindowSoItCannotDiluteTheLanguageVote() async throws {
        let me = try makeAudioFile(named: "me.caf", seconds: 31, sample: 1_000)
        client.detections = [
            LanguageDetection(topLanguage: "fi", logProbabilities: ["fi": log(0.99)]),
            LanguageDetection(topLanguage: "en", logProbabilities: ["en": log(0.6)]),
        ]

        let (_, automatic) = try await sut.load(for: .automatic).fixingLanguage(from: [me])

        XCTAssertEqual(automatic, "fi")
        XCTAssertEqual(client.detectInputs, [480_000])
    }

    func testAFixedLanguageSessionNeverDetects() async throws {
        let me = try makeAudioFile(named: "me.caf", seconds: 30, sample: 1_000)

        let (session, automatic) = try await sut.load(for: english).fixingLanguage(from: [me])
        _ = try await session.transcribe(me)
        _ = try await sut.loadEarly(for: english).fixingLanguage(from: [me]).extend(nil, of: me)

        XCTAssertNil(automatic)
        XCTAssertEqual(client.detectInputs, [])
        XCTAssertEqual(client.transcriptions, ["me.caf 0..<480000 in en", "me.caf 0..<480000 in en"])
    }

    func testAnAutomaticSessionThatDidNotFixItsLanguageNeverTranscribes() async throws {
        let me = try makeAudioFile(named: "me.caf", seconds: 30, sample: 1_000)
        let session = try await sut.load(for: .automatic)
        let earlySession = try await sut.loadEarly(for: .automatic)

        let transcribing = await errorMessage { _ = try await session.transcribe(me) }
        let extending = await errorMessage { _ = try await earlySession.extend(nil, of: me) }

        XCTAssertNotNil(transcribing)
        XCTAssertNotNil(extending)
        XCTAssertEqual(client.transcriptions, [])
    }

    func testAppleLocaleResolutionMatchesExactTagAndLanguageOnlyTags() {
        let supported = ["en-GB", "en-US", "de-DE", "nb-NO", "fil-PH"].map(Locale.init(identifier:))
        let installed = ["en-GB"].map(Locale.init(identifier:))
        XCTAssertEqual(SpeechTranscriberAdapter.resolvedLocale(for: Locale(identifier: "en-US"), supported: supported)?.identifier(.bcp47), "en-US")
        XCTAssertEqual(SpeechTranscriberAdapter.resolvedLocale(for: Locale(identifier: "en"), supported: supported, installed: installed, preferred: Locale(identifier: "en-US"))?.identifier(.bcp47), "en-GB")
        XCTAssertEqual(SpeechTranscriberAdapter.resolvedLocale(for: Locale(identifier: "en"), supported: supported, installed: [], preferred: Locale(identifier: "fr-FR"))?.identifier(.bcp47), "en-US")
        XCTAssertEqual(SpeechTranscriberAdapter.resolvedLocale(for: Locale(identifier: "de"), supported: supported)?.identifier(.bcp47), "de-DE")
        XCTAssertEqual(SpeechTranscriberAdapter.resolvedLocale(for: Locale(identifier: "no"), supported: supported)?.identifier(.bcp47), "nb-NO")
        XCTAssertEqual(SpeechTranscriberAdapter.resolvedLocale(for: Locale(identifier: "tl"), supported: supported)?.identifier(.bcp47), "fil-PH")
        XCTAssertNil(SpeechTranscriberAdapter.resolvedLocale(for: Locale(identifier: "fi"), supported: supported))
        XCTAssertNil(SpeechTranscriberAdapter.resolvedLocale(for: Locale(identifier: "fi-FI"), supported: supported))
    }

    func testATranscriptionErrorNamesTheTrack() async throws {
        try await download()
        client.transcribeError = TestError(errorDescription: "Out of memory.")
        let audio = try makeAudioFile(named: "me.caf", seconds: 1)
        let session = try await sut.load(for: english)

        let message = await errorMessage { _ = try await session.transcribe(audio) }

        XCTAssertEqual(message, "Whisper could not transcribe me.caf: Out of memory.")
    }

    func testAnEmptyTrackIsNotSentToTheModel() async throws {
        try await download()
        client.segments = [TranscriptionSegment(start: 0, end: 1, text: " Hello")]
        let audio = try makeAudioFile(named: "me.caf", seconds: 0)
        let session = try await sut.load(for: english)

        let transcript = try await session.transcribe(audio)

        XCTAssertEqual(transcript, TrackTranscript(segments: [], duration: 0))
        XCTAssertEqual(client.transcriptions, [])
    }

    func testAWhisperChunkFailureFailsTheWholeTrackInsteadOfReturningPartialSpeech() async throws {
        let model = try await ChunkResultWhisperKit(WhisperKitConfig(verbose: false, load: false, download: false))
        model.failChunks = true
        let audio = try makeAudioFile(named: "them.caf", seconds: 61)
        let adapter = WhisperKitLibrary.LoadedModel(whisperKit: model)

        let message = await errorMessage { _ = try await adapter.transcribe(audio, frames: 0..<976_000, languageCode: "en") }

        XCTAssertEqual(message, "Chunk failed.")
    }

    func testSuccessfulWhisperChunksKeepTheirAbsoluteTrackTimes() async throws {
        let model = try await ChunkResultWhisperKit(WhisperKitConfig(verbose: false, load: false, download: false))
        let audio = try makeAudioFile(named: "them.caf", seconds: 122, sample: 3_277)
        let adapter = WhisperKitLibrary.LoadedModel(whisperKit: model)

        let segments = try await adapter.transcribe(audio, frames: 0..<1_952_000, languageCode: "en").flatMap(\.segments)

        XCTAssertEqual(segments.map(\.start), [0.5, 30.5, 60.5, 90.5, 120.5])
        XCTAssertEqual(segments.map(\.end), [1.5, 31.5, 61.5, 91.5, 121.5])
        XCTAssertEqual(segments.map(\.text), Array(repeating: "Synthetic speech", count: 5))
        XCTAssertEqual(model.batchSizes, [4, 1])
    }

    func testARangeOfATrackGivesEachChunkWithItsEndAndAbsoluteTrackTimes() async throws {
        let model = try await ChunkResultWhisperKit(WhisperKitConfig(verbose: false, load: false, download: false))
        let audio = try makeAudioFile(named: "them.caf", seconds: 110, sample: 3_277)
        let adapter = WhisperKitLibrary.LoadedModel(whisperKit: model)

        let chunks = try await adapter.transcribe(audio, frames: 644_000..<1_636_000, languageCode: "en")

        XCTAssertEqual(chunks.map(\.end), [1_124_000, 1_604_000, 1_636_000])
        XCTAssertEqual(chunks.map { $0.segments.map(\.start) }, [[40.75], [70.75], [100.75]])
        XCTAssertEqual(chunks.map { $0.segments.map(\.end) }, [[41.75], [71.75], [101.75]])
        XCTAssertEqual(model.sampleCounts, [992_000])
    }

    /// A whole-file run decodes its last window or less as a chunk, so a range does too.
    func testARangeOfOneWindowOrLessIsDecodedAsAChunk() async throws {
        let model = try await ChunkResultWhisperKit(WhisperKitConfig(verbose: false, load: false, download: false))
        let audio = try makeAudioFile(named: "them.caf", seconds: 40, sample: 3_277)
        let adapter = WhisperKitLibrary.LoadedModel(whisperKit: model)

        let chunks = try await adapter.transcribe(audio, frames: 160_000..<480_000, languageCode: "en")

        XCTAssertEqual(chunks.map(\.end), [480_000])
        XCTAssertEqual(chunks.map { $0.segments.map(\.start) }, [[10.5]])
        XCTAssertEqual(model.batchSizes, [1])
        XCTAssertEqual(model.windowCalls, 0)
    }

    /// The model's window is 30 s and the track 240 s, so only chunks that end by 210 s are kept.
    func testExtendingKeepsTheEarlyTextAndEveryChunkThatEndsOneWindowBeforeTheEnd() async throws {
        let audio = try makeAudioFile(named: "me.caf", seconds: 240)
        let session = try await sut.loadEarly(for: english)
        let whisper = EarlyTranscriptSource(transcriber: sut.name, language: "en")

        client.chunks = [chunk(endingAt: 30, " One"), chunk(endingAt: 210, " Two"), chunk(endingAt: 240, " Three")]
        let first = try await session.extend(nil, of: audio)
        client.chunks = [chunk(endingAt: 240, " Three")]
        let second = try await session.extend(first, of: audio)
        client.chunks = []
        let other = EarlyTranscript(source: EarlyTranscriptSource(transcriber: sut.name, language: "fi"),
                                    covered: 3_360_000, segments: [TranscriptSegment(start: 1, end: 2, text: " Old")])
        let restarted = try await session.extend(other, of: audio)

        XCTAssertEqual(first, EarlyTranscript(source: whisper, covered: 3_360_000, segments: [
            TranscriptSegment(start: 29, end: 30, text: " One"), TranscriptSegment(start: 209, end: 210, text: " Two"),
        ]))
        XCTAssertEqual(second, first)
        XCTAssertEqual(restarted, EarlyTranscript(source: whisper, covered: 0, segments: []))
        XCTAssertEqual(client.transcriptions, ["me.caf 0..<3840000 in en", "me.caf 3360000..<3840000 in en",
                                               "me.caf 0..<3840000 in en"])
    }

    func testAnEarlyTranscriptStandsInForTheStartOfATrackOnlyWhenItFits() async throws {
        let audio = try makeAudioFile(named: "me.caf", seconds: 100)
        let session = try await sut.load(for: english)
        client.chunks = [chunk(endingAt: 80, " ."), chunk(endingAt: 100, " Rest")]
        let early = [TranscriptSegment(start: 4, end: 5, text: " Early")]
        let rows: [(name: String, source: EarlyTranscriptSource, covered: Int64, texts: [String])] = [
            ("fits", EarlyTranscriptSource(transcriber: sut.name, language: "en"), 960_000, [" Early", " Rest"]),
            ("other model", EarlyTranscriptSource(transcriber: "Whisper large-v3", language: "en"), 960_000, [" Rest"]),
            ("other language", EarlyTranscriptSource(transcriber: sut.name, language: "fi"), 960_000, [" Rest"]),
            ("covers more than the track", EarlyTranscriptSource(transcriber: sut.name, language: "en"), 1_600_001, [" Rest"]),
        ]
        for row in rows {
            let transcript = try await session.transcribe(
                audio, after: EarlyTranscript(source: row.source, covered: row.covered, segments: early))
            XCTAssertEqual(transcript.segments.map(\.text), row.texts, row.name)
            XCTAssertEqual(transcript.duration, 100, row.name)
        }
        XCTAssertEqual(client.transcriptions, ["me.caf 960000..<1600000 in en"] + Array(repeating: "me.caf 0..<1600000 in en", count: 3))
    }

    /// One segment that ends at `seconds`.
    private func chunk(endingAt seconds: Int64, _ text: String) -> WhisperChunk {
        WhisperChunk(end: seconds * 16_000,
                     segments: [TranscriptionSegment(start: Float(seconds - 1), end: Float(seconds), text: text)])
    }
}

private actor ControlledWhisperClient: WhisperKitClient {
    let entered = AudioTestSignal()
    let finish = AudioTestSignal()
    var loads = 0
    var failure = false
    func setFailure(_ failure: Bool) { self.failure = failure }
    func download(model: String, into base: URL) async throws { XCTFail("Unexpected download") }
    func load(model: String, from base: URL) async throws -> any WhisperModel {
        loads += 1
        await entered.send()
        await finish.value()
        if failure { throw MeetingStepError("Load failed.") }
        return Model()
    }
    private struct Model: WhisperModel {
        var windowSamples: Int { 480_000 }
        func transcribe(_ audio: URL, frames: Range<Int64>, languageCode: String?) async throws -> [WhisperChunk] {
            [WhisperChunk(end: frames.upperBound, segments: [TranscriptionSegment(start: 0, end: 0.5, text: "Shared speech")])]
        }
        func transcribe(samples: [Float], languageCode: String?, priority: Bool) async throws -> WhisperSampleResult {
            WhisperSampleResult(segments: [TranscriptionSegment(start: 0, end: 0.5, text: "Shared speech")],
                                languageCode: languageCode ?? "en")
        }
    }
}

private final class ChunkResultWhisperKit: WhisperKit {
    var failChunks = false
    var batchSizes: [Int] = []
    /// The samples of each batch, added up.
    var sampleCounts: [Int] = []
    /// Calls that decode one window without the chunker.
    var windowCalls = 0

    override func transcribe(audioArray: [Float], decodeOptions: DecodingOptions? = nil,
                             callback: TranscriptionCallback? = nil,
                             segmentCallback: SegmentDiscoveryCallback? = nil) async throws -> [TranscriptionResult] {
        windowCalls += 1
        return []
    }

    override func transcribeWithOptions(audioArrays: [[Float]], decodeOptionsArray: [DecodingOptions?] = [nil],
                                         seekOffsets: [Int]? = nil, callback: TranscriptionCallback? = nil)
        async -> [Result<[TranscriptionResult], Error>] {
        batchSizes.append(audioArrays.count)
        sampleCounts.append(audioArrays.map(\.count).reduce(0, +))
        return audioArrays.enumerated().map { index, _ in
            if failChunks && index == 1 { return .failure(MeetingStepError("Chunk failed.")) }
            return .success([TranscriptionResult(text: "Synthetic speech", segments: [
                TranscriptionSegment(start: 0.5, end: 1.5, text: "Synthetic speech")
            ], language: "en", timings: TranscriptionTimings())])
        }
    }
}

private final class FakeWhisperKitClient: WhisperKitClient {
    var transcribeError: Error?
    var segments: [TranscriptionSegment] = []
    /// What a range call returns, with ends as frames of the file. Nil: one chunk to the end of
    /// the range, with `segments`.
    var chunks: [WhisperChunk]?
    private(set) var downloads: [String] = []
    private(set) var loads: [String] = []
    private(set) var transcriptions: [String] = []
    var sampleInputs: [[Float]] = []
    var sampleLanguageCodes: [String?] = []
    var detectInputs: [Int] = []
    /// What each `detectLanguage` returns, in order. Nil when it runs out.
    var detections: [LanguageDetection?] = []
    var windowSamples = 480_000

    func download(model: String, into base: URL) async throws {
        downloads.append(base.path)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    func load(model: String, from base: URL) async throws -> any WhisperModel {
        loads.append(base.path)
        return Model(client: self)
    }

    private struct Model: WhisperModel {
        let client: FakeWhisperKitClient

        func transcribe(samples: [Float], languageCode: String?, priority: Bool) async throws -> WhisperSampleResult {
            client.sampleInputs.append(samples)
            client.sampleLanguageCodes.append(languageCode)
            return WhisperSampleResult(segments: client.segments, languageCode: languageCode ?? "en")
        }

        func detectLanguage(samples: [Float], priority: Bool) async throws -> LanguageDetection? {
            client.detectInputs.append(samples.count)
            return client.detections.isEmpty ? nil : client.detections.removeFirst()
        }

        var windowSamples: Int { client.windowSamples }

        func transcribe(_ audio: URL, frames: Range<Int64>, languageCode: String?) async throws -> [WhisperChunk] {
            client.transcriptions.append("\(audio.lastPathComponent) \(frames) in \(languageCode ?? "auto")")
            if let error = client.transcribeError { throw error }
            return client.chunks ?? [WhisperChunk(end: frames.upperBound, segments: client.segments)]
        }
    }
}

/// TEST_RUNNER_MYSLI_DICTATION_MEASURE=<scratch> xcodebuild -project Mysli.xcodeproj -scheme Mysli -configuration Release test -only-testing:MysliTests/RealDictationSpeechTests -parallel-testing-enabled NO ENABLE_TESTABILITY=YES
final class RealDictationSpeechTests: XCTestCase {
    func testLoadedSpeechEngines() async throws {
        guard let path = ProcessInfo.processInfo.environment["MYSLI_DICTATION_MEASURE"] else {
            throw XCTSkip("Set MYSLI_DICTATION_MEASURE to run synthetic speech measurements.")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let recordsURL = root.appendingPathComponent("speech-rows.jsonl")
        try Data().write(to: recordsURL)
        let records = try FileHandle(forWritingTo: recordsURL)
        defer { try? records.close() }
        let locale = Locale(identifier: "en-US")
        guard try await !SpeechTranscriberAdapter().needsDownload(for: .locale(locale)) else {
            XCTFail("Apple English speech model is not installed.")
            return
        }
        let base = URL.applicationSupportDirectory.appendingPathComponent("Mysli/whisper-models/\(WhisperKitTranscriber.model)")
        let model = try await WhisperKitLibrary().load(model: WhisperKitTranscriber.model, from: base)
        let loaded = try XCTUnwrap(model as? WhisperKitLibrary.LoadedModel)
        let scripts: [(Int, String)] = [
            (5, "Please send the draft before lunch and call me tomorrow."),
            (10, "The meeting starts at nine. Please send the draft before lunch. We can review the changes together tomorrow morning."),
            (30, "The meeting starts at nine. Please send the draft before lunch. We can review the changes together tomorrow morning. The first version needs a clear title and a short introduction. Keep the examples simple so everyone can follow the steps. After the review, send the updated document to the team. We will discuss the next steps on Friday and confirm the final schedule.")
        ]
        for (duration, source) in scripts {
            let url = root.appendingPathComponent("synthetic-\(duration).aiff")
            let say = Process()
            say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            say.arguments = ["-v", "Samantha", "-r", "165", "-o", url.path, source]
            try say.run()
            say.waitUntilExit()
            XCTAssertEqual(say.terminationStatus, 0)
            var samples = try AudioProcessor.loadAudioAsFloatArray(fromPath: url.path)
            let spokenSeconds = Double(samples.count) / 16_000
            guard samples.count <= duration * 16_000 else {
                XCTFail("Synthetic speech exceeds \(duration) seconds: \(spokenSeconds)")
                return
            }
            samples = Array(repeating: 0, count: duration * 16_000 - samples.count) + samples
            print("DICTATION_CLIP \(duration) spoken=\(spokenSeconds) source=\(source)")
            let buffers = try stride(from: 0, to: samples.count, by: 320).map { offset in
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: AudioTrackWriter.fileFormat, frameCapacity: 320))
                buffer.frameLength = 320
                let channel = try XCTUnwrap(buffer.int16ChannelData?[0])
                for index in 0..<320 { channel[index] = Int16(max(-32767, min(32767, samples[offset + index] * 32767))) }
                return buffer
            }
            for repeatIndex in 0..<6 {
                let engines = repeatIndex.isMultiple(of: 2) ? ["whisper", "apple"] : ["apple", "whisper"]
                for engine in engines {
                    let seconds: Double
                    let text: String
                    if engine == "whisper" {
                        let start = ContinuousClock.now
                        let results = try await loaded.whisperKit.transcribe(audioArray: samples, decodeOptions: WhisperKitLibrary.decodingOptions(languageCode: "en"))
                        text = results.map(\.text).joined(separator: " ")
                        seconds = Self.seconds(ContinuousClock.now - start)
                    } else {
                        (seconds, text) = try await apple(buffers)
                    }
                    let record: [String: Any] = ["duration": duration, "engine": engine, "repeat": repeatIndex,
                                               "warmup": repeatIndex == 0, "seconds": seconds, "text": text,
                                               "wordErrors": Self.wordErrors(source, text), "sourceWords": Self.words(source).count]
                    let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
                    try records.write(contentsOf: data + Data([10]))
                    print("DICTATION_ROW " + String(decoding: data, as: UTF8.self))
                    XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func apple(_ buffers: [AVAudioPCMBuffer]) async throws -> (Double, String) {
        let transcriber = SpeechTranscriber(locale: Locale(identifier: "en-US"), preset: .timeIndexedProgressiveTranscription)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let format = AudioTrackWriter.fileFormat
        let best = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: format)
        XCTAssertEqual(best, format)
        try await analyzer.prepareToAnalyze(in: format)
        let input = DictationMeasurementInput(buffers: buffers)
        let stream = AsyncStream<AnalyzerInput>(unfolding: { await input.next() })
        let reader = Task { () throws -> String in
            var finals: [String] = []
            for try await result in transcriber.results where result.resultsFinalizationTime >= result.range.end {
                finals.append(String(result.text.characters))
            }
            return finals.joined(separator: " ")
        }
        try await analyzer.start(inputSequence: stream)
        await input.waitUntilDelivered()
        let start = ContinuousClock.now
        await input.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let text = try await reader.value
        return (Self.seconds(ContinuousClock.now - start), text)
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    private static func wordErrors(_ source: String, _ text: String) -> Int {
        let expected = words(source)
        let actual = words(text)
        var previous = Array(0...actual.count)
        for (index, word) in expected.enumerated() {
            var current = [index + 1]
            for (other, candidate) in actual.enumerated() {
                current.append(min(previous[other + 1] + 1, current[other] + 1,
                                   previous[other] + (word == candidate ? 0 : 1)))
            }
            previous = current
        }
        return previous[actual.count]
    }
}

private actor DictationMeasurementInput {
    let buffers: [AVAudioPCMBuffer]
    let start = ContinuousClock.now
    var index = 0
    var delivered = false
    var waiter: CheckedContinuation<Void, Never>?
    var ending: CheckedContinuation<AnalyzerInput?, Never>?

    init(buffers: [AVAudioPCMBuffer]) { self.buffers = buffers }

    func next() async -> AnalyzerInput? {
        if index == buffers.count {
            delivered = true
            waiter?.resume()
            waiter = nil
            return await withCheckedContinuation { ending = $0 }
        }
        try? await Task.sleep(until: start + .milliseconds(index * 20), clock: .continuous)
        let result = AnalyzerInput(buffer: buffers[index], bufferStartTime: CMTime(value: Int64(index * 320), timescale: 16_000))
        index += 1
        return result
    }

    func waitUntilDelivered() async {
        if !delivered { await withCheckedContinuation { waiter = $0 } }
    }

    func finish() { ending?.resume(returning: nil); ending = nil }
}
