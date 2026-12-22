import AppKit
import XCTest

/// Small XCUITest smoke suite against the isolated `--uitesting` preview host
/// (`SettingsPreviewAppDelegate` with `Mysli.TestHost` defaults and synthetic data).
///
/// Run only when the desktop is free (UI tests drive the real mouse and keyboard):
///   just test-ui
@MainActor
final class MysliUITests: XCTestCase {
    private static let appBundleIdentifier = "io.github.christianvilen.mysli"
    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    override func tearDown() {
        app?.terminate()
        app = nil
        super.tearDown()
    }

    func testFirstWindowOpensInFrontAndReceivesKeyboardInput() {
        let app = launchPreview()
        let workspace = app.windows["Mysli"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 5), "Workspace window did not appear")

        XCTAssertTrue(waitForRunningApp(timeout: 5) { $0.activationPolicy == .regular },
                      "App must become .regular when its first ordinary window opens")
        XCTAssertTrue(waitForRunningApp(timeout: 5) { $0.isActive },
                      "App must activate in front when its first ordinary window opens")

        // Command+, routes through StatusMenu.applicationMenu() into the key workspace window.
        app.typeKey(",", modifierFlags: .command)
        let settingsSearch = app.searchFields["Search Settings"]
        XCTAssertTrue(settingsSearch.waitForExistence(timeout: 3),
                      "Command+, did not open hosted Settings in the focused window")
    }

    func testAppStaysRegularWhileWindowsAreOpenAndReturnsToAccessoryAfterLastCloses() {
        let app = launchPreview()
        let workspace = app.windows["Mysli"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 5), "Workspace window did not appear")
        XCTAssertTrue(waitForRunningApp(timeout: 5) { $0.activationPolicy == .regular })

        // Open a second ordinary window (Report a Problem) from Settings -> Help.
        app.typeKey(",", modifierFlags: .command)
        let settingsTable = app.outlines["Settings pages"].exists
            ? app.outlines["Settings pages"]
            : app.tables["Settings pages"]
        XCTAssertTrue(settingsTable.waitForExistence(timeout: 3), "Settings sidebar did not appear")

        let helpRow = settingsTable.staticTexts["Help"]
        XCTAssertTrue(helpRow.waitForExistence(timeout: 3), "Help row missing from Settings sidebar")
        helpRow.click()

        let reportButton = app.buttons["Report a bug…"]
        XCTAssertTrue(reportButton.waitForExistence(timeout: 3), "Report a bug button did not appear")
        reportButton.click()

        let reportWindow = app.windows["Report a Problem"]
        let settingsWindow = app.windows["Settings"]
        XCTAssertTrue(reportWindow.waitForExistence(timeout: 3), "Report a Problem window did not open")
        XCTAssertTrue(settingsWindow.exists, "Workspace window (showing Settings) should remain open behind Report a Problem")
        XCTAssertTrue(waitForRunningApp(timeout: 3) { $0.activationPolicy == .regular })

        // First Command+W closes only Report a Problem; app stays .regular while workspace is open.
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitUntil(timeout: 3) { !reportWindow.exists && settingsWindow.exists },
                      "Command+W must close only the front window")
        XCTAssertTrue(waitForRunningApp(timeout: 3) { $0.activationPolicy == .regular },
                      "App must stay .regular while the workspace window is still open")

        // Second Command+W closes the last ordinary window; app returns to .accessory without quitting.
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitUntil(timeout: 3) { !settingsWindow.exists },
                      "Second Command+W must close the workspace window")
        XCTAssertTrue(waitForRunningApp(timeout: 5) { !$0.isTerminated && $0.activationPolicy == .accessory },
                      "App must return to .accessory after the last ordinary window closes")
    }

    func testTabsAndFindWorkFromTheKeyboard() {
        let app = launchPreview()
        let homeWindow = app.windows["Mysli"]
        XCTAssertTrue(homeWindow.waitForExistence(timeout: 5))

        // Focus Workspace sidebar on Home, then move to Meetings via keyboard Down arrow.
        let navTable = app.outlines["Workspace navigation"].exists
            ? app.outlines["Workspace navigation"]
            : app.tables["Workspace navigation"]
        XCTAssertTrue(navTable.waitForExistence(timeout: 3), "Workspace navigation sidebar missing")
        let homeRow = navTable.staticTexts["Home"]
        XCTAssertTrue(homeRow.waitForExistence(timeout: 3), "Home tab row missing")
        homeRow.click()
        app.typeKey(.downArrow, modifierFlags: [])

        let meetingsFilter = app.searchFields["Search meetings"]
        XCTAssertTrue(meetingsFilter.waitForExistence(timeout: 3), "Down arrow did not switch to Meetings tab")
        let meetingsWindow = app.windows.matching(NSPredicate(format: "title BEGINSWITH 'Morning Standup'")).firstMatch
        XCTAssertTrue(meetingsWindow.waitForExistence(timeout: 3), "Meetings window title did not update to selected meeting")
        let summaryText = app.textViews["Summary"]
        XCTAssertTrue(summaryText.waitForExistence(timeout: 3), "Meeting summary view did not load")
        XCTAssertTrue(waitUntil(timeout: 3) { ((summaryText.value as? String)?.isEmpty == false) },
                      "Synthetic meeting summary did not finish loading")

        // Command+F in Meetings opens the native NSTextFinder bar above the focused pane.
        summaryText.click()
        app.typeKey("f", modifierFlags: .command)
        let findDone = meetingsWindow.buttons["Done"]
        XCTAssertTrue(findDone.waitForExistence(timeout: 3), "Command+F did not open the native find bar in Meetings")
        app.typeText("rollout")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntil(timeout: 3) { !findDone.exists }, "Escape did not dismiss the Meetings find bar")
        XCTAssertTrue(meetingsWindow.exists, "Escape in find bar must not close the workspace window")

        // Command+, -> Settings, Command+F -> focuses Search Settings and filters by typed text.
        app.typeKey(",", modifierFlags: .command)
        let settingsWindow = app.windows["Settings"]
        XCTAssertTrue(settingsWindow.waitForExistence(timeout: 3))
        let settingsSearch = app.searchFields["Search Settings"]
        XCTAssertTrue(settingsSearch.waitForExistence(timeout: 3))
        app.typeKey("f", modifierFlags: .command)
        app.typeText("Keep Awake")
        XCTAssertTrue(waitUntil(timeout: 3) { (settingsSearch.value as? String)?.contains("Keep Awake") == true },
                      "Command+F did not route keyboard input into Search Settings")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntil(timeout: 3) { ((settingsSearch.value as? String)?.isEmpty ?? true) },
                      "Escape did not clear Search Settings")
        XCTAssertTrue(settingsWindow.exists, "Escape in Settings search must not close the workspace window")
    }

    func testEscapeClosesSheetWhileCommandWClosesWindow() {
        let app = launchPreview()
        let workspace = app.windows["Mysli"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 5))

        let prepButton = app.buttons["Prep for Weekly Product Sync"]
        XCTAssertTrue(prepButton.waitForExistence(timeout: 3), "Upcoming meeting Prep button missing on Home")
        prepButton.click()

        let prepSheet = workspace.sheets.firstMatch
        XCTAssertTrue(prepSheet.waitForExistence(timeout: 3), "Meeting Prep sheet did not open")

        // Escape dismisses the sheet without closing the parent workspace window.
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntil(timeout: 3) { !prepSheet.exists }, "Escape did not close the Meeting Prep sheet")
        XCTAssertTrue(workspace.exists, "Closing a sheet with Escape must leave the workspace window open")

        // Command+W closes the workspace window once no sheet is open.
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitUntil(timeout: 3) { !workspace.exists },
                      "Command+W did not close the workspace window")
    }

    func testAccessibilityAuditPassesOnWorkspaceTabs() throws {
        let app = launchPreview()
        let workspace = app.windows["Mysli"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 5))

        // Focus the sidebar before auditing Home: macOS's accessibility audit reports a
        // Parent/Child mismatch on any active AppKit field editor (reproduced identically
        // on the standard NSSearchField in Settings when focused).
        let navTable = app.outlines["Workspace navigation"].exists
            ? app.outlines["Workspace navigation"]
            : app.tables["Workspace navigation"]
        XCTAssertTrue(navTable.waitForExistence(timeout: 3))
        let homeRow = navTable.staticTexts["Home"]
        XCTAssertTrue(homeRow.waitForExistence(timeout: 3))
        homeRow.click()

        let auditTypes: XCUIAccessibilityAuditType = [.parentChild, .action]
        var findings: [String] = []
        findings.append(contentsOf: try collectAccessibilityIssues(on: app, tab: "Home", types: auditTypes))

        // Switch to Meetings via sidebar and audit.
        let meetingsRow = navTable.staticTexts["Meetings"]
        XCTAssertTrue(meetingsRow.waitForExistence(timeout: 3))
        meetingsRow.click()
        XCTAssertTrue(app.searchFields["Search meetings"].waitForExistence(timeout: 3))
        findings.append(contentsOf: try collectAccessibilityIssues(on: app, tab: "Meetings", types: auditTypes))

        // Switch to Settings via Command+, and audit.
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.searchFields["Search Settings"].waitForExistence(timeout: 3))
        findings.append(contentsOf: try collectAccessibilityIssues(on: app, tab: "Settings", types: auditTypes))

        XCTAssertTrue(findings.isEmpty, "Accessibility audit findings:\n" + findings.joined(separator: "\n"))
    }

    private func collectAccessibilityIssues(
        on app: XCUIApplication,
        tab: String,
        types: XCUIAccessibilityAuditType
    ) throws -> [String] {
        var tabFindings: [String] = []
        try app.performAccessibilityAudit(for: types) { issue in
            let elementSummary: String
            if let element = issue.element {
                elementSummary = "type=\(element.elementType.rawValue) label='\(element.label)' title='\(element.title)' id='\(element.identifier)' frame=\(element.frame)"
            } else {
                elementSummary = "<nil>"
            }
            tabFindings.append("[\(tab)] \(issue.compactDescription): \(issue.detailedDescription) | \(elementSummary)")
            return true
        }
        return tabFindings
    }

    // MARK: - Helpers

    private func launchPreview(extraArguments: [String] = []) -> XCUIApplication {
        let application = XCUIApplication()
        application.launchArguments = ["--uitesting"] + extraArguments
        application.launch()
        app = application
        return application
    }

    private var expectedAppURL: URL {
        // Runner bundle lives at .../Build/Products/<Config>/MysliUITests-Runner.app/Contents/PlugIns/MysliUITests.xctest
        Bundle(for: Self.self).bundleURL
            .deletingLastPathComponent() // PlugIns
            .deletingLastPathComponent() // Contents
            .deletingLastPathComponent() // MysliUITests-Runner.app
            .deletingLastPathComponent() // Debug/
            .appendingPathComponent("Mysli.app")
            .standardizedFileURL
    }

    private func runningTargetApp() -> NSRunningApplication? {
        let matches = NSRunningApplication.runningApplications(withBundleIdentifier: Self.appBundleIdentifier)
        return matches.first(where: { $0.bundleURL?.standardizedFileURL == expectedAppURL })
    }

    private func waitForRunningApp(timeout: TimeInterval,
                                   matching predicate: (NSRunningApplication) -> Bool) -> Bool {
        waitUntil(timeout: timeout) {
            guard let running = self.runningTargetApp() else { return false }
            return predicate(running)
        }
    }

    private func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }
}
