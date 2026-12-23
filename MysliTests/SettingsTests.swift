import XCTest
@testable import Mysli

final class SettingsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var loginItem: FakeLoginItem!
    private var sut: Settings!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "SettingsTests")!
        defaults.removePersistentDomain(forName: "SettingsTests")
        loginItem = FakeLoginItem()
        sut = Settings(defaults: defaults, loginItem: loginItem, directoryExists: { _ in false })
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: "SettingsTests")
        super.tearDown()
    }

    func testSummaryToolDefaultsAndUnknownValuesDoNotWriteAndChoicesPersist() {
        XCTAssertEqual(sut.summaryTool, .automatic)
        XCTAssertNil(defaults.object(forKey: "summaryTool"))
        defaults.set("future", forKey: "summaryTool")
        XCTAssertEqual(sut.summaryTool, .automatic)
        XCTAssertEqual(defaults.string(forKey: "summaryTool"), "future")
        for tool in SummaryTool.allCases {
            sut.summaryTool = tool
            XCTAssertEqual(defaults.string(forKey: "summaryTool"), tool.rawValue)
            XCTAssertEqual(Settings(defaults: defaults, loginItem: loginItem).summaryTool, tool)
        }
    }

    func testTheOllamaPortAndModelUseTheirOwnKeysAndAnInvalidPortReadsAsTheDefault() {
        XCTAssertEqual(sut.ollamaChoice, OllamaChoice(port: 11434, model: nil))
        for invalid in [0, -1, 65_536] {
            defaults.set(invalid, forKey: "ollamaPort")
            XCTAssertEqual(sut.ollamaPort, 11434)
        }
        sut.ollamaPort = 65_535
        sut.ollamaModel = "llama3.1:8b"
        XCTAssertEqual(defaults.integer(forKey: "ollamaPort"), 65_535)
        XCTAssertEqual(defaults.string(forKey: "ollamaModel"), "llama3.1:8b")
        XCTAssertNil(defaults.object(forKey: "summaryTool"))
        XCTAssertEqual(sut.ollamaChoice, OllamaChoice(port: 65_535, model: "llama3.1:8b"))
    }

    func testSummaryStyleDefaultsAndUnknownValuesDoNotWriteAndChoicesPersist() {
        XCTAssertEqual(sut.summaryStyle, .automatic)
        XCTAssertNil(defaults.object(forKey: "summaryStyle"))
        defaults.set("future", forKey: "summaryStyle")
        XCTAssertEqual(sut.summaryStyle, .automatic)
        XCTAssertEqual(defaults.string(forKey: "summaryStyle"), "future")
        for style in SummaryStyle.allCases {
            sut.summaryStyle = style
            XCTAssertEqual(defaults.string(forKey: "summaryStyle"), style.rawValue)
            XCTAssertEqual(Settings(defaults: defaults, loginItem: loginItem).summaryStyle, style)
        }
    }

    func testAPIToolsAndModelsUseTheirKeysAndRawValuesAndAnUnknownOrOtherProviderModelReadsAsTheDefault() {
        XCTAssertEqual(sut.summaryModel(for: .anthropic), .anthropic(.sonnet))
        XCTAssertEqual(sut.summaryModel(for: .google), .google(.hydrogen))
        XCTAssertEqual(sut.dictationModel(for: .anthropic), .anthropic(.haiku))
        XCTAssertEqual(sut.dictationModel(for: .google), .google(.flashLite))
        for key in ["summaryModelAnthropic", "summaryModelGoogle", "dictationModel", "dictationModelGoogle"] {
            XCTAssertNil(defaults.object(forKey: key), key)
            defaults.set("future", forKey: key)
        }
        XCTAssertEqual(sut.summaryModel(for: .anthropic), .anthropic(.sonnet))
        XCTAssertEqual(sut.summaryModel(for: .google), .google(.hydrogen))
        XCTAssertEqual(sut.dictationModel(for: .anthropic), .anthropic(.haiku))
        XCTAssertEqual(sut.dictationModel(for: .google), .google(.flashLite))

        sut.summaryTool = .claudeAPI
        XCTAssertEqual(defaults.string(forKey: "summaryTool"), "claude-api")
        sut.summaryTool = .geminiAPI
        XCTAssertEqual(defaults.string(forKey: "summaryTool"), "gemini-api")
        sut.setSummaryModel(.anthropic(.fable))
        sut.setSummaryModel(.google(.flashLite))
        sut.setDictationModel(.anthropic(.sonnet))
        sut.setDictationModel(.google(.hydrogen))
        XCTAssertEqual(defaults.string(forKey: "summaryModelAnthropic"), "claude-fable-5-2")
        XCTAssertEqual(defaults.string(forKey: "summaryModelGoogle"), "gemini-3.5-flash-lite")
        XCTAssertEqual(defaults.string(forKey: "dictationModel"), "claude-sonnet-5-5")
        XCTAssertEqual(defaults.string(forKey: "dictationModelGoogle"), "gemini-4-hydrogen")
        let reloaded = Settings(defaults: defaults, loginItem: loginItem)
        XCTAssertEqual(reloaded.summaryModel(for: .anthropic), .anthropic(.fable))
        XCTAssertEqual(reloaded.summaryModel(for: .google), .google(.flashLite))
        XCTAssertEqual(reloaded.dictationModel(for: .anthropic), .anthropic(.sonnet))
        XCTAssertEqual(reloaded.dictationModel(for: .google), .google(.hydrogen))
        defaults.set("claude-opus-5-5", forKey: "dictationModel")
        XCTAssertEqual(sut.dictationModel(for: .anthropic), .anthropic(.haiku), "Dictation offers only Haiku and Sonnet")
        defaults.set("gemini-4-carbon", forKey: "dictationModelGoogle")
        XCTAssertEqual(sut.dictationModel(for: .google), .google(.flashLite), "Dictation offers only Flash-Lite and Hydrogen")

        defaults.set("gemini-4-carbon", forKey: "summaryModelAnthropic")
        defaults.set("claude-opus-5-5", forKey: "summaryModelGoogle")
        XCTAssertEqual(sut.summaryModel(for: .anthropic), .anthropic(.sonnet), "a model of another provider")
        XCTAssertEqual(sut.summaryModel(for: .google), .google(.hydrogen), "a model of another provider")
    }

    func testDictationPolishToolIsNoChoiceUntilOneIsStoredAndUnknownValuesDoNotWriteAndChoicesPersist() {
        XCTAssertNil(sut.dictationPolishTool)
        XCTAssertNil(defaults.object(forKey: "dictationPolishTool"))
        defaults.set("future", forKey: "dictationPolishTool")
        XCTAssertNil(sut.dictationPolishTool)
        XCTAssertEqual(defaults.string(forKey: "dictationPolishTool"), "future")
        for tool in DictationPolishTool.allCases {
            sut.dictationPolishTool = tool
            XCTAssertEqual(defaults.string(forKey: "dictationPolishTool"), tool.rawValue)
            XCTAssertEqual(Settings(defaults: defaults, loginItem: loginItem).dictationPolishTool, tool)
        }
    }

    func testThePolishToolInEffectIsTheStoredChoiceElseClaudeAPIWithAnAnthropicKeyElseClaudeCode() {
        XCTAssertEqual(DictationPolishTool.inEffect(chosen: nil, hasAnthropicKey: true), .claudeAPI)
        XCTAssertEqual(DictationPolishTool.inEffect(chosen: nil, hasAnthropicKey: false), .claudeCode)
        for tool in DictationPolishTool.allCases {
            XCTAssertEqual(DictationPolishTool.inEffect(chosen: tool, hasAnthropicKey: true), tool)
            XCTAssertEqual(DictationPolishTool.inEffect(chosen: tool, hasAnthropicKey: false), tool)
        }
    }

    func testDictationLanguageDefaultsToEnglishRejectsUnsupportedCodesWithoutWritingAndPersists() {
        XCTAssertEqual(sut.dictationLanguage, .language("en"))
        XCTAssertNil(defaults.object(forKey: "dictationLanguage"))
        defaults.set("eo", forKey: "dictationLanguage")
        XCTAssertEqual(sut.dictationLanguage, .language("en"))
        XCTAssertEqual(defaults.string(forKey: "dictationLanguage"), "eo")
        for choice in [DictationLanguage.language("fi"), .language("en"), .automatic] {
            sut.dictationLanguage = choice
            XCTAssertEqual(defaults.string(forKey: "dictationLanguage"), choice.rawValue)
            XCTAssertEqual(Settings(defaults: defaults, loginItem: loginItem).dictationLanguage, choice)
        }
    }

    func testTeamsSpeakerNamesAreOptInAndPersistWithTheDocumentedKey() {
        XCTAssertFalse(sut.teamsSpeakerNamesEnabled)
        sut.teamsSpeakerNamesEnabled = true
        XCTAssertEqual(defaults.object(forKey: "teamsSpeakerNamesEnabled") as? Bool, true)
        XCTAssertTrue(Settings(defaults: defaults, loginItem: loginItem).teamsSpeakerNamesEnabled)
        sut.teamsSpeakerNamesEnabled = false
        XCTAssertFalse(Settings(defaults: defaults, loginItem: loginItem).teamsSpeakerNamesEnabled)
    }

    func testActionItemsViewIsOptInAndPersistsWithDocumentedKey() {
        XCTAssertFalse(sut.actionItemsViewEnabled)
        XCTAssertNil(defaults.object(forKey: "actionItemsViewEnabled"))
        sut.actionItemsViewEnabled = true
        XCTAssertEqual(defaults.object(forKey: "actionItemsViewEnabled") as? Bool, true)
        XCTAssertTrue(Settings(defaults: defaults, loginItem: loginItem).actionItemsViewEnabled)
        sut.actionItemsViewEnabled = false
        XCTAssertFalse(Settings(defaults: defaults, loginItem: loginItem).actionItemsViewEnabled)
    }

    func testMicrophoneSavesTheUIDAndNameTogetherAndSystemDefaultRemovesBoth() {
        XCTAssertNil(sut.microphone)
        XCTAssertNil(defaults.object(forKey: "dictationMicrophoneUID"))
        let desk = MicrophoneDevice(uid: "AppleUSBAudioEngine:Desk:1", name: "Desk Mic")
        sut.microphone = desk
        XCTAssertEqual(defaults.string(forKey: "dictationMicrophoneUID"), desk.uid)
        XCTAssertEqual(defaults.string(forKey: "dictationMicrophoneName"), desk.name)
        let saved = defaults.persistentDomain(forName: "SettingsTests") as NSDictionary?
        XCTAssertEqual(Settings(defaults: defaults, loginItem: loginItem).microphone, desk)
        XCTAssertEqual(defaults.persistentDomain(forName: "SettingsTests") as NSDictionary?, saved)
        sut.microphone = nil
        XCTAssertNil(defaults.object(forKey: "dictationMicrophoneUID"))
        XCTAssertNil(defaults.object(forKey: "dictationMicrophoneName"))
        // A choice saved before Mysli saved names.
        defaults.set(desk.uid, forKey: "dictationMicrophoneUID")
        XCTAssertEqual(sut.microphone?.uid, desk.uid)
        XCTAssertNil(defaults.object(forKey: "dictationMicrophoneName"))
    }

    func testThumbnailDurationDefaultsToFiveAndRoundTrips() {
        XCTAssertEqual(sut.thumbnailDuration, 5.0)
        sut.thumbnailDuration = 15
        XCTAssertEqual(sut.thumbnailDuration, 15)
        XCTAssertEqual(Settings(defaults: defaults, loginItem: loginItem).thumbnailDuration, 15)
    }

    func testDisplayAwakeKeepsItsTrueDefaultAndExistingKey() {
        XCTAssertTrue(sut.keepDisplayAwake)
        XCTAssertNil(defaults.object(forKey: "keepDisplayAwake"))
        sut.keepDisplayAwake = false
        XCTAssertEqual(defaults.object(forKey: "keepDisplayAwake") as? Bool, false)
        XCTAssertFalse(Settings(defaults: defaults, loginItem: loginItem).keepDisplayAwake)
    }

    func testAutoHidePillWhenSharingDefaultsToTrueWithoutWritingAndRoundTrips() {
        XCTAssertTrue(sut.autoHidePillWhenSharing)
        XCTAssertNil(defaults.object(forKey: "autoHidePillWhenSharing"))
        sut.autoHidePillWhenSharing = false
        XCTAssertEqual(defaults.object(forKey: "autoHidePillWhenSharing") as? Bool, false)
        XCTAssertFalse(Settings(defaults: defaults, loginItem: loginItem).autoHidePillWhenSharing)
        sut.autoHidePillWhenSharing = true
        XCTAssertTrue(Settings(defaults: defaults, loginItem: loginItem).autoHidePillWhenSharing)
    }

    func testContextSetterSavesThePathAndNilRemovesTheKey() {
        sut.meetingContextFile = URL(fileURLWithPath: "/Users/example/background.md")
        XCTAssertEqual(defaults.string(forKey: "meetingContextFile"), "/Users/example/background.md")
        sut.meetingContextFile = nil
        XCTAssertNil(defaults.object(forKey: "meetingContextFile"))
    }

    func testMeetingContextHasNoDefaultAndReadsEachNewPath() {
        XCTAssertNil(sut.meetingContextFile)
        defaults.set("", forKey: "meetingContextFile")
        XCTAssertNil(sut.meetingContextFile)
        defaults.set("~/context.md", forKey: "meetingContextFile")
        XCTAssertEqual(sut.meetingContextFile?.path, NSHomeDirectory() + "/context.md")
        defaults.set("/other/context.md", forKey: "meetingContextFile")
        XCTAssertEqual(sut.meetingContextFile?.path, "/other/context.md")
    }

    func testWindowTilingDefaultsToFalseOnNewInstallAndRoundTrips() {
        XCTAssertFalse(sut.windowTilingEnabled)
        sut.windowTilingEnabled = true
        XCTAssertTrue(sut.windowTilingEnabled)
        XCTAssertTrue(Settings(defaults: defaults, loginItem: loginItem).windowTilingEnabled)
        sut.windowTilingEnabled = false
        XCTAssertFalse(Settings(defaults: defaults, loginItem: loginItem).windowTilingEnabled)
    }

    func testScreenshotShortcutsDefaultToOffOnNewInstallAndRoundTrip() {
        XCTAssertFalse(sut.screenshotShortcutsEnabled)
        sut.screenshotShortcutsEnabled = true
        XCTAssertEqual(defaults.object(forKey: "screenshotShortcutsEnabled") as? Bool, true)
        XCTAssertTrue(Settings(defaults: defaults, loginItem: loginItem).screenshotShortcutsEnabled)
        sut.screenshotShortcutsEnabled = false
        XCTAssertEqual(defaults.object(forKey: "screenshotShortcutsEnabled") as? Bool, false)
    }

    func testClipboardHistoryEnabledDefaultsToFalseOnNewInstallAndRoundTrips() {
        XCTAssertFalse(sut.clipboardHistoryEnabled)
        sut.clipboardHistoryEnabled = true
        XCTAssertTrue(sut.clipboardHistoryEnabled)
        XCTAssertTrue(Settings(defaults: defaults, loginItem: loginItem).clipboardHistoryEnabled)
        sut.clipboardHistoryEnabled = false
        XCTAssertFalse(Settings(defaults: defaults, loginItem: loginItem).clipboardHistoryEnabled)
    }

    func testToolSwitchesReadWithoutWritingAndPersistWithTheirKeys() {
        for (key, property, expectedDefault) in [
            ("meetingsEnabled", \Settings.meetingsEnabled, true),
            ("dictationEnabled", \Settings.dictationEnabled, true),
            ("keepAwakeEnabled", \Settings.keepAwakeEnabled, false)
        ] {
            XCTAssertEqual(sut[keyPath: property], expectedDefault, key)
            XCTAssertNil(defaults.object(forKey: key), key)
            sut[keyPath: property] = !expectedDefault
            XCTAssertEqual(defaults.object(forKey: key) as? Bool, !expectedDefault, key)
            XCTAssertEqual(Settings(defaults: defaults, loginItem: loginItem)[keyPath: property], !expectedDefault, key)
            sut[keyPath: property] = expectedDefault
            XCTAssertEqual(defaults.object(forKey: key) as? Bool, expectedDefault, key)
        }
    }

    func testExistingInstallWithFinishedOnboardingPreservesLegacyDefaultsWithoutWriting() {
        defaults.set(true, forKey: "onboardingFinished")
        defaults.set(false, forKey: "clipboardHistoryEnabled")
        let before = defaults.persistentDomain(forName: "SettingsTests")! as NSDictionary
        let upgraded = Settings(defaults: defaults, loginItem: loginItem)

        XCTAssertEqual(upgraded.enabledTools, [.screenshots, .windows, .keepAwake, .meetings])
        XCTAssertFalse(upgraded.dictationEnabled)
        XCTAssertFalse(upgraded.launcherEnabled)
        XCTAssertEqual(defaults.persistentDomain(forName: "SettingsTests")! as NSDictionary, before)
    }

    func testMeetingsFolderDefaultsToMysliMeetingsInTheHomeFolderAndPreservesExistingLegacyFolder() {
        let home = URL(fileURLWithPath: "/Users/test", isDirectory: true)
        let fresh = Settings(defaults: defaults, loginItem: loginItem, homeDirectory: home, directoryExists: { _ in false })
        XCTAssertEqual(fresh.meetingsFolder.path, "/Users/test/mysli-meetings")
        XCTAssertNil(defaults.object(forKey: "meetingsFolder"))

        let upgraded = Settings(defaults: defaults, loginItem: loginItem, homeDirectory: home,
                                directoryExists: { $0.lastPathComponent == "Meetings" })
        XCTAssertEqual(upgraded.meetingsFolder.path, "/Users/test/Meetings")
        XCTAssertEqual(upgraded.knownWordsFile.path, "/Users/test/Meetings/known-words.md")
        XCTAssertNil(defaults.object(forKey: "meetingsFolder"))

        let bothPresent = Settings(defaults: defaults, loginItem: loginItem, homeDirectory: home, directoryExists: { _ in true })
        XCTAssertEqual(bothPresent.meetingsFolder.path, "/Users/test/mysli-meetings")
    }

    func testChosenMeetingsFolderPersists() {
        let chosen = URL(fileURLWithPath: "/Users/test/Meeting notes", isDirectory: true)
        sut.meetingsFolder = chosen
        XCTAssertEqual(defaults.string(forKey: "meetingsFolder"), chosen.path)
        XCTAssertEqual(Settings(defaults: defaults, loginItem: loginItem).meetingsFolder, chosen)
    }

    func testMeetingsFolderReadsThePathSetWithDefaultsWrite() {
        defaults.set("/Users/test/work/notes", forKey: "meetingsFolder")
        XCTAssertEqual(sut.meetingsFolder.path, "/Users/test/work/notes")

        defaults.set("~/Notes", forKey: "meetingsFolder")
        XCTAssertEqual(sut.meetingsFolder.path, NSHomeDirectory() + "/Notes")
    }

    func testKnownWordsFileDefaultsToKnownWordsMdInTheMeetingsFolderAndFollowsIt() {
        XCTAssertEqual(sut.knownWordsFile.path, NSHomeDirectory() + "/mysli-meetings/known-words.md")

        defaults.set("~/Notes", forKey: "meetingsFolder")
        XCTAssertEqual(sut.knownWordsFile.path, NSHomeDirectory() + "/Notes/known-words.md")
    }

    func testKnownWordsFileReadsThePathSetWithDefaultsWrite() {
        defaults.set("/Users/test/maps/terms.md", forKey: "knownWordsFile")
        XCTAssertEqual(sut.knownWordsFile.path, "/Users/test/maps/terms.md")

        defaults.set("~/maps/terms.md", forKey: "knownWordsFile")
        XCTAssertEqual(sut.knownWordsFile.path, NSHomeDirectory() + "/maps/terms.md")
    }

    func testMeetingLocaleDefaultsToUSEnglishAndSavesABCP47Tag() {
        XCTAssertEqual(sut.meetingLanguage, .default)
        XCTAssertNil(defaults.object(forKey: "meetingLocale"))

        defaults.set("de-DE", forKey: "meetingLocale")
        XCTAssertEqual(sut.meetingLanguage, .locale(Locale(identifier: "de-DE")))

        defaults.set("auto", forKey: "meetingLocale")
        XCTAssertEqual(sut.meetingLanguage, .automatic)

        sut.meetingLanguage = .locale(Locale(identifier: "fi_FI"))
        XCTAssertEqual(defaults.string(forKey: "meetingLocale"), "fi-FI")
        XCTAssertEqual(sut.meetingLanguage, .locale(Locale(identifier: "fi_FI")))

        sut.meetingLanguage = .automatic
        XCTAssertEqual(defaults.string(forKey: "meetingLocale"), "auto")
    }

    func testMeetingControlsTopRightDefaultsToNilAndRoundTrips() {
        XCTAssertNil(sut.meetingControlsTopRight)

        sut.meetingControlsTopRight = CGPoint(x: 1200.5, y: 840)

        XCTAssertEqual(Settings(defaults: defaults, loginItem: loginItem).meetingControlsTopRight,
                       CGPoint(x: 1200.5, y: 840))
    }

    func testMeetingControlsTopRightSetToNilForgetsThePosition() {
        sut.meetingControlsTopRight = CGPoint(x: 10, y: 20)

        sut.meetingControlsTopRight = nil

        XCTAssertNil(defaults.object(forKey: "meetingControlsTopRight"))
        XCTAssertNil(sut.meetingControlsTopRight)
    }

    func testMeetingTranscriptHeightDefaultsTo280AndRoundTrips() {
        XCTAssertEqual(sut.meetingTranscriptHeight, 280)

        sut.meetingTranscriptHeight = 360

        XCTAssertEqual(Settings(defaults: defaults, loginItem: loginItem).meetingTranscriptHeight, 360)
    }

    func testSetLaunchAtLoginReturnsAMessageWhenTheChangeDidNotApply() {
        XCTAssertNil(sut.setLaunchAtLogin(true))

        loginItem.errorToThrow = NSError(domain: "test", code: 1,
                                         userInfo: [NSLocalizedDescriptionKey: "Registration refused"])
        XCTAssertEqual(sut.setLaunchAtLogin(false), "Registration refused")

        let pending = Settings(defaults: defaults, loginItem: PendingLoginItem())
        let message = pending.setLaunchAtLogin(true)
        XCTAssertTrue(message?.contains("Login Items & Extensions") ?? false, message ?? "no message")
    }

    func testLauncherProtectedFoldersRequestedDefaultsFalseWithoutWritingAndPersistsOnUserChoice() {
        XCTAssertFalse(sut.launcherProtectedFoldersRequested)
        XCTAssertNil(defaults.object(forKey: "launcherProtectedFoldersRequested"))

        sut.launcherProtectedFoldersRequested = true

        XCTAssertEqual(defaults.object(forKey: "launcherProtectedFoldersRequested") as? Bool, true)
        XCTAssertTrue(Settings(defaults: defaults, loginItem: loginItem).launcherProtectedFoldersRequested)
    }
}

/// Accepts every request but stays off, as macOS does while a login item waits for approval.
private struct PendingLoginItem: LoginItemManaging {
    var isEnabled: Bool { false }
    func setEnabled(_ enabled: Bool) throws {}
}
