import XCTest
@testable import Mysli

final class FakeLiveTranslator: LiveTranslating, @unchecked Sendable {
    var languages: [Locale.Language] = ["en", "ko", "fi"].map(Locale.Language.init(identifier:))
    var detected: [String: Locale.Language] = [:]
    var availabilities: [String: LiveTranslationAvailability] = [:]
    var translations: [String: String] = [:]
    var error: Error?
    private(set) var translateCalls: [(text: String, source: String, target: String)] = []
    private(set) var availabilityCalls: [(source: String, target: String)] = []

    func supportedLanguages() async -> [Locale.Language] { languages }

    func detectLanguage(of text: String) -> Locale.Language? { detected[text] }

    func availability(from source: Locale.Language, to target: Locale.Language) async -> LiveTranslationAvailability {
        let pair = "\(source.minimalIdentifier)->\(target.minimalIdentifier)"
        availabilityCalls.append((source.minimalIdentifier, target.minimalIdentifier))
        return availabilities[pair] ?? .installed
    }

    func translate(_ text: String, from source: Locale.Language, to target: Locale.Language) async throws -> String {
        translateCalls.append((text, source.minimalIdentifier, target.minimalIdentifier))
        if let error { throw error }
        return translations[text] ?? "[\(target.minimalIdentifier)] \(text)"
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

        sut.update(rows: rows, fallbackSource: Locale.Language(identifier: "en"), isActive: true)
        await waitUntil { self.sut.decorated(rows)[1].translation != nil }

        let decorated = sut.decorated(rows)
        XCTAssertNil(decorated[0].translation)
        XCTAssertEqual(decorated[1].translation, "Wait a moment, let me check.")
        XCTAssertNil(decorated[2].translation)
        XCTAssertNil(decorated[3].translation)
        XCTAssertEqual(translator.translateCalls.count, 1)
    }

    func testFallsBackToMeetingLocaleWhenLanguageDetectionIsUncertain() async {
        translator.translations["네"] = "Yes"
        let rows = [LiveRow(at: 1, content: .speech(.them, text: "네", isFinal: true))]

        sut.update(rows: rows, fallbackSource: Locale.Language(identifier: "ko"), isActive: true)
        await waitUntil { self.sut.decorated(rows)[0].translation != nil }

        XCTAssertEqual(sut.decorated(rows)[0].translation, "Yes")
    }

    func testPreservesCachedTranslationWhenSpeakerLabelUpdates() async throws {
        translator.detected["잠깐만요."] = Locale.Language(identifier: "ko")
        translator.translations["잠깐만요."] = "One moment."
        let initial = [LiveRow(at: 2, content: .speech(.them, text: "잠깐만요.", isFinal: true))]

        sut.update(rows: initial, fallbackSource: nil, isActive: true)
        await waitUntil { self.sut.decorated(initial)[0].translation == "One moment." }

        let minji = try XCTUnwrap(TeamsSpeakerName("Minji"))
        let renamed = [LiveRow(at: 2, content: .speech(.teams(minji), text: "잠깐만요.", isFinal: true))]
        sut.update(rows: renamed, fallbackSource: nil, isActive: true)

        XCTAssertEqual(sut.decorated(renamed)[0].translation, "One moment.")
        XCTAssertEqual(translator.translateCalls.count, 1)
    }

    func testDoesNotTranslateWhileInactive() async {
        translator.detected["잠깐만요."] = Locale.Language(identifier: "ko")
        let rows = [LiveRow(at: 1, content: .speech(.them, text: "잠깐만요.", isFinal: true))]

        sut.update(rows: rows, fallbackSource: nil, isActive: false)
        await Task.yield()

        XCTAssertTrue(translator.translateCalls.isEmpty)
        XCTAssertNil(sut.decorated(rows)[0].translation)
    }

    func testMissingLanguagePackSetsStatusWithoutTranslatingOrDownloading() async {
        translator.detected["잠깐만요."] = Locale.Language(identifier: "ko")
        translator.availabilities["ko->en"] = .needsDownload
        let rows = [LiveRow(at: 1, content: .speech(.them, text: "잠깐만요.", isFinal: true))]

        sut.update(rows: rows, fallbackSource: nil, isActive: true)
        await waitUntil { self.sut.status == .missingPack(language: "Korean") }

        XCTAssertTrue(translator.translateCalls.isEmpty)
        XCTAssertEqual(translator.availabilityCalls.count, 1)
    }

    func testUnsupportedLanguagePairSetsUnsupportedStatus() async {
        translator.detected["Hei kaikille."] = Locale.Language(identifier: "fi")
        translator.availabilities["fi->en"] = .unsupported
        let rows = [LiveRow(at: 1, content: .speech(.them, text: "Hei kaikille.", isFinal: true))]

        sut.update(rows: rows, fallbackSource: nil, isActive: true)
        await waitUntil { self.sut.status == .unsupported(language: "Finnish") }

        XCTAssertTrue(translator.translateCalls.isEmpty)
    }

    func testChangingTargetLanguageClearsPreviousTranslationsAndResetClearsSession() async {
        translator.detected["잠깐만요."] = Locale.Language(identifier: "ko")
        translator.translations["잠깐만요."] = "One moment."
        let rows = [LiveRow(at: 1, content: .speech(.them, text: "잠깐만요.", isFinal: true))]

        sut.update(rows: rows, fallbackSource: nil, isActive: true)
        await waitUntil { self.sut.decorated(rows)[0].translation == "One moment." }

        sut.setTargetLanguage(nil)
        XCTAssertEqual(sut.status, .off)
        XCTAssertNil(sut.decorated(rows)[0].translation)

        sut.setTargetLanguage(Locale.Language(identifier: "en"))
        sut.update(rows: rows, fallbackSource: nil, isActive: true)
        await waitUntil { self.sut.decorated(rows)[0].translation == "One moment." }

        sut.reset()
        XCTAssertNil(sut.decorated(rows)[0].translation)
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
}
