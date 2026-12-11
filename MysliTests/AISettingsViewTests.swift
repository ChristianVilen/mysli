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
                                 place: .settings, openURL: { _ in })
        XCTAssertEqual(sut.dictationPolishTool.titleOfSelectedItem, DictationPolishTool.claudeCode.title)

        _ = await keys.save("sk-test", for: .anthropic)
        XCTAssertEqual(sut.dictationPolishTool.titleOfSelectedItem, DictationPolishTool.claudeAPI.title)
        XCTAssertTrue(sut.controls.contains { $0 === sut.dictationModel })

        try await keys.remove(for: .anthropic)
        XCTAssertEqual(sut.dictationPolishTool.titleOfSelectedItem, DictationPolishTool.claudeCode.title)
        XCTAssertNil(defaults.object(forKey: "dictationPolishTool"))
    }
}
