import XCTest
@testable import Mysli

@MainActor
final class AppLaunchModeTests: XCTestCase {
    func testXCTestProcessHasAPassiveHostThatRefusesToQuit() {
        XCTAssertFalse(NSApp.delegate is AppDelegate, "XCTest must not construct the production AppDelegate")
        XCTAssertEqual(NSApp.delegate?.applicationShouldTerminate?(NSApp), .terminateCancel,
                       "a quit meant for the installed Mysli must not end the test run")
    }

    func testLaunchModeChoosesProductionTestsAndPreviewWithTestsTakingPriority() {
        XCTAssertEqual(AppLaunchMode(environment: [:], arguments: ["Mysli"]), .production)
        XCTAssertEqual(AppLaunchMode(environment: [:], arguments: ["Mysli", "--uitesting"]), .settingsPreview)
        XCTAssertEqual(AppLaunchMode(environment: ["XCTestConfigurationFilePath": "tests"], arguments: ["Mysli"]), .xctest)
        XCTAssertEqual(AppLaunchMode(environment: ["XCTestConfigurationFilePath": "tests"],
                                     arguments: ["Mysli", "--uitesting"]), .xctest)
        #if DEBUG
        XCTAssertEqual(AppLaunchMode(environment: ["XCODE_RUNNING_FOR_PREVIEWS": "1"], arguments: ["Mysli"]), .xcodePreview)
        #endif
        XCTAssertEqual(AppLaunchMode(environment: ["XCTestConfigurationFilePath": "tests", "XCODE_RUNNING_FOR_PREVIEWS": "1"],
                                     arguments: ["Mysli"]), .xctest)
    }

    func testPreviewOpensItsSettingsWindowAndWritesOnlyIsolatedPreferencesWithInertLogin() throws {
        let suite = "AppLaunchModeTests.Preview"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        var presented: [NSWindow] = []
        let host = SettingsPreviewAppDelegate(defaults: defaults, present: { presented.append($0) },
            activation: .fake())
        defer {
            host.workspaceWindow.close()
            host.settingsWindow.close()
        }
        let menuItem = try XCTUnwrap(host.statusMenu.menu.item(withTitle: "Settings…"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(menuItem.action), to: menuItem.target, from: menuItem))
        XCTAssertEqual(presented.count, 1)
        XCTAssertTrue(presented.first === host.workspaceWindow.window)
        XCTAssertEqual(host.workspaceWindow.selectedTab, .settings)
        let popup = host.settingsWindow.aiPage.summaryTool
        popup.selectItem(withTitle: SummaryTool.claude.title)
        _ = popup.sendAction(popup.action, to: popup.target)
        XCTAssertEqual(defaults.string(forKey: "summaryTool"), "claude")
        host.settingsWindow.launchAtLogin.performClick(nil)
        XCTAssertEqual(host.settingsWindow.launchAtLogin.state, .off)
    }
}
