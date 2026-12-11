import AVFAudio
import XCTest
@testable import Mysli

final class MultilingualMeetingTests: XCTestCase {
    // MARK: - LanguageShortlistSelector

    func testShortlistEmptyReturnsTopLanguage() {
        let detection = LanguageDetection(topLanguage: "et", logProbabilities: ["et": log(0.6), "fi": log(0.3)])
        XCTAssertEqual(LanguageShortlistSelector.select(from: detection, preferred: []), "et")
    }

    func testShortlistPrefersShortlistedLanguageOverModerateNoise() {
        // Estonian edges out Finnish slightly on a short clip, but user's shortlist is English, Finnish, Swedish.
        let detection = LanguageDetection(topLanguage: "et", logProbabilities: [
            "et": log(0.48),
            "fi": log(0.42),
            "en": log(0.05),
            "sv": log(0.03),
        ])
        XCTAssertEqual(LanguageShortlistSelector.select(from: detection, preferred: ["en", "fi", "sv"]), "fi")
    }

    func testShortlistPriorityOrderBreaksCloseTies() {
        // English and Finnish are within priorityTieMargin (0.08); English is first in shortlist.
        let detection = LanguageDetection(topLanguage: "fi", logProbabilities: [
            "fi": log(0.46),
            "en": log(0.41),
            "sv": log(0.05),
        ])
        XCTAssertEqual(LanguageShortlistSelector.select(from: detection, preferred: ["en", "fi", "sv"]), "en")
    }

    func testShortlistAllowsHighConfidenceEscapeHatchForOtherLanguage() {
        // Korean clearly spoken (0.92) overrides an English/Finnish/Swedish shortlist.
        let detection = LanguageDetection(topLanguage: "ko", logProbabilities: [
            "ko": log(0.92),
            "en": log(0.04),
            "fi": log(0.02),
            "sv": log(0.01),
        ])
        XCTAssertEqual(LanguageShortlistSelector.select(from: detection, preferred: ["en", "fi", "sv"]), "ko")
    }

    func testShortlistFallsBackToPrimaryPreferredWhenWhisperReturnsOnlySingleUncertainOtherLanguage() {
        // Matches WhisperKit's real `detectLangauge` output, which populates only the winning token.
        let uncertainKorean = LanguageDetection(topLanguage: "ko", logProbabilities: ["ko": log(0.62)])
        XCTAssertEqual(LanguageShortlistSelector.select(from: uncertainKorean, preferred: ["en", "fi"]), "en")

        let confidentKorean = LanguageDetection(topLanguage: "ko", logProbabilities: ["ko": log(0.94)])
        XCTAssertEqual(LanguageShortlistSelector.select(from: confidentKorean, preferred: ["en", "fi"]), "ko")
    }

    // MARK: - UtteranceChunker

    func testUtteranceChunkerSplitsTwoUtterancesWithinThirtySeconds() {
        let rate = 16_000
        // 4 s speech + 1 s silence + 5 s speech = 10 s total (well under 30 s).
        let first = [Float](repeating: 0.2, count: 4 * rate)
        let pause = [Float](repeating: 0.0, count: 1 * rate)
        let second = [Float](repeating: 0.2, count: 5 * rate)
        let audio = first + pause + second

        let ranges = UtteranceChunker.chunk(audio, maxSamples: 30 * rate)
        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(ranges.first?.lowerBound, 0)
        XCTAssertEqual(ranges.last?.upperBound, audio.count)
        XCTAssertEqual(ranges[0].upperBound, ranges[1].lowerBound)
        // Split should fall inside the pause (between 4.0 s and 5.0 s).
        XCTAssertTrue((4 * rate...5 * rate).contains(ranges[0].upperBound))
    }

    func testUtteranceChunkerMergesTinyBurstIntoNeighbor() {
        let rate = 16_000
        let first = [Float](repeating: 0.2, count: 4 * rate)
        let pause = [Float](repeating: 0.0, count: 1 * rate)
        let tiny = [Float](repeating: 0.2, count: rate / 2) // 0.5 s < 2 s min
        let audio = first + pause + tiny

        let ranges = UtteranceChunker.chunk(audio, maxSamples: 30 * rate)
        XCTAssertEqual(ranges, [0..<audio.count])
    }

    func testUtteranceChunkerRespectsMaxSamplesCapOnContinuousSpeech() {
        let rate = 16_000
        let continuous = [Float](repeating: 0.2, count: 45 * rate)
        let maxSamples = 30 * rate

        let ranges = UtteranceChunker.chunk(continuous, maxSamples: maxSamples)
        XCTAssertGreaterThanOrEqual(ranges.count, 2)
        XCTAssertEqual(ranges.first?.lowerBound, 0)
        XCTAssertEqual(ranges.last?.upperBound, continuous.count)
        for range in ranges {
            XCTAssertLessThanOrEqual(range.count, maxSamples)
        }
    }

    // MARK: - Transcript multilingual formatting

    func testTranscriptKeepsLanguageSwitchesSeparateAndTagsMultilingualLines() {
        let segments: [MeetingTrack: [TranscriptSegment]] = [
            .microphone: [
                TranscriptSegment(start: 1, end: 4, text: "Hello everyone.", languageCode: "en"),
                TranscriptSegment(start: 4.5, end: 8, text: "Jatketaan suomeksi.", languageCode: "fi"),
            ]
        ]
        let lines = Transcript.merge(segments, rooms: .notDiarized)
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0].languageCode, "en")
        XCTAssertEqual(lines[1].languageCode, "fi")

        let md = Transcript.markdown(lines, title: "Sync", duration: 10, by: "Whisper",
                                     after: [], rooms: .notDiarized, teams: TeamsSpeakerEvidence.empty.scans)
        XCTAssertTrue(md.contains("**[00:00:01] Me:** [EN] Hello everyone."))
        XCTAssertTrue(md.contains("**[00:00:04] Me:** [FI] Jatketaan suomeksi."))
        // Correction parser still recognizes multilingual lines.
        let list = KnownWordsList(markdown: "- suomeksi → **Suomeksi** ✓\n")
        let corrected = Transcript.corrected(md, by: list.corrector)
        XCTAssertTrue(corrected.body.contains("**[00:00:04] Me:** [FI] Jatketaan Suomeksi."))
    }

    func testTranscriptOmitsLanguageTagsWhenSingleLanguage() {
        let segments: [MeetingTrack: [TranscriptSegment]] = [
            .microphone: [
                TranscriptSegment(start: 1, end: 4, text: "Hello.", languageCode: "en"),
                TranscriptSegment(start: 4.5, end: 7, text: "Still English.", languageCode: "en"),
            ]
        ]
        let lines = Transcript.merge(segments, rooms: .notDiarized)
        XCTAssertEqual(lines.count, 1)
        let md = Transcript.markdown(lines, title: "Sync", duration: 10, by: "Whisper",
                                     after: [], rooms: .notDiarized, teams: TeamsSpeakerEvidence.empty.scans)
        XCTAssertTrue(md.contains("**[00:00:01] Me:** Hello. Still English."))
        XCTAssertFalse(md.contains("[EN]"))
    }

    // MARK: - WhisperLiveTranscriber

    func testWhisperLiveTranscriberPreloadsSessionFlushesShortUtteranceAndHonorsOverride() async {
        final class FakeSession: LiveRemoteSession {
            var requestedLanguages: [String?] = []
            func transcribe(samples: [Float]) async throws -> LiveRemoteTranscription? { nil }
            func transcribeLive(samples: [Float], languageCode: String?) async throws -> SampleTranscription? {
                requestedLanguages.append(languageCode)
                return SampleTranscription(text: "Moi kaikki", languageCode: languageCode ?? "fi")
            }
            func translateToEnglish(samples: [Float]) async throws -> String? { nil }
        }
        final class FakeRecognizer: LiveRemoteRecognizing {
            let session = FakeSession()
            var loadCount = 0
            func isAvailable() async -> Bool { true }
            func loadSession() async throws -> any LiveRemoteSession {
                loadCount += 1
                return session
            }
        }

        let recognizer = FakeRecognizer()
        let transcriber = WhisperLiveTranscriber(recognizer: recognizer)
        let (micStream, micContinuation) = AsyncStream.makeStream(of: WrittenAudio.self)

        let updates = transcriber.updates(audio: [.microphone: micStream], languageOverride: { "fi" })
        // Yield 0.5 s of speech (shorter than old 1.2 s threshold) + 0.7 s silence.
        micContinuation.yield(makeBuffer(amplitude: 0.2, duration: 0.5, at: 0.0))
        micContinuation.yield(makeBuffer(amplitude: 0.0, duration: 0.7, at: 0.5))
        micContinuation.finish()

        var received: [LiveUpdate] = []
        for await update in updates {
            received.append(update)
        }

        XCTAssertEqual(recognizer.loadCount, 1)
        XCTAssertEqual(received.first, .started)
        let results = received.compactMap { update -> LiveResult? in
            if case .result(let r) = update { return r }
            return nil
        }
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.phrases.first?.text, "Moi kaikki")
        XCTAssertEqual(results.first?.phrases.first?.languageCode, "fi")
        XCTAssertEqual(recognizer.session.requestedLanguages, ["fi"])
    }

    // MARK: - SummaryLanguage & SummaryPrompt

    func testSummaryPromptIncludesTargetLanguageAndTranslationNote() {
        let fixed = SummaryPrompt.make(transcript: "Moi", knownWords: .none, summaryLanguage: .code("en"))
        XCTAssertTrue(fixed.contains("Write the notes in English"))
        XCTAssertTrue(fixed.contains("spoken in Finnish"))

        let matched = SummaryPrompt.make(transcript: "Hello / Moi", knownWords: .none, summaryLanguage: .matchTranscript)
        XCTAssertTrue(matched.contains("Write the notes in the language of the transcript"))
        XCTAssertTrue(matched.contains("multiple languages"))
    }

    // MARK: - Settings contracts

    func testMultilingualSettingsDefaultsAndRoundTripWithoutWritingOnRead() {
        let suite = "mysli.test.multilingual.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)

        XCTAssertEqual(settings.meetingAutoLanguages, [])
        XCTAssertEqual(settings.summaryLanguage, .matchTranscript)
        XCTAssertNil(defaults.object(forKey: "meetingAutoLanguages"))
        XCTAssertNil(defaults.object(forKey: "summaryLanguage"))

        settings.meetingAutoLanguages = ["en", "FI", "sv", "en", "invalid-code"]
        XCTAssertEqual(settings.meetingAutoLanguages, ["en", "fi", "sv"])

        settings.summaryLanguage = .code("en")
        XCTAssertEqual(settings.summaryLanguage, .code("en"))
        XCTAssertEqual(defaults.string(forKey: "summaryLanguage"), "en")

        settings.summaryLanguage = .matchTranscript
        XCTAssertNil(defaults.object(forKey: "summaryLanguage"))
    }

    func testLanguagePickerListIsTrimmedToCuratedLanguages() {
        let codes = Set(WhisperLanguages.choices.map(\.code))
        XCTAssertEqual(codes, ["de", "el", "en", "es", "fi", "fr", "hu", "ko", "nl", "sv"])
    }

    // MARK: - Helpers

    private func makeBuffer(amplitude: Float, duration: TimeInterval, at position: TimeInterval) -> WrittenAudio {
        let count = AVAudioFrameCount((duration * 16_000).rounded())
        let buffer = AVAudioPCMBuffer(pcmFormat: AudioTrackWriter.fileFormat, frameCapacity: count)!
        buffer.frameLength = count
        let sample = Int16(max(-32767, min(32767, amplitude * 32767)))
        if let ptr = buffer.int16ChannelData?[0] {
            for i in 0..<Int(count) { ptr[i] = sample }
        }
        return WrittenAudio(buffer: buffer, filePosition: position, rms: Double(amplitude))
    }
}
