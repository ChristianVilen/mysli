import AppKit
import XCTest

/// Tests of the real app in `/Applications`, with the production `AppDelegate` and real macOS permissions.
///
/// They paste, move windows, and delete the preferences of Mysli, so they run only in the test VM:
///   just test-app
@MainActor
final class RealAppTests: XCTestCase {
    private struct CannotRun: LocalizedError {
        let errorDescription: String?
    }

    private static let mysliIdentifier = "io.github.christianvilen.mysli"
    private static let textEditIdentifier = "com.apple.TextEdit"
    private static let calculatorIdentifier = "com.apple.calculator"

    /// The preferences of the VM snapshot: setup is finished and all tools are on.
    private static let approvedPreferences = UserDefaults.standard.persistentDomain(forName: mysliIdentifier) ?? [:]

    private static let mysliURL = URL(fileURLWithPath: "/Applications/Mysli.app")

    private let mysli = XCUIApplication(url: mysliURL)
    private let textEdit = XCUIApplication(bundleIdentifier: textEditIdentifier)

    /// The check stays first, and it throws, because a skipped test looks like a pass.
    /// The cleanup is a teardown block, because `tearDown` also runs after a failed check.
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        try Self.checkThatThisIsTheTestVM()

        guard Self.approvedPreferences["onboardingFinished"] as? Bool == true else {
            throw CannotRun(errorDescription: "The setup of Mysli is not finished in this VM. Start the VM from its snapshot.")
        }
        addTeardownBlock { @MainActor in
            self.quitApps()
            UserDefaults.standard.setPersistentDomain(Self.approvedPreferences, forName: Self.mysliIdentifier)
        }
        quitApps()
    }

    private static func checkThatThisIsTheTestVM() throws {
        var isVM: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.hv_vmm_present", &isVM, &size, nil, 0) == 0, isVM == 1,
              ProcessInfo.processInfo.environment["MYSLI_REAL_APP_TESTS"] == "1" else {
            throw CannotRun(errorDescription: "These tests change the Mac, so they run only in the test VM: just test-app")
        }
    }

    func testFirstStartOpensSetupAndDownloadsNothing() throws {
        UserDefaults.standard.removePersistentDomain(forName: Self.mysliIdentifier)
        let models = try moveSpeechModelsAway()
        mysli.launch()
        XCTAssertTrue(waitForElement(mysli.windows.staticTexts["Welcome to Mysli"], timeout: 5), "The setup window did not open")
        XCTAssertTrue(waitForElement(mysli.statusItems.firstMatch, timeout: 2), "The status item is missing")
        // When dictation did not wait for the choice, the first files of the model came 1 to 4 s after the launch.
        // This waits two times as long.
        XCTAssertFalse(waitUntil(timeout: 8) { hasFiles(models) }, "Mysli downloads a speech model before the user chose the tools")
    }

    func testClipboardHistoryPastesAnOlderText() {
        mysli.launch()
        let document = openTextEditDocument()
        let history = mysli.textFields["Filter clipboard history"]
        let rows = mysli.tables.staticTexts

        copyInTextEdit("The older text")
        // Mysli reads the clipboard two times a second, so a fast second copy could hide the first one.
        pressMysliKey("c", [.command, .shift])
        XCTAssertTrue(waitForElement(rows["The older text"], timeout: 3), "The older text is not in the history")
        pressMysliKey("c", [.command, .shift])
        XCTAssertTrue(waitUntil(timeout: 3) { !history.exists }, "The second press of the shortcut did not close the history")

        copyInTextEdit("The newer text")
        pressMysliKey("c", [.command, .shift])
        XCTAssertTrue(waitForElement(rows["The newer text"], timeout: 3), "The newer text is not in the history")
        XCTAssertTrue(isInFront(Self.textEditIdentifier), "TextEdit is not in front while the history is open")

        pressMysliKey(XCUIKeyboardKey.downArrow.rawValue)
        pressMysliKey(XCUIKeyboardKey.return.rawValue)
        XCTAssertTrue(waitUntil(timeout: 3) { document.value as? String == "The older text" },
                      "The document does not show the older text")
        XCTAssertTrue(isInFront(Self.textEditIdentifier), "TextEdit is not in front after the paste")
    }

    func testFullScreenShortcutTakesAPictureOfTheScreen() throws {
        mysli.launch()
        openTextEditDocument()
        let oldFiles = try screenshotFiles()
        let oldClipboard = NSPasteboard.general.changeCount
        let screen = try XCTUnwrap(NSScreen.main)
        let expected = try smallCopy(of: XCUIScreen.main.screenshot().pngRepresentation)

        pressMysliKey("3", [.command, .shift])
        XCTAssertTrue(waitForElement(mysli.dialogs.buttons["Delete"], timeout: 5), "The thumbnail did not show")
        XCTAssertGreaterThan(NSPasteboard.general.changeCount, oldClipboard, "The clipboard did not change")

        let png = try XCTUnwrap(NSPasteboard.general.data(forType: .png), "The clipboard has no picture")
        let newFiles = try screenshotFiles().subtracting(oldFiles)
        XCTAssertEqual(newFiles.count, 1, "The Screenshots folder does not have one new file")
        XCTAssertEqual(try newFiles.first.map { try Data(contentsOf: $0) }, png, "The file is not the picture on the clipboard")

        let picture = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(CGFloat(picture.pixelsWide), screen.frame.width * screen.backingScaleFactor)
        XCTAssertEqual(CGFloat(picture.pixelsHigh), screen.frame.height * screen.backingScaleFactor)

        let actual = try smallCopy(of: png)
        XCTAssertGreaterThan(Int(actual.max() ?? 0) - Int(actual.min() ?? 0), 100, "The picture has only one colour")
        let difference = zip(actual, expected).map { abs(Double($0) - Double($1)) }.reduce(0, +) / Double(actual.count)
        // Measured: 1.5 for a correct picture, and 24 for a picture without the TextEdit window.
        XCTAssertLessThan(difference, 10, "The picture does not show the screen")
    }

    func testTilingShortcutsMoveTheFrontWindowToAHalf() throws {
        mysli.launch()
        openTextEditDocument()
        let window = textEdit.windows.firstMatch
        let screen = try XCTUnwrap(NSScreen.main)
        // XCUITest measures from the top of the screen and AppKit from the bottom.
        let area = CGRect(x: screen.visibleFrame.minX, y: screen.frame.maxY - screen.visibleFrame.maxY,
                          width: screen.visibleFrame.width, height: screen.visibleFrame.height)
        let left = CGRect(x: area.minX, y: area.minY, width: floor(area.width / 2), height: area.height)
        let right = CGRect(x: left.maxX, y: area.minY, width: area.maxX - left.maxX, height: area.height)

        // Right first, so that the window never starts in the left half.
        for (key, half) in [(XCUIKeyboardKey.rightArrow, right), (.leftArrow, left)] {
            XCTAssertFalse(isAt(half, window), "The window is already in the half")
            // A real keyboard sends Fn with an arrow key, and macOS finds no shortcut without it.
            pressMysliKey(key.rawValue, [.control, .option, .function])
            XCTAssertTrue(waitUntil(timeout: 3) { isAt(half, window) }, "The window is at \(window.frame) and not at \(half)")
        }
    }

    func testLauncherStartsAnApp() {
        let calculator = XCUIApplication(bundleIdentifier: Self.calculatorIdentifier)
        quit(Self.calculatorIdentifier)
        addTeardownBlock { @MainActor in self.quit(Self.calculatorIdentifier) }
        mysli.launch()
        openTextEditDocument()

        pressMysliKey(" ", .command)
        XCTAssertTrue(waitForElement(mysli.textFields["Search Launcher"], timeout: 3), "The Launcher did not open")
        whileMysliTakesTheInput { textEdit.typeText("Calculator") }
        let result = mysli.tables["Launcher results"].staticTexts
            .matching(NSPredicate(format: "value BEGINSWITH 'Calculator, Application'")).firstMatch
        XCTAssertTrue(waitForElement(result, timeout: 5), "The Launcher did not find Calculator")
        XCTAssertFalse(isRunning(Self.calculatorIdentifier), "Calculator was open before Return")

        pressMysliKey(XCUIKeyboardKey.return.rawValue)
        XCTAssertTrue(waitForElement(calculator.windows.firstMatch, timeout: 5), "Calculator did not start")
        XCTAssertTrue(isInFront(Self.calculatorIdentifier), "Calculator is not in front")
    }

    func testChangedSettingIsKeptAfterARestart() {
        mysli.launch()
        let setting = openKeepScreenOnSetting()
        let before = setting.value as? Int
        XCTAssertNotNil(before, "The switch has no value")
        setting.click()
        XCTAssertTrue(waitUntil(timeout: 3) { setting.value as? Int != before }, "The click did not change the switch")
        let changed = setting.value as? Int

        whileMysliTakesTheInput { mysli.typeKey("q", modifierFlags: .command) }
        XCTAssertTrue(waitUntil(timeout: 5) { !isRunning(Self.mysliIdentifier) }, "Mysli did not quit")
        mysli.launch()
        XCTAssertEqual(openKeepScreenOnSetting().value as? Int, changed, "Mysli forgot the change")
    }

    func testClickOnTheStatusItemOpensTheMenu() {
        mysli.launch()
        openTextEditDocument()
        let menuItem = mysli.menuItems["Open Mysli"]
        XCTAssertFalse(menuItem.exists && menuItem.isHittable, "The menu is open before the click")

        clickStatusItem()
        XCTAssertTrue(waitUntil(timeout: 3) { menuItem.exists && menuItem.isHittable }, "The click opened no menu")
    }

    // MARK: - Helpers

    private func quitApps() {
        quit(Self.mysliIdentifier)
        quit(Self.textEditIdentifier)
    }

    /// A forced quit saves nothing and asks nothing. `XCUIApplication.terminate()` does the same, but takes 1 s more.
    private func quit(_ identifier: String) {
        NSRunningApplication.runningApplications(withBundleIdentifier: identifier).forEach { $0.forceTerminate() }
        XCTAssertTrue(waitUntil(timeout: 5) { !isRunning(identifier) }, "\(identifier) did not quit")
    }

    /// Returns the folder of the models, which is then missing. The other tests need the models, so they come back after the test.
    private func moveSpeechModelsAway() throws -> URL {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Mysli/whisper-models")
        XCTAssertTrue(hasFiles(folder), "The VM has no speech model. Make its snapshot again")
        let saved = folder.appendingPathExtension("saved")
        try FileManager.default.moveItem(at: folder, to: saved)
        addTeardownBlock { @MainActor in
            self.quit(Self.mysliIdentifier)
            if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
            try FileManager.default.moveItem(at: saved, to: folder)
        }
        return folder
    }

    private func hasFiles(_ folder: URL) -> Bool {
        let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
        return items?.contains { (try? ($0 as? URL)?.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true } ?? false
    }

    private func isRunning(_ identifier: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty
    }

    private func isInFront(_ identifier: String) -> Bool {
        waitUntil(timeout: 2) { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == identifier }
    }

    /// The arguments replace the preferences of TextEdit for one run: plain text, a new document, and no old windows.
    @discardableResult
    private func openTextEditDocument() -> XCUIElement {
        textEdit.launchArguments = ["-RichText", "NO", "-NSShowAppCentricOpenPanelInsteadOfUntitledFile", "NO",
                                    "-ApplePersistenceIgnoreState", "YES"]
        textEdit.launch()
        let document = textEdit.textViews.firstMatch
        XCTAssertTrue(waitForElement(document, timeout: 5), "TextEdit did not open a document")
        return document
    }

    private func copyInTextEdit(_ text: String) {
        textEdit.typeKey("a", modifierFlags: .command)
        textEdit.typeText(text)
        textEdit.typeKey("a", modifierFlags: .command)
        textEdit.typeKey("c", modifierFlags: .command)
        XCTAssertTrue(waitUntil(timeout: 3) { NSPasteboard.general.string(forType: .string) == text },
                      "TextEdit did not copy the text")
    }

    /// Presses a key in TextEdit, as a user does, for a shortcut or an open panel of Mysli.
    /// A key press on an element of Mysli can make Mysli the front app, which hides real focus problems.
    private func pressMysliKey(_ key: String, _ modifiers: XCUIElement.KeyModifierFlags = []) {
        whileMysliTakesTheInput { textEdit.typeKey(key, modifierFlags: modifiers) }
    }

    /// TextEdit never confirms a key or a click that Mysli takes, and XCTest waits 5 s for each press and each release.
    /// Only a private property of XCTest changes that time. If an Xcode update removes it, shortcuts are slow,
    /// and typing a word in the Launcher can fail.
    private func whileMysliTakesTheInput(_ sendInput: () -> Void) {
        let interval = "implicitEventConfirmationIntervalForCurrentContext"
        let sharedSession = "sharedSession"
        guard let type = NSClassFromString("XCTRunnerDaemonSession") as? NSObject.Type,
              type.responds(to: NSSelectorFromString(sharedSession)),
              let session = type.value(forKey: sharedSession) as? NSObject,
              session.responds(to: NSSelectorFromString(interval)) else { return sendInput() }
        let normal = session.value(forKey: interval)
        session.setValue(0.1, forKey: interval)
        defer { session.setValue(normal, forKey: interval) }
        sendInput()
    }

    /// Clicks through TextEdit, as a user does while another app is in front. `statusItems.firstMatch.click()` first makes
    /// Mysli the active app, also without a window. The press then takes that away again, and when Mysli hears of it only
    /// after the menu opened, macOS closes the menu at once. That happened in 3 of 40 clicks.
    private func clickStatusItem() {
        let item = mysli.statusItems.firstMatch
        XCTAssertTrue(waitForElement(item, timeout: 3), "The status item is missing")
        let window = textEdit.windows.firstMatch
        let offset = CGVector(dx: item.frame.midX - window.frame.minX, dy: item.frame.midY - window.frame.minY)
        whileMysliTakesTheInput { window.coordinate(withNormalizedOffset: .zero).withOffset(offset).click() }
    }

    /// Opens Mysli again while it runs, as from Finder, which shows its window. The status menu also opens Settings,
    /// but a click on the status item needs TextEdit in front. See `clickStatusItem()`.
    private func openKeepScreenOnSetting() -> XCUIElement {
        NSWorkspace.shared.openApplication(at: Self.mysliURL, configuration: NSWorkspace.OpenConfiguration())
        XCTAssertTrue(waitForElement(mysli.windows["Mysli"], timeout: 5), "The Mysli window did not open")
        mysli.typeKey(",", modifierFlags: .command)
        let window = mysli.windows["Settings"]
        XCTAssertTrue(waitForElement(window, timeout: 5), "The Settings window did not open")
        window.staticTexts["Keep Awake"].firstMatch.click()
        let setting = window.switches["Keep screen on"]
        XCTAssertTrue(waitForElement(setting, timeout: 3), "The Keep Awake page did not open")
        return setting
    }

    /// The same 2 points as `TilingLayoutEngine`: macOS does not place a window more exactly.
    private func isAt(_ target: CGRect, _ window: XCUIElement) -> Bool {
        let frame = window.frame
        return abs(frame.minX - target.minX) <= 2 && abs(frame.minY - target.minY) <= 2
            && abs(frame.width - target.width) <= 2 && abs(frame.height - target.height) <= 2
    }

    private func screenshotFiles() throws -> Set<URL> {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Screenshots")
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return Set(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))
    }

    /// The colours of the picture at 64 x 36 pixels, so that a blinking cursor or a small shift does not count.
    private func smallCopy(of png: Data) throws -> [UInt8] {
        let image = try XCTUnwrap(NSBitmapImageRep(data: png)?.cgImage)
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 36, bitsPerComponent: 8, bytesPerRow: 64 * 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 36))
        let bytes = UnsafeRawBufferPointer(start: context.data, count: 64 * 36 * 4)
        // Every fourth byte is unused.
        return bytes.enumerated().filter { $0.offset % 4 != 3 }.map(\.element)
    }
}
