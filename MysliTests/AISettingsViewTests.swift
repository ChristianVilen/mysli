import XCTest
@testable import Mysli

@MainActor
final class AISettingsViewTests: XCTestCase {
    func testWithoutAStoredChoiceThePolishPickerFollowsTheAnthropicKeyAndWritesNothing() async throws {
        let suite = "AISettingsViewTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in })
        let sut = AISettingsView(settings: Settings(defaults: defaults), apiKeys: keys, shellPaths: .inert,
                                 openURL: { _ in })
        XCTAssertEqual(sut.dictationPolishTool.titleOfSelectedItem, DictationPolishTool.claudeCode.title)

        _ = await keys.save("sk-test", for: .anthropic)
        XCTAssertEqual(sut.dictationPolishTool.titleOfSelectedItem, DictationPolishTool.claudeAPI.title)
        XCTAssertTrue(sut.controls.contains { $0 === sut.dictationModel })

        try await keys.remove(for: .anthropic)
        XCTAssertEqual(sut.dictationPolishTool.titleOfSelectedItem, DictationPolishTool.claudeCode.title)
        XCTAssertNil(defaults.object(forKey: "dictationPolishTool"))
    }

    func testAppleOnDeviceIsOfferedOnlyWhenAvailableAndStoredUnavailableShowsWarningWithoutWriting() throws {
        let suite = "AISettingsViewTests.onDevice"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        let keys = APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in })

        var available = false
        let sut = AISettingsView(settings: settings, apiKeys: keys, shellPaths: .inert,
                                 onDeviceAvailable: { available }, openURL: { _ in })
        XCTAssertFalse(sut.dictationPolishTool.itemTitles.contains(DictationPolishTool.appleOnDevice.title))

        available = true
        sut.refresh()
        XCTAssertTrue(sut.dictationPolishTool.itemTitles.contains(DictationPolishTool.appleOnDevice.title))
        sut.dictationPolishTool.selectItem(withTitle: DictationPolishTool.appleOnDevice.title)
        _ = sut.dictationPolishTool.sendAction(sut.dictationPolishTool.action, to: sut.dictationPolishTool.target)
        XCTAssertEqual(settings.dictationPolishTool, .appleOnDevice)
        XCTAssertFalse(sut.controls.contains { $0 === sut.dictationModel })
        XCTAssertNil(MissingToolNote.dictation(for: .appleOnDevice, hasKey: { _ in false },
                                               keyRejected: { _ in false }, shellPaths: .inert,
                                               onDeviceAvailable: true))

        available = false
        sut.refresh()
        XCTAssertEqual(settings.dictationPolishTool, .appleOnDevice, "Refresh never overwrites a stored choice.")
        XCTAssertEqual(sut.dictationPolishTool.titleOfSelectedItem, DictationPolishTool.appleOnDevice.title)
        XCTAssertEqual(sut.dictationPolishTool.selectedItem?.isEnabled, false)
        let note = try XCTUnwrap(MissingToolNote.dictation(for: .appleOnDevice, hasKey: { _ in false },
                                                           keyRejected: { _ in false }, shellPaths: .inert,
                                                           onDeviceAvailable: false))
        XCTAssertTrue(note.contains(DictationPolishTool.appleOnDevice.title))

        sut.dictationPolishTool.selectItem(withTitle: DictationPolishTool.localOnly.title)
        _ = sut.dictationPolishTool.sendAction(sut.dictationPolishTool.action, to: sut.dictationPolishTool.target)
        XCTAssertEqual(settings.dictationPolishTool, .localOnly)
        XCTAssertFalse(sut.dictationPolishTool.itemTitles.contains(DictationPolishTool.appleOnDevice.title))
    }
}
