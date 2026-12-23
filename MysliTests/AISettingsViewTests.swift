import XCTest
@testable import Mysli

@MainActor
final class AISettingsViewTests: XCTestCase {
    private func makeDefaults(_ suffix: String) throws -> (UserDefaults, String) {
        let suite = "AISettingsViewTests.\(suffix)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func fire(_ control: NSControl) {
        _ = control.sendAction(control.action, to: control.target)
    }

    func testWithoutAStoredChoiceThePolishPickerFollowsTheAnthropicKeyAndWritesNothing() async throws {
        let (defaults, suite) = try makeDefaults("noStoredChoice")
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in })
        let sut = AISettingsView(settings: Settings(defaults: defaults), apiKeys: keys, shellPaths: .inert, ollamaModels: .inert,
                                 openURL: { _ in })
        XCTAssertEqual(sut.dictationPolishTool.titleOfSelectedItem, DictationPolishTool.claudeCode.title)
        XCTAssertTrue(sut.summaryAPIKeys.isHidden)
        XCTAssertTrue(sut.dictationAPIKeys.isHidden)

        _ = await keys.save("sk-test", for: .anthropic)
        XCTAssertEqual(sut.dictationPolishTool.titleOfSelectedItem, DictationPolishTool.claudeAPI.title)
        XCTAssertTrue(sut.controls.contains { $0 === sut.dictationModel })
        XCTAssertFalse(sut.dictationAPIKeys.isHidden)
        XCTAssertEqual(sut.dictationAPIKeys.visibleProviders, [.anthropic])

        try await keys.remove(for: .anthropic)
        XCTAssertEqual(sut.dictationPolishTool.titleOfSelectedItem, DictationPolishTool.claudeCode.title)
        XCTAssertTrue(sut.dictationAPIKeys.isHidden)
        XCTAssertNil(defaults.object(forKey: "dictationPolishTool"))
    }

    func testAppleOnDeviceIsOfferedOnlyWhenAvailableAndStoredUnavailableShowsWarningWithoutWriting() throws {
        let (defaults, suite) = try makeDefaults("onDevice")
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        let keys = APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in })

        var available = false
        let sut = AISettingsView(settings: settings, apiKeys: keys, shellPaths: .inert, ollamaModels: .inert,
                                 onDeviceAvailable: { available }, openURL: { _ in })
        XCTAssertFalse(sut.dictationPolishTool.itemTitles.contains(DictationPolishTool.appleOnDevice.title))

        available = true
        sut.refresh()
        XCTAssertTrue(sut.dictationPolishTool.itemTitles.contains(DictationPolishTool.appleOnDevice.title))
        sut.dictationPolishTool.selectItem(withTitle: DictationPolishTool.appleOnDevice.title)
        fire(sut.dictationPolishTool)
        XCTAssertEqual(settings.dictationPolishTool, .appleOnDevice)
        XCTAssertFalse(sut.controls.contains { $0 === sut.dictationModel })
        XCTAssertTrue(sut.dictationToolMissing.isHidden)

        available = false
        sut.refresh()
        XCTAssertEqual(settings.dictationPolishTool, .appleOnDevice, "Refresh never overwrites a stored choice.")
        XCTAssertEqual(sut.dictationPolishTool.titleOfSelectedItem, DictationPolishTool.appleOnDevice.title)
        XCTAssertEqual(sut.dictationPolishTool.selectedItem?.isEnabled, false)
        XCTAssertFalse(sut.dictationToolMissing.isHidden)

        sut.dictationPolishTool.selectItem(withTitle: DictationPolishTool.localOnly.title)
        fire(sut.dictationPolishTool)
        XCTAssertEqual(settings.dictationPolishTool, .localOnly)
        XCTAssertFalse(sut.dictationPolishTool.itemTitles.contains(DictationPolishTool.appleOnDevice.title))
    }

    func testAppleOnDeviceSummaryToolOfferedOnlyWhenAvailableAndStoredUnavailableShowsWarningWithoutWriting() throws {
        let (defaults, suite) = try makeDefaults("onDeviceSummary")
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        let keys = APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in })

        var available = false
        let sut = AISettingsView(settings: settings, apiKeys: keys, shellPaths: .inert, ollamaModels: .inert,
                                 onDeviceAvailable: { available }, openURL: { _ in })
        XCTAssertFalse(sut.summaryTool.itemTitles.contains(SummaryTool.appleOnDevice.title))

        available = true
        sut.refresh()
        XCTAssertTrue(sut.summaryTool.itemTitles.contains(SummaryTool.appleOnDevice.title))
        sut.summaryTool.selectItem(withTitle: SummaryTool.appleOnDevice.title)
        fire(sut.summaryTool)
        XCTAssertEqual(settings.summaryTool, .appleOnDevice)
        XCTAssertEqual(settings.dictationPolishTool, .appleOnDevice)
        XCTAssertFalse(sut.showsSeparateDictation)
        XCTAssertTrue(sut.summaryAPIKeys.isHidden)
        XCTAssertTrue(sut.summaryCLISection.isHidden)
        XCTAssertTrue(sut.summaryToolMissing.isHidden)

        available = false
        sut.refresh()
        XCTAssertEqual(settings.summaryTool, .appleOnDevice, "Refresh never overwrites a stored choice.")
        XCTAssertEqual(sut.summaryTool.titleOfSelectedItem, SummaryTool.appleOnDevice.title)
        XCTAssertEqual(sut.summaryTool.selectedItem?.isEnabled, false)
        XCTAssertFalse(sut.summaryToolMissing.isHidden)

        // Switching dictation to a working tool while Apple on-device is unavailable hides unification
        // so the user is not offered a switch back onto an unavailable polish tool.
        sut.useDifferentDictationTool.state = .on
        fire(sut.useDifferentDictationTool)
        sut.dictationPolishTool.selectItem(withTitle: DictationPolishTool.localOnly.title)
        fire(sut.dictationPolishTool)
        XCTAssertFalse(sut.canUnifyDictation)
        XCTAssertTrue(sut.showsSeparateDictation)

        sut.summaryTool.selectItem(withTitle: SummaryTool.automatic.title)
        fire(sut.summaryTool)
        XCTAssertEqual(settings.summaryTool, .automatic)
        XCTAssertFalse(sut.summaryTool.itemTitles.contains(SummaryTool.appleOnDevice.title))
    }

    func testChoosingAnAISolutionAdaptsVisibleControlsAPIKeysAndCLIRows() throws {
        let (defaults, suite) = try makeDefaults("adaptive")
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        let keys = APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in })
        let sut = AISettingsView(settings: settings, apiKeys: keys, shellPaths: .inert, ollamaModels: .inert, openURL: { _ in })

        // Default Automatic: both CLIs, separate dictation, no API key cards.
        XCTAssertEqual(sut.visibleSummaryCLIs, [.antigravity, .claude])
        XCTAssertFalse(sut.summaryCLISection.isHidden)
        XCTAssertTrue(sut.summaryAPIKeys.isHidden)
        XCTAssertTrue(sut.dictationAPIKeys.isHidden)
        XCTAssertTrue(sut.dictationCLISection.isHidden)
        XCTAssertTrue(sut.showsSeparateDictation)
        XCTAssertFalse(sut.canUnifyDictation)

        // Claude API: unifies both summaries & dictation, shows only Anthropic key + models, hides CLIs.
        sut.summaryTool.selectItem(withTitle: SummaryTool.claudeAPI.title)
        fire(sut.summaryTool)
        XCTAssertEqual(settings.summaryTool, .claudeAPI)
        XCTAssertEqual(settings.dictationPolishTool, .claudeAPI)
        XCTAssertFalse(sut.showsSeparateDictation)
        XCTAssertTrue(sut.canUnifyDictation)
        XCTAssertEqual(sut.useDifferentDictationTool.state, .off)
        XCTAssertFalse(sut.summaryAPIKeys.isHidden)
        XCTAssertEqual(sut.summaryAPIKeys.visibleProviders, [.anthropic])
        XCTAssertTrue(sut.summaryCLISection.isHidden)
        XCTAssertTrue(sut.dictationAPIKeys.isHidden)
        XCTAssertTrue(sut.dictationCLISection.isHidden)
        XCTAssertTrue(sut.controls.contains { $0 === sut.summaryModel })
        XCTAssertTrue(sut.controls.contains { $0 === sut.summaryDictationModel })
        XCTAssertFalse(sut.controls.contains { $0 === sut.dictationPolishTool })

        // Gemini API: switches unified solution to Google only.
        sut.summaryTool.selectItem(withTitle: SummaryTool.geminiAPI.title)
        fire(sut.summaryTool)
        XCTAssertEqual(settings.summaryTool, .geminiAPI)
        XCTAssertEqual(settings.dictationPolishTool, .geminiAPI)
        XCTAssertEqual(sut.summaryAPIKeys.visibleProviders, [.google])
        XCTAssertFalse(sut.showsSeparateDictation)

        // Claude Code: hides all API key cards & models, shows only Claude Code CLI.
        sut.summaryTool.selectItem(withTitle: SummaryTool.claude.title)
        fire(sut.summaryTool)
        XCTAssertEqual(settings.summaryTool, .claude)
        XCTAssertEqual(settings.dictationPolishTool, .claudeCode)
        XCTAssertFalse(sut.showsSeparateDictation)
        XCTAssertTrue(sut.summaryAPIKeys.isHidden)
        XCTAssertTrue(sut.dictationAPIKeys.isHidden)
        XCTAssertFalse(sut.summaryCLISection.isHidden)
        XCTAssertEqual(sut.visibleSummaryCLIs, [.claude])
        XCTAssertFalse(sut.controls.contains { $0 === sut.summaryModel })
        XCTAssertFalse(sut.controls.contains { $0 === sut.summaryDictationModel })

        // Antigravity: shows only Antigravity CLI at top and separate Dictation (still Claude Code) below.
        sut.summaryTool.selectItem(withTitle: SummaryTool.antigravity.title)
        fire(sut.summaryTool)
        XCTAssertEqual(settings.summaryTool, .antigravity)
        XCTAssertEqual(settings.dictationPolishTool, .claudeCode)
        XCTAssertTrue(sut.showsSeparateDictation)
        XCTAssertFalse(sut.canUnifyDictation)
        XCTAssertEqual(sut.visibleSummaryCLIs, [.antigravity])
        XCTAssertFalse(sut.dictationCLISection.isHidden)
        XCTAssertTrue(sut.summaryAPIKeys.isHidden)
        XCTAssertTrue(sut.dictationAPIKeys.isHidden)
    }

    func testDifferentDictationOverridePreservesIndependentChoiceAndCollapsesWhenTurnedOff() throws {
        let (defaults, suite) = try makeDefaults("override")
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        settings.summaryTool = .claudeAPI
        settings.dictationPolishTool = .claudeAPI
        let keys = APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in })
        let sut = AISettingsView(settings: settings, apiKeys: keys, shellPaths: .inert, ollamaModels: .inert, openURL: { _ in })

        XCTAssertFalse(sut.showsSeparateDictation)
        let beforeToggle = defaults.persistentDomain(forName: suite)! as NSDictionary

        // Turning the override switch on reveals the dictation picker without writing preferences.
        sut.useDifferentDictationTool.state = .on
        fire(sut.useDifferentDictationTool)
        XCTAssertTrue(sut.showsSeparateDictation)
        XCTAssertEqual(defaults.persistentDomain(forName: suite)! as NSDictionary, beforeToggle)
        XCTAssertTrue(sut.controls.contains { $0 === sut.dictationPolishTool })
        XCTAssertTrue(sut.controls.contains { $0 === sut.dictationModel })
        XCTAssertFalse(sut.controls.contains { $0 === sut.summaryDictationModel })
        XCTAssertTrue(sut.dictationAPIKeys.isHidden, "Claude API key is already shown under Summary tool")

        // Choosing Gemini API for dictation reveals Google's key card under Dictation.
        sut.dictationPolishTool.selectItem(withTitle: DictationPolishTool.geminiAPI.title)
        fire(sut.dictationPolishTool)
        XCTAssertEqual(settings.dictationPolishTool, .geminiAPI)
        XCTAssertEqual(sut.summaryAPIKeys.visibleProviders, [.anthropic])
        XCTAssertFalse(sut.dictationAPIKeys.isHidden)
        XCTAssertEqual(sut.dictationAPIKeys.visibleProviders, [.google])

        // Switching Summary tool to Claude Code keeps the explicit Gemini API dictation choice.
        sut.summaryTool.selectItem(withTitle: SummaryTool.claude.title)
        fire(sut.summaryTool)
        XCTAssertEqual(settings.summaryTool, .claude)
        XCTAssertEqual(settings.dictationPolishTool, .geminiAPI)
        XCTAssertTrue(sut.showsSeparateDictation)
        XCTAssertTrue(sut.summaryAPIKeys.isHidden)
        XCTAssertFalse(sut.dictationAPIKeys.isHidden)
        XCTAssertEqual(sut.dictationAPIKeys.visibleProviders, [.google])

        // Turning the override switch off reunifies dictation with Claude Code.
        sut.useDifferentDictationTool.state = .off
        fire(sut.useDifferentDictationTool)
        XCTAssertEqual(settings.dictationPolishTool, .claudeCode)
        XCTAssertFalse(sut.showsSeparateDictation)
        XCTAssertTrue(sut.dictationAPIKeys.isHidden)
    }

    func testInactiveSavedAPIKeysAppearInCollapsedDisclosureAndCanBeRemoved() async throws {
        let (defaults, suite) = try makeDefaults("otherKeys")
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        settings.summaryTool = .claudeAPI
        settings.dictationPolishTool = .claudeAPI
        let keys = APIKeys(store: InMemoryAPIKeyStore([.anthropic: "sk-ant", .google: "AIza-gem"]), check: { _, _ in })
        await keys.load()
        let sut = AISettingsView(settings: settings, apiKeys: keys, shellPaths: .inert, ollamaModels: .inert, openURL: { _ in })

        XCTAssertEqual(sut.inactiveSavedProviders, [.google])
        XCTAssertFalse(sut.otherSavedKeysSection.isHidden)
        XCTAssertFalse(sut.otherSavedKeysDisclosure.isAccessibilityExpanded())
        XCTAssertTrue(sut.controls.contains { $0 === sut.otherSavedKeysDisclosure })
        let removeGoogle = try XCTUnwrap(sut.otherSavedKeyRemoveButtons[.google])
        XCTAssertFalse(sut.controls.contains { $0 === removeGoogle }, "collapsed disclosure omits its inner buttons")

        // Expanding the disclosure reveals the Remove button and includes it in the key-view loop.
        sut.otherSavedKeysDisclosure.performClick(nil)
        XCTAssertTrue(sut.otherSavedKeysDisclosure.isAccessibilityExpanded())
        XCTAssertTrue(sut.controls.contains { $0 === removeGoogle })
        XCTAssertFalse(sut.otherSavedKeysDisclosure.accessibilityLabel()?.isEmpty ?? true)
        XCTAssertFalse(removeGoogle.accessibilityLabel()?.isEmpty ?? true)

        // Expanded disclosure and its Remove control stay inside the compact viewport width.
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 390, height: 800))
        SettingsLayout.fill(sut, in: host)
        host.layoutSubtreeIfNeeded()
        for control in [sut.otherSavedKeysDisclosure, removeGoogle] {
            let rect = control.convert(control.bounds, to: host)
            XCTAssertGreaterThanOrEqual(rect.minX, -1)
            XCTAssertLessThanOrEqual(rect.maxX, host.bounds.width + 1)
        }

        // Removing the inactive key empties the disclosure and hides it completely.
        let removed = DictationTestGate<Void>()
        keys.addObserver {
            if !keys.saved.contains(.google) { removed.resume(()) }
        }
        removeGoogle.performClick(nil)
        await removed.value()
        XCTAssertEqual(sut.inactiveSavedProviders, [])
        XCTAssertTrue(sut.otherSavedKeysSection.isHidden)
        XCTAssertFalse(sut.otherSavedKeysDisclosure.isAccessibilityExpanded())
        XCTAssertFalse(sut.controls.contains { $0 === sut.otherSavedKeysDisclosure })

        // Switching to Claude Code surfaces the still-saved Anthropic key inside the collapsed disclosure.
        sut.summaryTool.selectItem(withTitle: SummaryTool.claude.title)
        fire(sut.summaryTool)
        XCTAssertEqual(sut.inactiveSavedProviders, [.anthropic])
        XCTAssertFalse(sut.otherSavedKeysSection.isHidden)
        XCTAssertFalse(sut.otherSavedKeysDisclosure.isAccessibilityExpanded())
    }

    func testSearchAvailabilityMatchesVisibleSectionsAndRevealsHiddenTargets() async throws {
        let (defaults, suite) = try makeDefaults("search")
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        settings.summaryTool = .claudeAPI
        settings.dictationPolishTool = .claudeAPI
        let keys = APIKeys(store: InMemoryAPIKeyStore([.google: "AIza-gem"]), check: { _, _ in })
        await keys.load()
        let sut = AISettingsView(settings: settings, apiKeys: keys, shellPaths: .inert, ollamaModels: .inert, openURL: { _ in })

        func destination(_ title: String) throws -> SettingsSearchDestination {
            try XCTUnwrap(sut.searchDestinations.first { $0.item.title == title }, "Missing destination \(title)")
        }

        XCTAssertTrue(try destination("Summary tool").isAvailable())
        XCTAssertTrue(try destination("Summary model").isAvailable())
        XCTAssertTrue(try destination("Polish model").isAvailable())
        XCTAssertTrue(try destination("Claude API").isAvailable())
        XCTAssertTrue(try destination("Gemini API").isAvailable(), "inactive saved key stays searchable")
        XCTAssertFalse(try destination("Claude Code").isAvailable())
        XCTAssertFalse(try destination("Antigravity").isAvailable())

        // Revealing Gemini API expands the collapsed Other saved API keys disclosure without writing prefs.
        let before = defaults.persistentDomain(forName: suite)! as NSDictionary
        let geminiTarget = try destination("Gemini API").target()
        geminiTarget.reveal?()
        XCTAssertTrue(sut.otherSavedKeysDisclosure.isAccessibilityExpanded())
        XCTAssertTrue(geminiTarget.control === sut.otherSavedKeyRemoveButtons[.google])
        XCTAssertEqual(defaults.persistentDomain(forName: suite)! as NSDictionary, before)

        // Removing the Google key makes Gemini API unavailable in search while Claude API is active.
        try await keys.remove(for: .google)
        XCTAssertFalse(try destination("Gemini API").isAvailable())

        // Revealing Polish tool expands the Dictation section without writing any preference.
        let polishTarget = try destination("Polish tool").target()
        polishTarget.reveal?()
        XCTAssertTrue(sut.showsSeparateDictation)
        XCTAssertEqual(defaults.persistentDomain(forName: suite)! as NSDictionary, before)

        // Switching to unified Claude Code hides model and API destinations and exposes Claude Code CLI.
        sut.summaryTool.selectItem(withTitle: SummaryTool.claude.title)
        fire(sut.summaryTool)
        sut.useDifferentDictationTool.state = .off
        fire(sut.useDifferentDictationTool)
        XCTAssertFalse(try destination("Summary model").isAvailable())
        XCTAssertFalse(try destination("Polish model").isAvailable())
        XCTAssertFalse(try destination("Claude API").isAvailable())
        XCTAssertFalse(try destination("Gemini API").isAvailable())
        XCTAssertTrue(try destination("Claude Code").isAvailable())
        XCTAssertFalse(try destination("Antigravity").isAvailable())
    }
}
