import XCTest
@testable import Mysli

@MainActor
final class DictationMenuSectionTests: XCTestCase {
    private static let suite = "DictationMenuSectionTests"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: Self.suite)!
        defaults.removePersistentDomain(forName: Self.suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: Self.suite)
        super.tearDown()
    }

    func testMicrophoneSubmenuSavesTheChoiceMovesTheCheckmarkAndKeepsAnUnpluggedChoice() throws {
        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        let microphones = DictationTestMicrophones()
        var changes = 0
        let section = DictationMenuSection(controller: DictationFixture().controller, settings: settings,
                                           microphones: microphones, keyState: { _ in .missing },
                                           onMicrophoneChanged: { changes += 1 })
        section.buildMenuSection(into: NSMenu())
        XCTAssertEqual(microphones.reads, 0, "the list is read when the menu opens")
        let submenu = try XCTUnwrap(section.microphone.submenu)
        func checked() -> [String?] {
            submenu.items.filter { $0.state == .on }.map { DictationMicrophoneOption(menuItem: $0)?.device?.uid }
        }
        func choose(_ uid: String?) throws {
            let index = try XCTUnwrap(submenu.items.firstIndex {
                DictationMicrophoneOption(menuItem: $0).map { $0.device?.uid == uid } ?? false
            })
            submenu.performActionForItem(at: index)
        }

        section.menuWillOpen()
        XCTAssertEqual(checked(), [nil])
        try choose("desk")
        XCTAssertEqual(settings.dictationMicrophone, DictationTestMicrophones.desk)
        section.menuWillOpen()
        XCTAssertEqual(checked(), ["desk"])

        microphones.devices.all = [DictationTestMicrophones.builtIn]
        let saved = defaults.persistentDomain(forName: Self.suite) as NSDictionary?
        section.menuWillOpen()
        XCTAssertEqual(defaults.persistentDomain(forName: Self.suite) as NSDictionary?, saved)
        let unplugged = try XCTUnwrap(submenu.items.first { $0.state == .on })
        XCTAssertEqual(DictationMicrophoneOption(menuItem: unplugged)?.device, DictationTestMicrophones.desk)
        XCTAssertFalse(unplugged.isEnabled)

        try choose(nil)
        XCTAssertNil(settings.dictationMicrophone)
        XCTAssertEqual(changes, 2)
    }

    func testWarningsReflectSelectedPolishToolAndProviderKeyState() {
        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        settings.dictationPolishTool = .geminiAPI
        var states: [LLMProvider: APIKeyState] = [.google: .rejected, .anthropic: .saved]
        var onDeviceAvailable = false
        let section = DictationMenuSection(controller: DictationFixture().controller,
                                           settings: settings,
                                           microphones: DictationTestMicrophones(),
                                           keyState: { states[$0] ?? .missing },
                                           onDeviceAvailable: { onDeviceAvailable },
                                           onMicrophoneChanged: {})
        let menu = NSMenu()
        section.buildMenuSection(into: menu)
        let warnings = menu.items.filter { !$0.isSectionHeader && !$0.isSeparatorItem && $0.action == nil && $0.submenu == nil }
        XCTAssertEqual(warnings.count, 2)
        XCTAssertTrue(warnings.allSatisfy { !$0.isHidden && !$0.isEnabled })
        XCTAssertTrue(warnings[0].title.contains("Gemini API"))

        states[.google] = .saved
        section.menuWillOpen()
        XCTAssertTrue(warnings.allSatisfy(\.isHidden))

        states[.google] = .missing
        section.menuWillOpen()
        XCTAssertTrue(warnings.allSatisfy { !$0.isHidden })

        settings.dictationPolishTool = .appleOnDevice
        section.menuWillOpen()
        XCTAssertTrue(warnings.allSatisfy { !$0.isHidden })
        XCTAssertTrue(warnings[0].title.contains(DictationPolishTool.appleOnDevice.title))

        onDeviceAvailable = true
        section.menuWillOpen()
        XCTAssertTrue(warnings.allSatisfy(\.isHidden))

        settings.dictationPolishTool = .localOnly
        section.menuWillOpen()
        XCTAssertTrue(warnings.allSatisfy(\.isHidden))
    }
}
