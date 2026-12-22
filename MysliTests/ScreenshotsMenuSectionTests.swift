import XCTest
@testable import Mysli

@MainActor
final class ScreenshotsMenuSectionTests: XCTestCase {
    private static let suite = "ScreenshotsMenuSectionTests"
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

    func testBuildingAndOpeningNeverWritesDefaultsAndChecksDefaultDuration() throws {
        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        let section = ScreenshotsMenuSection(settings: settings, onDurationChanged: {})
        let menu = NSMenu()
        section.buildMenuSection(into: menu)
        section.menuWillOpen()
        section.menuTick()

        XCTAssertNil(defaults.object(forKey: "thumbnailDuration"))
        let submenu = try XCTUnwrap(section.thumbnailDuration.submenu)
        XCTAssertEqual(submenu.items.map(\.title), ["3 seconds", "5 seconds", "15 seconds", "Forever"])
        XCTAssertEqual(submenu.items.filter { $0.state == .on }.map(\.title), ["5 seconds"])
    }

    func testSelectingDurationSavesNotifiesAndSyncsWithExternalSettingsChanges() throws {
        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        var changes = 0
        let section = ScreenshotsMenuSection(settings: settings, onDurationChanged: { changes += 1 })
        section.buildMenuSection(into: NSMenu())
        let submenu = try XCTUnwrap(section.thumbnailDuration.submenu)

        for (title, expected) in [("3 seconds", 3.0), ("15 seconds", 15.0), ("Forever", 0.0)] {
            try click(try XCTUnwrap(submenu.items.first { $0.title == title }))
            XCTAssertEqual(settings.thumbnailDuration, expected)
            XCTAssertEqual(defaults.object(forKey: "thumbnailDuration") as? Double, expected)
            section.menuWillOpen()
            XCTAssertEqual(submenu.items.filter { $0.state == .on }.map(\.title), [title])
        }
        XCTAssertEqual(changes, 3)

        settings.thumbnailDuration = 5.0
        section.menuWillOpen()
        XCTAssertEqual(submenu.items.filter { $0.state == .on }.map(\.title), ["5 seconds"])
    }

    func testCustomSavedDurationIsShownAndCheckedWithoutOverwritingDefaults() throws {
        defaults.set(7.5, forKey: "thumbnailDuration")
        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        let section = ScreenshotsMenuSection(settings: settings, onDurationChanged: {})
        section.buildMenuSection(into: NSMenu())
        let saved = defaults.persistentDomain(forName: Self.suite) as NSDictionary?

        section.menuWillOpen()
        XCTAssertEqual(defaults.persistentDomain(forName: Self.suite) as NSDictionary?, saved)
        let submenu = try XCTUnwrap(section.thumbnailDuration.submenu)
        XCTAssertEqual(submenu.items.filter { $0.state == .on }.map(\.title), ["Custom (\(Duration.seconds(7.5).inWords()))"])

        try click(try XCTUnwrap(submenu.items.first { $0.title == "5 seconds" }))
        XCTAssertEqual(settings.thumbnailDuration, 5.0)
        section.menuWillOpen()
        XCTAssertEqual(submenu.items.map(\.title), ["3 seconds", "5 seconds", "15 seconds", "Forever"])
        XCTAssertEqual(submenu.items.filter { $0.state == .on }.map(\.title), ["5 seconds"])
    }

    func testScreenshotsSectionShowsOnlyWhileScreenshotsToolIsEnabled() throws {
        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        let screenshots = ScreenshotsMenuSection(settings: settings, onDurationChanged: {})
        let statusMenu = StatusMenu(sections: [
            EnabledMenuSection(screenshots, isEnabled: { settings.screenshotShortcutsEnabled })
        ])

        statusMenu.menuWillOpen(statusMenu.menu)
        XCTAssertNil(statusMenu.menu.item(withTitle: "Show thumbnail for"), "off by default on a new install")
        statusMenu.menuDidClose(statusMenu.menu)

        settings.screenshotShortcutsEnabled = true
        settings.thumbnailDuration = 15
        statusMenu.menuWillOpen(statusMenu.menu)
        let item = try XCTUnwrap(statusMenu.menu.item(withTitle: "Show thumbnail for"))
        let submenu = try XCTUnwrap(item.submenu)
        XCTAssertEqual(submenu.items.filter { $0.state == .on }.map(\.title), ["15 seconds"])
        statusMenu.menuDidClose(statusMenu.menu)

        settings.screenshotShortcutsEnabled = false
        statusMenu.menuWillOpen(statusMenu.menu)
        XCTAssertNil(statusMenu.menu.item(withTitle: "Show thumbnail for"))
        statusMenu.menuDidClose(statusMenu.menu)
    }

    private func click(_ item: NSMenuItem) throws {
        let action = try XCTUnwrap(item.action)
        XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
    }
}
