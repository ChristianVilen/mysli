import XCTest
import os
@testable import Mysli

final class FakeLiveTranslator: LiveTranslating {
    private struct State: Sendable {
        var languages: [Locale.Language] = ["en", "ko", "fi"].map(Locale.Language.init(identifier:))
        var detected: [String: Locale.Language] = [:]
        var availabilities: [String: LiveTranslationAvailability] = [:]
        var translations: [String: String] = [:]
        var error: (any Error)?
        var gate: (@Sendable (String) async -> Void)?
        var detectCalls: [String] = []
        var translateCalls: [(text: String, source: String, target: String)] = []
        var availabilityCalls: [(source: String, target: String)] = []
        var resetSessionCalls = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var languages: [Locale.Language] {
        get { state.withLock { $0.languages } }
        set { state.withLock { $0.languages = newValue } }
    }
    var detected: [String: Locale.Language] {
        get { state.withLock { $0.detected } }
        set { state.withLock { $0.detected = newValue } }
    }
    var availabilities: [String: LiveTranslationAvailability] {
        get { state.withLock { $0.availabilities } }
        set { state.withLock { $0.availabilities = newValue } }
    }
    var translations: [String: String] {
        get { state.withLock { $0.translations } }
        set { state.withLock { $0.translations = newValue } }
    }
    var error: (any Error)? {
        get { state.withLock { $0.error } }
        set { state.withLock { $0.error = newValue } }
    }
    var gate: (@Sendable (String) async -> Void)? {
        get { state.withLock { $0.gate } }
        set { state.withLock { $0.gate = newValue } }
    }
    var detectCalls: [String] { state.withLock { $0.detectCalls } }
    var translateCalls: [(text: String, source: String, target: String)] { state.withLock { $0.translateCalls } }
    var availabilityCalls: [(source: String, target: String)] { state.withLock { $0.availabilityCalls } }
    var resetSessionCalls: Int { state.withLock { $0.resetSessionCalls } }

    func supportedLanguages() async -> [Locale.Language] { languages }

    func detectLanguage(of text: String) -> Locale.Language? {
        state.withLock {
            $0.detectCalls.append(text)
            return $0.detected[text]
        }
    }

    func availability(from source: Locale.Language, to target: Locale.Language) async -> LiveTranslationAvailability {
        let pair = "\(source.minimalIdentifier)->\(target.minimalIdentifier)"
        return state.withLock {
            $0.availabilityCalls.append((source.minimalIdentifier, target.minimalIdentifier))
            return $0.availabilities[pair] ?? .installed
        }
    }

    func translate(_ text: String, from source: Locale.Language, to target: Locale.Language) async throws -> String {
        let gate = state.withLock {
            $0.translateCalls.append((text, source.minimalIdentifier, target.minimalIdentifier))
            return $0.gate
        }
        await gate?(text)
        return try state.withLock {
            if let error = $0.error { throw error }
            return $0.translations[text] ?? "[\(target.minimalIdentifier)] \(text)"
        }
    }

    func resetSessions() {
        state.withLock { $0.resetSessionCalls += 1 }
    }
}

@MainActor
final class LiveTranslationTests: XCTestCase {
    private var translator: FakeLiveTranslator!
    private var sut: LiveTranslationController!

    override func setUp() {
        translator = FakeLiveTranslator()
        sut = LiveTranslationController(translator: translator, targetLanguage: Locale.Language(identifier: "en"))
    }

    private func preview(_ rows: [LiveRow]) -> LivePreview {
        LivePreview(status: .live, rows: rows, behind: nil)
    }

    func testTranslatesFinalRemoteSpeechInAnotherLanguageAndSkipsSameLanguageMicAndDrafts() async {
        translator.detected = [
            "Hello everyone.": Locale.Language(identifier: "en"),
            "잠깐만요, 확인해 볼게요.": Locale.Language(identifier: "ko"),
            "네, 좋아요.": Locale.Language(identifier: "ko"),
            "잠깐": Locale.Language(identifier: "ko"),
        ]
        translator.translations["잠깐만요, 확인해 볼게요."] = "Wait a moment, let me check."

        let rows = [
            LiveRow(at: 1, content: .speech(.them, text: "Hello everyone.", isFinal: true)),
            LiveRow(at: 4, content: .speech(.them, text: "잠깐만요, 확인해 볼게요.", isFinal: true)),
            LiveRow(at: 7, content: .speech(.me, text: "네, 좋아요.", isFinal: true)),
            LiveRow(at: 10, content: .speech(.them, text: "잠깐", isFinal: false)),
        ]

        _ = sut.apply(preview: preview(rows), fallbackSource: Locale.Language(identifier: "en"), isRecording: true)
        await waitUntil { self.sut.decorated(rows)[1].translation != nil }

        let decorated = sut.decorated(rows)
        XCTAssertNil(decorated[0].translation)
        XCTAssertEqual(decorated[1].translation, "Wait a moment, let me check.")
        XCTAssertNil(decorated[2].translation)
        XCTAssertNil(decorated[3].translation)
        XCTAssertEqual(translator.translateCalls.count, 1)
    }

    func testRepeatedTicksDoNotRedetectSameLanguageRowsOrRetryFailedOrUnchangedRows() async {
        translator.detected = [
            "Hello everyone.": Locale.Language(identifier: "en"),
            "OK": Locale.Language(identifier: "ko"),
            "실패": Locale.Language(identifier: "ko"),
        ]
        translator.translations["OK"] = "OK"

        let sameLanguageAndUnchanged = [
            LiveRow(at: 1, content: .speech(.them, text: "Hello everyone.", isFinal: true)),
            LiveRow(at: 2, content: .speech(.them, text: "OK", isFinal: true)),
        ]
        _ = sut.apply(preview: preview(sameLanguageAndUnchanged), fallbackSource: nil, isRecording: true)
        await waitUntil { self.translator.translateCalls.count == 1 }
        // Let the translation task settle its outcome.
        await Task.yield()

        _ = sut.apply(preview: preview(sameLanguageAndUnchanged), fallbackSource: nil, isRecording: true)
        _ = sut.apply(preview: preview(sameLanguageAndUnchanged), fallbackSource: nil, isRecording: true)
        XCTAssertEqual(translator.detectCalls, ["Hello everyone.", "OK"])
        XCTAssertEqual(translator.translateCalls.count, 1)

        struct TransientError: Error {}
        translator.error = TransientError()
        let failing = [LiveRow(at: 3, content: .speech(.them, text: "실패", isFinal: true))]
        _ = sut.apply(preview: preview(failing), fallbackSource: nil, isRecording: true)
        await waitUntil { self.sut.status == .failed }

        _ = sut.apply(preview: preview(failing), fallbackSource: nil, isRecording: true)
        await Task.yield()
        XCTAssertEqual(translator.translateCalls.count, 2)
    }

    func testFallsBackToMeetingLocaleWhenLanguageDetectionIsUncertain() async {
        translator.translations["네"] = "Yes"
        let rows = [LiveRow(at: 1, content: .speech(.them, text: "네", isFinal: true))]

        _ = sut.apply(preview: preview(rows), fallbackSource: Locale.Language(identifier: "ko"), isRecording: true)
        await waitUntil { self.sut.decorated(rows)[0].translation != nil }

        XCTAssertEqual(sut.decorated(rows)[0].translation, "Yes")
    }

    func testPreservesCachedTranslationWhenSpeakerLabelUpdates() async throws {
        translator.detected["잠깐만요."] = Locale.Language(identifier: "ko")
        translator.translations["잠깐만요."] = "One moment."
        let initial = [LiveRow(at: 2, content: .speech(.them, text: "잠깐만요.", isFinal: true))]

        _ = sut.apply(preview: preview(initial), fallbackSource: nil, isRecording: true)
        await waitUntil { self.sut.decorated(initial)[0].translation == "One moment." }

        let minji = try XCTUnwrap(TeamsSpeakerName("Minji"))
        let renamed = [LiveRow(at: 2, content: .speech(.teams(minji), text: "잠깐만요.", isFinal: true))]
        let result = sut.apply(preview: preview(renamed), fallbackSource: nil, isRecording: true)

        XCTAssertEqual(result?.rows[0].translation, "One moment.")
        XCTAssertEqual(translator.translateCalls.count, 1)
    }

    func testDoesNotTranslateWhileDrawerIsClosed() async {
        translator.detected["잠깐만요."] = Locale.Language(identifier: "ko")

        let result = sut.apply(preview: nil, fallbackSource: nil, isRecording: true)
        await Task.yield()

        XCTAssertNil(result)
        XCTAssertTrue(translator.translateCalls.isEmpty)
    }

    func testMissingLanguagePackSetsStatusWithoutTranslatingOrReenteringOnChange() async {
        translator.detected["잠깐만요."] = Locale.Language(identifier: "ko")
        translator.detected["확인할게요."] = Locale.Language(identifier: "ko")
        translator.availabilities["ko->en"] = .needsDownload
        let first = [LiveRow(at: 1, content: .speech(.them, text: "잠깐만요.", isFinal: true))]

        _ = sut.apply(preview: preview(first), fallbackSource: nil, isRecording: true)
        await waitUntil { self.sut.status == .missingPack(language: "Korean") }

        var synchronousCallbacks = 0
        sut.onChange = { synchronousCallbacks += 1 }
        let second = first + [LiveRow(at: 2, content: .speech(.them, text: "확인할게요.", isFinal: true))]
        _ = sut.apply(preview: preview(second), fallbackSource: nil, isRecording: true)

        XCTAssertEqual(synchronousCallbacks, 0)
        XCTAssertTrue(translator.translateCalls.isEmpty)
        XCTAssertEqual(translator.availabilityCalls.count, 1)
    }

    func testUnsupportedLanguagePairSetsUnsupportedStatus() async {
        translator.detected["Hei kaikille."] = Locale.Language(identifier: "fi")
        translator.availabilities["fi->en"] = .unsupported
        let rows = [LiveRow(at: 1, content: .speech(.them, text: "Hei kaikille.", isFinal: true))]

        _ = sut.apply(preview: preview(rows), fallbackSource: nil, isRecording: true)
        await waitUntil { self.sut.status == .unsupported(language: "Finnish") }

        XCTAssertTrue(translator.translateCalls.isEmpty)
    }

    func testChangingTargetLanguageAndStoppingResetTranslationsAndSessions() async {
        translator.detected["잠깐만요."] = Locale.Language(identifier: "ko")
        translator.translations["잠깐만요."] = "One moment."
        let rows = [LiveRow(at: 1, content: .speech(.them, text: "잠깐만요.", isFinal: true))]

        _ = sut.apply(preview: preview(rows), fallbackSource: nil, isRecording: true)
        await waitUntil { self.sut.decorated(rows)[0].translation == "One moment." }

        sut.setTargetLanguage(nil)
        XCTAssertEqual(sut.status, .off)
        XCTAssertNil(sut.decorated(rows)[0].translation)
        XCTAssertEqual(translator.resetSessionCalls, 1)

        sut.setTargetLanguage(Locale.Language(identifier: "en"))
        _ = sut.apply(preview: preview(rows), fallbackSource: nil, isRecording: true)
        await waitUntil { self.sut.decorated(rows)[0].translation == "One moment." }

        _ = sut.apply(preview: preview(rows), fallbackSource: nil, isRecording: false)
        XCTAssertNil(sut.decorated(rows)[0].translation)
        XCTAssertEqual(translator.resetSessionCalls, 2)
    }

    func testSettingsLiveTranslationTargetDefaultsToNilAndPersistsMinimalTag() {
        let suite = "LiveTranslationTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())

        XCTAssertNil(settings.liveTranslationTarget)
        XCTAssertNil(defaults.object(forKey: "liveTranslationTarget"))

        settings.liveTranslationTarget = Locale.Language(identifier: "en-US")
        XCTAssertEqual(defaults.string(forKey: "liveTranslationTarget"), "en")
        XCTAssertEqual(settings.liveTranslationTarget?.languageCode?.identifier, "en")

        settings.liveTranslationTarget = nil
        XCTAssertNil(settings.liveTranslationTarget)
        XCTAssertNil(defaults.object(forKey: "liveTranslationTarget"))
    }

    func testTranscriptTextRendersInlineTranslationAndPreservesSelectionInOriginalWords() {
        let before = [LiveRow(at: 1, content: .speech(.them, text: "잠깐만요.", isFinal: true))]
        let after = [LiveRow(at: 1, content: .speech(.them, text: "잠깐만요.", isFinal: true), translation: "One moment.")]

        var text = TranscriptText()
        let old = text.update(to: before, shown: "").text.string
        let selected = (old as NSString).range(of: "잠깐만요.")
        let replacement = text.update(to: after, shown: old, selection: selected)

        XCTAssertEqual(replacement.selection, selected)
        let rendered = TranscriptText.render(after).text.string
        XCTAssertTrue(rendered.contains("잠깐만요.\n→ One moment.\n\n"))
    }

    func testRollingWhisperWorkerReplacesGibberishAndFallsBackToWhisperEnglishWhenPackMissing() async {
        let korean = "내일 오전 열 시에 다시 이야기합시다."
        let fakeRecognizer = FakeRemoteRecognizer()
        let fakeSession = fakeRecognizer.session
        fakeSession.detections = [.confident("ko")]
        fakeSession.transcription = SampleTranscription(text: korean, languageCode: "ko")
        fakeSession.fallbackText = "Let's talk again tomorrow at 10 AM."

        var ticks = 0
        let worker = LiveRemoteWhisperWorker(
            recognizer: fakeRecognizer,
            frameCount: { _ in 5 * LiveRemoteWhisperWorker.sampleRate },
            readSamples: { _, _ in [Float](repeating: 0.25, count: 1600) },
            wait: {
                ticks += 1
                if ticks > 1 { throw CancellationError() }
                await Task.yield()
            }
        )

        // Apple Translation pack is missing (.needsDownload), so controller must fall back lazily to Whisper's English translation.
        let translator = FakeLiveTranslator()
        translator.detected[korean] = Locale.Language(identifier: "ko")
        translator.availabilities["ko->en"] = .needsDownload
        let controller = LiveTranslationController(
            translator: translator,
            targetLanguage: Locale.Language(identifier: "en"),
            remoteWorker: worker
        )
        let gibberish = LiveRow(at: 1.5, content: .speech(MeetingTrack.system.speaker, text: "nail ocean yell see", isFinal: true))
        let localLine = LiveRow(at: 0.2, content: .speech(MeetingTrack.microphone.speaker, text: "Sounds good", isFinal: true))
        let preview = LivePreview(status: .live, rows: [localLine, gibberish], behind: nil)
        let dummyURL = URL(fileURLWithPath: "/tmp/them.caf")

        let updated = expectation(description: "remote utterance translated")
        var fulfilled = false
        controller.onChange = {
            if !fulfilled, controller.decorated(preview.rows).contains(where: { $0.translation != nil }) {
                fulfilled = true
                updated.fulfill()
            }
        }

        _ = controller.apply(preview: preview, fallbackSource: Locale.Language(identifier: "en"),
                             remoteAudioURL: dummyURL, isRecording: true)
        await fulfillment(of: [updated], timeout: 1.0)

        let result = controller.apply(preview: preview, fallbackSource: Locale.Language(identifier: "en"),
                                      remoteAudioURL: dummyURL, isRecording: true)
        XCTAssertEqual(result?.rows.count, 2, "Overlapping Apple gibberish row should be replaced")
        XCTAssertEqual(result?.rows[0].translation, "Korean → Let's talk again tomorrow at 10 AM.")
        XCTAssertEqual(result?.rows[1], localLine)
        XCTAssertEqual(fakeRecognizer.loadCalls, 1)
        XCTAssertEqual(fakeSession.transcribedLanguages, ["ko"])
        XCTAssertEqual(fakeSession.fallbackCalls, 1)
    }

    func testRollingWhisperWorkerNeverTranscribesASliceInTheMeetingLanguageOrBelowTheLimit() async {
        let fakeRecognizer = FakeRemoteRecognizer()
        let belowLimit = LanguageDetection.confidentProbability - 0.1
        fakeRecognizer.session.detections = [
            .confident("en"),
            LanguageDetection(topLanguage: "fi", logProbabilities: ["fi": log(belowLimit)]),
        ]
        fakeRecognizer.session.transcription = SampleTranscription(text: "Hyvää huomenta", languageCode: "fi")
        var ticks = 0
        let worker = LiveRemoteWhisperWorker(
            recognizer: fakeRecognizer,
            frameCount: { _ in Int64(ticks + 1) * 5 * LiveRemoteWhisperWorker.sampleRate },
            readSamples: { _, _ in [Float](repeating: 0.25, count: 1600) },
            wait: {
                ticks += 1
                if ticks > 2 { throw CancellationError() }
                await Task.yield()
            }
        )
        var utterances: [LiveRemoteUtterance] = []
        worker.onUtterance = { utterances.append($0) }

        worker.start(audioURL: URL(fileURLWithPath: "/tmp/them.caf"), meetingLanguage: "en", targetIsEnglish: true)
        // The third wait comes only after the worker is done with the second slice.
        await waitUntil { ticks > 2 }

        XCTAssertEqual(fakeRecognizer.session.detectCalls, 2)
        XCTAssertEqual(fakeRecognizer.session.transcribedLanguages, [])
        XCTAssertTrue(utterances.isEmpty)
    }

    func testAResetDuringTheWhisperFallbackChangesNoStatusAndCallsNoOnChange() async {
        final class UnusedRecognizer: LiveRemoteRecognizing {
            func isAvailable() async -> Bool { false }
            func loadSession() async throws -> any LiveRemoteSession { throw CancellationError() }
        }
        let worker = LiveRemoteWhisperWorker(recognizer: UnusedRecognizer())
        translator.detected["안녕하세요"] = Locale.Language(identifier: "ko")
        translator.availabilities["ko->en"] = .needsDownload
        var controller: LiveTranslationController? = LiveTranslationController(
            translator: translator, targetLanguage: Locale.Language(identifier: "en"), remoteWorker: worker)
        weak let released = controller
        var changes = 0
        controller?.onChange = { changes += 1 }
        var fallback: CheckedContinuation<String?, Never>?
        worker.onUtterance?(LiveRemoteUtterance(start: 1, end: 2, text: "안녕하세요", languageCode: "ko",
                                                translateToEnglishFallback: { @MainActor in
            await withCheckedContinuation { fallback = $0 }
        }))
        await waitUntil { fallback != nil }

        controller?.setTargetLanguage(nil)
        changes = 0
        // The task of the utterance holds the controller until it ends.
        controller = nil
        fallback?.resume(returning: nil)
        await waitUntil { released == nil }

        XCTAssertNil(released)
        XCTAssertEqual(changes, 0)
    }

    func testARemoteUtteranceWhoseTextIsNotInItsLanguageKeepsTheAppleRows() async {
        let worker = LiveRemoteWhisperWorker(recognizer: FakeRemoteRecognizer())
        let controller = LiveTranslationController(
            translator: translator, targetLanguage: Locale.Language(identifier: "en"), remoteWorker: worker)
        let english = "We should ship it on Monday."
        let korean = "월요일에 출시합시다."
        translator.detected = [english: Locale.Language(identifier: "en"), korean: Locale.Language(identifier: "ko")]
        let appleRow = LiveRow(at: 1.5, content: .speech(MeetingTrack.system.speaker, text: english, isFinal: true))

        worker.onUtterance?(LiveRemoteUtterance(start: 1, end: 3, text: english, languageCode: "fi",
                                                translateToEnglishFallback: nil))
        // A later Korean utterance far from the Apple row: when it is in, the controller is done with the first one.
        worker.onUtterance?(LiveRemoteUtterance(start: 20, end: 22, text: korean, languageCode: "ko",
                                                translateToEnglishFallback: nil))
        await waitUntil { controller.decorated([appleRow]).count == 2 }

        XCTAssertEqual(controller.decorated([appleRow]).first, appleRow)
        XCTAssertEqual(translator.translateCalls.map(\.text), [korean])
    }

    func testRollingWhisperWorkerSkipsWhisperFallbackWhenApplePackIsInstalled() async {
        let fakeRecognizer = FakeRemoteRecognizer()
        let fakeSession = fakeRecognizer.session
        fakeSession.detections = [.confident("ko")]
        fakeSession.transcription = SampleTranscription(text: "안녕하세요", languageCode: "ko")
        fakeSession.fallbackText = "Whisper fallback"
        var ticks = 0
        let worker = LiveRemoteWhisperWorker(
            recognizer: fakeRecognizer,
            frameCount: { _ in 5 * LiveRemoteWhisperWorker.sampleRate },
            readSamples: { _, _ in [Float](repeating: 0.25, count: 1600) },
            wait: {
                ticks += 1
                if ticks > 1 { throw CancellationError() }
                await Task.yield()
            }
        )

        let translator = FakeLiveTranslator()
        translator.detected["안녕하세요"] = Locale.Language(identifier: "ko")
        translator.availabilities["ko->en"] = .installed
        translator.translations["안녕하세요"] = "Hello"
        let controller = LiveTranslationController(
            translator: translator,
            targetLanguage: Locale.Language(identifier: "en"),
            remoteWorker: worker
        )
        let preview = LivePreview(status: .live, rows: [], behind: nil)
        let updated = expectation(description: "translated via Apple without Whisper fallback")
        var fulfilled = false
        controller.onChange = {
            if !fulfilled, controller.decorated([]).contains(where: { $0.translation != nil }) {
                fulfilled = true
                updated.fulfill()
            }
        }

        _ = controller.apply(preview: preview, fallbackSource: Locale.Language(identifier: "en"),
                             remoteAudioURL: URL(fileURLWithPath: "/tmp/them.caf"), isRecording: true)
        await fulfillment(of: [updated], timeout: 1.0)

        XCTAssertEqual(controller.decorated([]).first?.translation, "Korean → Hello")
        XCTAssertEqual(fakeSession.fallbackCalls, 0, "Whisper fallback must not run when Apple pack succeeds")
    }

    func testNorwegianTargetSkipsWhisperNoUtterance() async {
        let norwegian = "Vi tar det på fredag."
        let korean = "금요일에 합시다."
        for targetID in ["nb", "nn"] {
            let localTranslator = FakeLiveTranslator()
            localTranslator.detected = [
                norwegian: Locale.Language(identifier: targetID),
                korean: Locale.Language(identifier: "ko"),
            ]
            let worker = LiveRemoteWhisperWorker(recognizer: FakeRemoteRecognizer())
            let controller = LiveTranslationController(
                translator: localTranslator,
                targetLanguage: Locale.Language(identifier: targetID),
                remoteWorker: worker
            )

            worker.onUtterance?(LiveRemoteUtterance(start: 1, end: 3, text: norwegian, languageCode: "no",
                                                    translateToEnglishFallback: nil))
            worker.onUtterance?(LiveRemoteUtterance(start: 10, end: 12, text: korean, languageCode: "ko",
                                                    translateToEnglishFallback: nil))
            await waitUntil { controller.decorated([]).count == 1 }

            XCTAssertEqual(localTranslator.translateCalls.map(\.text), [korean], "Target \(targetID) should skip Whisper 'no'")
        }
    }

    func testLegacyWhisperLanguageCodesAgreeWithDetectedModernCodes() async {
        let tagalog = "Kamusta ka na?"
        let javanese = "Sugeng enjang."
        translator.detected = [
            tagalog: Locale.Language(identifier: "fil"),
            javanese: Locale.Language(identifier: "jv"),
        ]
        translator.translations = [
            tagalog: "How are you?",
            javanese: "Good morning.",
        ]
        let worker = LiveRemoteWhisperWorker(recognizer: FakeRemoteRecognizer())
        let controller = LiveTranslationController(
            translator: translator,
            targetLanguage: Locale.Language(identifier: "en"),
            remoteWorker: worker
        )

        worker.onUtterance?(LiveRemoteUtterance(start: 1, end: 3, text: tagalog, languageCode: "tl",
                                                translateToEnglishFallback: nil))
        worker.onUtterance?(LiveRemoteUtterance(start: 5, end: 7, text: javanese, languageCode: "jw",
                                                translateToEnglishFallback: nil))
        await waitUntil { controller.decorated([]).count == 2 }

        let rows = controller.decorated([])
        XCTAssertEqual(Set(translator.translateCalls.map(\.text)), [tagalog, javanese])
        XCTAssertTrue(rows[0].translation?.hasSuffix(" → How are you?") == true)
        XCTAssertTrue(rows[1].translation?.hasSuffix(" → Good morning.") == true)
    }

    func testRollingWhisperWorkerFastForwardsSilenceWithoutRepeatedWaits() async throws {
        let fakeRecognizer = FakeRemoteRecognizer()
        let korean = "안녕하세요."
        fakeRecognizer.session.detections = [.confident("ko")]
        fakeRecognizer.session.transcription = SampleTranscription(text: korean, languageCode: "ko")

        let silenceFrames: Int64 = 24 * LiveRemoteWhisperWorker.sampleRate
        let totalFrames: Int64 = 28 * LiveRemoteWhisperWorker.sampleRate
        let chunkSize = 4 * Int(LiveRemoteWhisperWorker.sampleRate)
        let silentChunk = [Float](repeating: 0, count: chunkSize)
        let speechChunk = [Float](repeating: 0.25, count: chunkSize)
        let waits = OSAllocatedUnfairLock(initialState: 0)
        let dynamicFrames = OSAllocatedUnfairLock(initialState: Int64(0))
        var utterances: [LiveRemoteUtterance] = []
        let worker = LiveRemoteWhisperWorker(
            recognizer: fakeRecognizer,
            frameCount: { _ in dynamicFrames.withLock { $0 } },
            readSamples: { _, range in
                let count = Int(range.upperBound - range.lowerBound)
                if range.upperBound <= silenceFrames {
                    return count == silentChunk.count ? silentChunk : [Float](repeating: 0, count: count)
                }
                return count == speechChunk.count ? speechChunk : [Float](repeating: 0.25, count: count)
            },
            wait: {
                let count = waits.withLock { state -> Int in
                    state += 1
                    return state
                }
                if count == 1 {
                    dynamicFrames.withLock { $0 = totalFrames }
                    await Task.yield()
                    return
                }
                throw CancellationError()
            }
        )
        worker.onUtterance = { utterances.append($0) }
        worker.start(audioURL: URL(fileURLWithPath: "/tmp/them.caf"), meetingLanguage: "en", targetIsEnglish: true)
        await waitUntil { waits.withLock { $0 > 1 } }

        XCTAssertEqual(utterances.count, 1)
        let first = try XCTUnwrap(utterances.first)
        XCTAssertEqual(first.start, 24, accuracy: 0.01)
        XCTAssertEqual(first.end, 28, accuracy: 0.01)
        XCTAssertEqual(first.text, korean)
        XCTAssertEqual(fakeRecognizer.loadCalls, 1)
    }

    func testCancelInFlightIncrementsGenerationAndDrawerReopenDoesNotDuplicateRemoteEntries() async {
        let korean = "잠깐만요."
        translator.detected[korean] = Locale.Language(identifier: "ko")
        translator.translations[korean] = "One moment."

        let gateState = OSAllocatedUnfairLock(initialState: (calls: 0, firstContinuation: CheckedContinuation<Void, Never>?.none))
        translator.gate = { _ in
            let isFirst = gateState.withLock { state -> Bool in
                state.calls += 1
                return state.calls == 1
            }
            if isFirst {
                await withCheckedContinuation { continuation in
                    gateState.withLock { $0.firstContinuation = continuation }
                }
            }
        }

        let rows = [LiveRow(at: 2, content: .speech(.them, text: korean, isFinal: true))]
        _ = sut.apply(preview: preview(rows), fallbackSource: Locale.Language(identifier: "en"), isRecording: true)
        await waitUntil { gateState.withLock { $0.firstContinuation != nil } }

        // Closing the drawer cancels the first task and increments generation.
        _ = sut.apply(preview: nil, fallbackSource: Locale.Language(identifier: "en"), isRecording: true)
        // Reopening spawns a replacement task for the same RowKey before the cancelled task's defer runs.
        _ = sut.apply(preview: preview(rows), fallbackSource: Locale.Language(identifier: "en"), isRecording: true)
        let releaseFirst = gateState.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state.firstContinuation = nil }
            return state.firstContinuation
        }
        releaseFirst?.resume()
        await waitUntil { self.sut.decorated(rows)[0].translation == "One moment." }

        // Another tick must not spawn a third task because the first task's defer must not have evicted the second.
        _ = sut.apply(preview: preview(rows), fallbackSource: Locale.Language(identifier: "en"), isRecording: true)
        await Task.yield()
        XCTAssertEqual(translator.translateCalls.count, 2)

        // Overlapping remote utterances from a 6 s catch-up rewind across close/reopen must not duplicate rows.
        translator.gate = nil
        let worker = LiveRemoteWhisperWorker(recognizer: FakeRemoteRecognizer())
        let controller = LiveTranslationController(translator: translator,
                                                   targetLanguage: Locale.Language(identifier: "en"),
                                                   remoteWorker: worker)
        worker.onUtterance?(LiveRemoteUtterance(start: 4, end: 8, text: korean, languageCode: "ko",
                                                translateToEnglishFallback: nil))
        await waitUntil { controller.decorated([]).count == 1 }

        _ = controller.apply(preview: nil, fallbackSource: Locale.Language(identifier: "en"), isRecording: true)
        worker.onUtterance?(LiveRemoteUtterance(start: 2, end: 8, text: korean, languageCode: "ko",
                                                translateToEnglishFallback: nil))
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(controller.decorated([]).count, 1)
    }

    func testDecoratedPreservesTeamsSpeakerAttributionAndAdjacentEnglishRows() async throws {
        let minji = try XCTUnwrap(TeamsSpeakerName("Minji"))
        let korean = "내일 오전 열 시에 합시다."
        translator.detected[korean] = Locale.Language(identifier: "ko")
        translator.translations[korean] = "Let's do it tomorrow at 10 AM."

        let worker = LiveRemoteWhisperWorker(recognizer: FakeRemoteRecognizer())
        let controller = LiveTranslationController(translator: translator,
                                                   targetLanguage: Locale.Language(identifier: "en"),
                                                   remoteWorker: worker)
        worker.onUtterance?(LiveRemoteUtterance(start: 4.0, end: 8.0, text: korean, languageCode: "ko",
                                                translateToEnglishFallback: nil))
        await waitUntil { controller.decorated([]).count == 1 }

        let beforeEnglish = LiveRow(at: 3.5, content: .speech(.them, text: "Passing over to Minji.", isFinal: true))
        let gibberishTeams = LiveRow(at: 4.5, content: .speech(.teams(minji), text: "nail ocean yell see", isFinal: true))
        let afterEnglish = LiveRow(at: 8.0, content: .speech(.them, text: "Thanks Minji.", isFinal: true))

        let decorated = controller.decorated([beforeEnglish, gibberishTeams, afterEnglish])
        XCTAssertEqual(decorated.count, 3)
        XCTAssertEqual(decorated[0], beforeEnglish)
        XCTAssertEqual(decorated[1], LiveRow(at: 4.0,
                                             content: .speech(.teams(minji), text: korean, isFinal: true),
                                             translation: "Korean → Let's do it tomorrow at 10 AM."))
        XCTAssertEqual(decorated[2], afterEnglish)
    }
}

private extension LanguageDetection {
    static func confident(_ language: String) -> LanguageDetection {
        LanguageDetection(topLanguage: language, logProbabilities: [language: log(0.95)])
    }
}

/// Gives `detections` in order, one for each slice, and nil after the last one.
private final class FakeRemoteSession: LiveRemoteSession {
    var detections: [LanguageDetection?] = []
    var transcription: SampleTranscription?
    var fallbackText: String?
    private(set) var detectCalls = 0
    private(set) var transcribedLanguages: [String?] = []
    private(set) var fallbackCalls = 0

    func detectLanguage(samples: [Float]) async throws -> LanguageDetection? {
        defer { detectCalls += 1 }
        return detectCalls < detections.count ? detections[detectCalls] : nil
    }

    func transcribeLive(samples: [Float], languageCode: String?) async throws -> SampleTranscription? {
        transcribedLanguages.append(languageCode)
        return transcription
    }

    func translateToEnglish(samples: [Float]) async throws -> String? {
        fallbackCalls += 1
        return fallbackText
    }
}

private final class FakeRemoteRecognizer: LiveRemoteRecognizing {
    let session = FakeRemoteSession()
    private(set) var loadCalls = 0

    func isAvailable() async -> Bool { true }

    func loadSession() async throws -> any LiveRemoteSession {
        loadCalls += 1
        return session
    }
}
