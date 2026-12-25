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

    func testAudioCleanupMovesOnlyTheAudioOfAFinishedMeetingToTheTrash() throws {
        let root = try useNewMeetingsFolder()
        let finished = root.appendingPathComponent("2026-10-22_09-00")
        let silent = root.appendingPathComponent("2026-10-22_10-00")
        try writeMeeting(finished, transcript: "**[00:00:01] Them:** Hello", summary: "# Sync\n\nDone.")
        // A finished meeting, because Mysli starts to process an unfinished one at launch.
        try writeMeeting(silent, transcript: "No speech was detected.", summary: "# Sync\n\nNo speech was detected.")
        let finishedBefore = try files(in: finished)
        let silentBefore = try files(in: silent)
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        let tracks = try ["me.caf", "them.caf"].map { name in
            (number: try fileNumber(finished.appendingPathComponent("audio/\(name)")),
             inTrash: trash.appendingPathComponent("\(finished.lastPathComponent) \(name)"))
        }

        mysli.launch()
        let window = openSettings("Meetings")
        XCTAssertTrue(waitForElement(audioSize(endingWith: "in 1 finished meeting", in: window), timeout: 5),
                      "Settings does not offer the audio of one meeting")
        window.buttons["Move the audio of finished meetings to the Trash"].click()
        let confirm = window.sheets.buttons["Move to Trash"]
        XCTAssertTrue(waitForElement(confirm, timeout: 3), "Mysli did not ask before the move")
        XCTAssertEqual(try files(in: finished), finishedBefore, "Files changed before the user confirmed")
        confirm.click()
        XCTAssertTrue(waitForElement(audioSize(endingWith: "none that can go to the Trash", in: window), timeout: 5),
                      "Settings still offers audio after the cleanup")

        var finishedAfter = try files(in: finished)
        finishedAfter[".lock"] = nil
        XCTAssertEqual(finishedAfter, finishedBefore.filter { !$0.key.hasPrefix("audio/") },
                       "The finished meeting did not lose only its audio")
        XCTAssertEqual(try files(in: silent), silentBefore, "The meeting without speech changed")
        for track in tracks {
            XCTAssertEqual(try fileNumber(track.inTrash), track.number, "\(track.inTrash.lastPathComponent) is not the recorded track")
        }
    }

    func testAskAcrossBothShowsAMeetingAndAVaultPage() async throws {
        let question = "Where is the key of the shed, and what about the roof?"
        let answer = "The key hangs behind the paddle, and the roof gets new felt."
        // The order of the vault pages is a ranking, so the answer names each source that Mysli can send.
        let ollama = try await useOllamaStandIn(answer: """
            \(answer)

            ```mysli-sources
            [1, 2, 3, 4]
            ```
            """)
        _ = try useNewVault()
        try writeShedMeeting(in: try useNewMeetingsFolder())

        mysli.launch()
        let window = openTab("Ask")
        let both = window.radioButtons["Both"]
        XCTAssertTrue(waitForElement(both, timeout: 5), "Ask does not offer the scope Both")
        both.click()
        XCTAssertTrue(waitUntil(timeout: 3) { both.value as? Int == 1 }, "Both is not selected")
        let field = window.textFields["Ask across meetings"]
        field.click()
        field.typeText(question + "\r")

        let shown = window.textViews["Answer"]
        XCTAssertTrue(waitForElement(shown, timeout: 10), "No answer came")
        XCTAssertEqual(shown.value as? String, answer)
        for title in [Self.shedMeetingTitle, "Shed handbook"] {
            let source = window.buttons.matching(NSPredicate(format: "label ENDSWITH %@", "] \(title). Read source inline.")).firstMatch
            XCTAssertTrue(waitForElement(source, timeout: 3), "The answer does not show the source \(title)")
        }
        XCTAssertEqual(ollama.prompts.count, 1, "Mysli did not send one prompt")
        assertPrompt(ollama.prompts.first, has: [question, Self.shedSummary, Self.handbookText])
    }

    func testSendToKnowledgeBaseWritesOnePageOnlyAfterSave() async throws {
        let path = "Meetings/2026-10-22-boat-shed-repair.md"
        let page = """
            ---
            title: Boat shed repair
            mysli_meeting: \(Self.shedMeetingName)
            ---

            # Boat shed repair

            - The roof gets new felt.
            """
        let ollama = try await useOllamaStandIn(answer: """
            ```mysli-kb-filing-meta
            {"relativePath": "\(path)", "mode": "create", "flags": []}
            ```
            \(page)
            """)
        let vault = try useNewVault()
        try writeShedMeeting(in: try useNewMeetingsFolder())
        let before = try files(in: vault)

        mysli.launch()
        let window = openTab("Meetings")
        let row = window.descendants(matching: .any)["Meetings"].firstMatch.staticTexts[Self.shedMeetingTitle]
        XCTAssertTrue(waitForElement(row, timeout: 5), "The meeting is not in the list")
        row.click()
        let send = window.buttons["Send to Knowledge Base"]
        XCTAssertTrue(waitForElement(send, timeout: 5), "The meeting has no button to send it")
        send.click()

        let sheet = window.sheets.firstMatch
        XCTAssertTrue(waitForElement(sheet, timeout: 3), "The sheet did not open")
        sheet.buttons["Generate Draft"].click()
        let draft = sheet.textViews["Draft Markdown"]
        XCTAssertTrue(waitUntil(timeout: 10) { draft.value as? String == page }, "The sheet does not show the draft")
        XCTAssertEqual(sheet.textFields["Target relative path"].value as? String, path)
        XCTAssertEqual(ollama.prompts.count, 1, "Mysli did not send one prompt")
        assertPrompt(ollama.prompts.first, has: [
            Self.conventionsText, "Projects/Shed handbook.md", Self.shedMeetingName,
            Self.shedSummary, Self.shedTranscript, "My note",
        ])

        // Directly before the click, so that a write that starts with the draft has had time to end.
        XCTAssertEqual(try files(in: vault), before, "The vault changed before the user saved")
        sheet.buttons["Save to Knowledge Base"].click()
        let saved = sheet.staticTexts.matching(NSPredicate(format: "value == %@", "Saved to Test Vault: \(path)")).firstMatch
        XCTAssertTrue(waitForElement(saved, timeout: 5), "The sheet does not say that it saved the page")

        var expected = before
        expected[path] = Data(page.utf8)
        XCTAssertEqual(try files(in: vault), expected, "The vault did not get only the new page")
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

    /// An empty folder directly in the home folder, because Documents, Desktop, and Downloads cause a macOS prompt.
    private func makeHomeFolder(_ name: String) throws -> URL {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { @MainActor in
            self.quit(Self.mysliIdentifier)
            try FileManager.default.removeItem(at: folder)
        }
        return folder
    }

    /// Call it before Mysli starts. The teardown block of `setUpWithError` restores the preferences.
    private func setPreferences(_ changes: [String: Any]) {
        let current = UserDefaults.standard.persistentDomain(forName: Self.mysliIdentifier) ?? [:]
        UserDefaults.standard.setPersistentDomain(current.merging(changes) { $1 }, forName: Self.mysliIdentifier)
    }

    private func useNewMeetingsFolder() throws -> URL {
        let folder = try makeHomeFolder("mysli-test-meetings")
        setPreferences(["meetingsFolder": folder.path])
        return folder
    }

    private func useOllamaStandIn(answer: String) async throws -> OllamaStandIn {
        let server = try OllamaStandIn(answer: answer)
        addTeardownBlock { server.stop() }
        let port = try await server.start()
        setPreferences(["summaryTool": "ollama", "ollamaPort": port, "ollamaModel": OllamaStandIn.model])
        return server
    }

    private static let handbookText = "The key hangs behind the blue paddle."
    private static let conventionsText = "Start the name of each meeting page with its date."

    /// A small vault with made-up pages, as the only knowledge base of Mysli.
    private func useNewVault() throws -> URL {
        let vault = try makeHomeFolder("mysli-test-vault")
        for (path, text) in [
            "Conventions.md": "# Conventions\n\n\(Self.conventionsText)\n",
            "Projects/Shed handbook.md": "# Shed handbook\n\n\(Self.handbookText)\n",
            "Meetings/2026-09-01-kickoff.md": "# Kickoff\n\nWe start in autumn.\n",
            ".obsidian/app.json": "{}\n",
        ] {
            let url = vault.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        // The stored form of `KnowledgeBaseProfile`, which this target cannot import.
        let profile: [String: Any] = [
            "id": UUID().uuidString, "name": "Test Vault", "kind": ["localFolder": ["path": vault.path]],
            "isEnabled": true, "isDefault": true, "instructionsFiles": ["Conventions.md"], "glossaryFiles": [String](),
            "meetingsDestination": "Meetings", "dedupKey": "mysli_meeting", "excludeFolders": [".obsidian"],
            "useForSummaryContext": false, "useForAsk": true,
        ]
        setPreferences(["knowledgeBases": try JSONSerialization.data(withJSONObject: [profile])])
        return vault
    }

    private static let shedMeetingName = "2026-10-22_09-00"
    private static let shedMeetingTitle = "Boat shed repair"
    private static let shedSummary = "We patch the roof with new felt."
    private static let shedTranscript = "The north corner leaks when it rains."

    private func writeShedMeeting(in root: URL) throws {
        try writeMeeting(root.appendingPathComponent(Self.shedMeetingName), title: Self.shedMeetingTitle,
                         transcript: "**[00:00:01] Them:** \(Self.shedTranscript)", summary: "# Sync\n\n\(Self.shedSummary)")
    }

    private func assertPrompt(_ prompt: String?, has texts: [String], file: StaticString = #filePath, line: UInt = #line) {
        for text in texts {
            XCTAssertTrue(prompt?.contains(text) == true, "The prompt does not have: \(text)", file: file, line: line)
        }
    }

    private func writeMeeting(_ folder: URL, title: String? = nil, transcript: String, summary: String) throws {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("audio"), withIntermediateDirectories: true)
        for (name, text) in ["transcript.md": transcript, "summary.md": summary, "notes.md": "- My note"] {
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        }
        if let title {
            try JSONSerialization.data(withJSONObject: ["version": 1, "title": title])
                .write(to: folder.appendingPathComponent("meeting.json"))
        }
        for track in ["me.caf", "them.caf"] {
            // Random, so that each track is different and takes blocks on disk. Mysli ignores a file without blocks.
            let audio = Data((0..<10_000).map { _ in UInt8.random(in: 1...255) })
            try audio.write(to: folder.appendingPathComponent("audio/\(track)"))
        }
    }

    /// The content of every file, also of hidden ones, by its path in the folder.
    private func files(in folder: URL) throws -> [String: Data] {
        try FileManager.default.subpathsOfDirectory(atPath: folder.path).reduce(into: [:]) { files, path in
            let url = folder.appendingPathComponent(path)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return }
            files[path] = try Data(contentsOf: url)
        }
    }

    /// A move on one volume keeps this number. macOS does not let the test runner read a file in the Trash
    /// ("Operation not permitted", seen in the VM on 2026-12-25), but it gives the attributes of the file.
    private func fileNumber(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int)
    }

    private func audioSize(endingWith text: String, in window: XCUIElement) -> XCUIElement {
        window.staticTexts.matching(NSPredicate(format: "value ENDSWITH %@", text)).firstMatch
    }

    private func openKeepScreenOnSetting() -> XCUIElement {
        let setting = openSettings("Keep Awake").switches["Keep screen on"]
        XCTAssertTrue(waitForElement(setting, timeout: 3), "The Keep Awake page did not open")
        return setting
    }

    /// Opens Mysli again while it runs, as from Finder, which shows its window.
    private func openWindow() -> XCUIElement {
        NSWorkspace.shared.openApplication(at: Self.mysliURL, configuration: NSWorkspace.OpenConfiguration())
        let window = mysli.windows["Mysli"]
        XCTAssertTrue(waitForElement(window, timeout: 5), "The Mysli window did not open")
        return window
    }

    /// Returns the only window, because its title changes with the tab and the meeting.
    private func openTab(_ tab: String) -> XCUIElement {
        let row = openWindow().descendants(matching: .any)["Workspace navigation"].firstMatch.staticTexts[tab]
        XCTAssertTrue(waitForElement(row, timeout: 3), "The sidebar has no tab with the name \(tab)")
        row.click()
        return mysli.windows.firstMatch
    }

    /// The status menu also opens Settings, but a click on the status item needs TextEdit in front.
    /// See `clickStatusItem()`.
    private func openSettings(_ page: String) -> XCUIElement {
        _ = openWindow()
        mysli.typeKey(",", modifierFlags: .command)
        let window = mysli.windows["Settings"]
        XCTAssertTrue(waitForElement(window, timeout: 5), "The Settings window did not open")
        // Only in this list, because the sidebar of the window also has a row with the name Meetings.
        let row = window.descendants(matching: .any)["Settings pages"].firstMatch.staticTexts[page]
        XCTAssertTrue(waitForElement(row, timeout: 3), "Settings has no page with the name \(page)")
        row.click()
        return window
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
