import XCTest
@testable import Mysli

final class MultilingualMeetingTests: XCTestCase {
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

        XCTAssertEqual(settings.summaryLanguage, .matchTranscript)
        XCTAssertNil(defaults.object(forKey: "summaryLanguage"))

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

    func testWhisperLanguagesNormalizesLegacySpellingsForLocalesAndLanguages() {
        let pairs: [(input: String, expected: String)] = [
            ("nb", "no"),
            ("nb-NO", "no"),
            ("nn", "no"),
            ("nn-NO", "no"),
            ("jv", "jw"),
            ("fil", "tl"),
            ("fil-PH", "tl"),
            ("en-US", "en"),
        ]
        for (input, expected) in pairs {
            XCTAssertEqual(WhisperLanguages.normalizedCode(for: Locale.Language(identifier: input)), expected, input)
            XCTAssertEqual(WhisperLanguages.normalizedCode(for: Locale(identifier: input)), expected, input)
        }
    }
}
