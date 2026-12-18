import XCTest
import Cocoa
import Carbon.HIToolbox
@testable import Mysli

@MainActor
final class CustomShortcutsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var settings: Settings!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "CustomShortcutsTests")!
        defaults.removePersistentDomain(forName: "CustomShortcutsTests")
        settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: "CustomShortcutsTests")
        super.tearDown()
    }

    private func keyEvent(keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: 0, windowNumber: 0, context: nil,
                         characters: "", charactersIgnoringModifiers: "",
                         isARepeat: false, keyCode: keyCode)!
    }

    func testReadingDefaultsAndMalformedEntriesNeverWritesDefaults() {
        for shortcut in HotkeyShortcut.allCases {
            XCTAssertEqual(settings.keyCombination(for: shortcut), shortcut.defaultCombination)
            XCTAssertFalse(settings.isCustomized(shortcut))
        }
        XCTAssertNil(defaults.object(forKey: "customShortcuts"))

        let malformed: [String: Any] = [
            "center": ["keyCode": Int(kVK_ANSI_C), "modifiers": 0],
            "maximize": ["keyCode": Int(UInt32.max) + 99, "modifiers": Int(cmdKey)],
            "tileLeft": ["keyCode": Int(kVK_ANSI_J), "modifiers": Int(UInt32.max) + 99],
            "tileRight": ["keyCode": -5, "modifiers": Int(cmdKey)],
            "unknownShortcut": ["unbound": true],
            "dictationEscape": ["unbound": true]
        ]
        defaults.set(malformed, forKey: "customShortcuts")
        XCTAssertEqual(settings.keyCombination(for: .center), HotkeyShortcut.center.defaultCombination)
        XCTAssertEqual(settings.keyCombination(for: .maximize), HotkeyShortcut.maximize.defaultCombination)
        XCTAssertEqual(settings.keyCombination(for: .tileLeft), HotkeyShortcut.tileLeft.defaultCombination)
        XCTAssertEqual(settings.keyCombination(for: .tileRight), HotkeyShortcut.tileRight.defaultCombination)
        XCTAssertEqual(settings.keyCombination(for: .dictationEscape), HotkeyShortcut.dictationEscape.defaultCombination)
        XCTAssertEqual(defaults.dictionary(forKey: "customShortcuts")?.count, 6)
    }

    func testCustomizeUnbindAndResetPersistAndValidateDuplicatesAndModifiers() throws {
        let customCenter = KeyCombination(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(controlKey | optionKey))

        // Modifierless key is rejected without writing defaults.
        XCTAssertEqual(settings.setKeyCombination(KeyCombination(keyCode: UInt32(kVK_ANSI_K), modifiers: 0), for: .center),
                       .missingModifier)
        XCTAssertNil(defaults.object(forKey: "customShortcuts"))

        // Non-customizable shortcut is rejected.
        XCTAssertEqual(settings.setKeyCombination(customCenter, for: .dictationEscape), .notCustomizable)

        // Duplicate against another shortcut (even when its tool is off) is rejected.
        settings.screenshotShortcutsEnabled = false
        let captureAreaDefault = try XCTUnwrap(HotkeyShortcut.captureArea.defaultCombination)
        let centerDefault = try XCTUnwrap(HotkeyShortcut.center.defaultCombination)
        XCTAssertEqual(settings.setKeyCombination(captureAreaDefault, for: .center),
                       .duplicate(.captureArea))

        // Valid custom binding persists across Settings reloads.
        XCTAssertNil(settings.setKeyCombination(customCenter, for: .center))
        XCTAssertTrue(settings.isCustomized(.center))
        let reloaded = Settings(defaults: defaults, loginItem: FakeLoginItem())
        XCTAssertEqual(reloaded.keyCombination(for: .center), customCenter)
        XCTAssertEqual(reloaded.shortcutCombinations[.center], customCenter)

        // Unbinding frees the old combination so another shortcut can take it.
        settings.unbindShortcut(.center)
        XCTAssertNil(settings.keyCombination(for: .center))
        XCTAssertNil(settings.shortcutCombinations[.center])
        XCTAssertTrue(settings.isCustomized(.center))
        XCTAssertNil(settings.setKeyCombination(centerDefault, for: .clipboardHistory))

        // Resetting .center fails while .clipboardHistory occupies Control+Option+C.
        XCTAssertEqual(settings.resetShortcut(.center), .duplicate(.clipboardHistory))
        XCTAssertNil(settings.keyCombination(for: .center))

        // Resetting .clipboardHistory frees Control+Option+C, then resetting .center removes the defaults key.
        XCTAssertNil(settings.resetShortcut(.clipboardHistory))
        XCTAssertNil(settings.resetShortcut(.center))
        XCTAssertEqual(settings.keyCombination(for: .center), HotkeyShortcut.center.defaultCombination)
        XCTAssertFalse(settings.isCustomized(.center))
        XCTAssertNil(defaults.object(forKey: "customShortcuts"))
    }

    func testRecorderRowHandlesRecordingValidationEscapeUnbindAndReset() {
        let row = ShortcutRecorderRow(title: "Center window", shortcut: .center, settings: settings)
        var changes = 0
        var recordingStates: [Bool] = []
        row.onChange = { changes += 1 }
        row.onRecordingChanged = { _, recording in recordingStates.append(recording) }

        XCTAssertEqual(row.recorder.title, "⌃ ⌥ C")
        XCTAssertTrue(row.clearButton.isEnabled)
        XCTAssertFalse(row.resetButton.isEnabled)

        // Click to begin recording; unmodified key shows inline error and keeps recording.
        row.recorder.performClick(nil)
        XCTAssertTrue(row.recorder.isRecording)
        XCTAssertEqual(row.recorder.title, "Press shortcut…")
        row.recorder.keyDown(with: keyEvent(keyCode: UInt16(kVK_ANSI_K)))
        XCTAssertTrue(row.recorder.isRecording)
        XCTAssertFalse(row.errorLabel.isHidden)
        XCTAssertEqual(changes, 0)

        // Duplicate shortcut shows inline error naming the other action and keeps recording.
        row.recorder.keyDown(with: keyEvent(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command, .shift]))
        XCTAssertTrue(row.recorder.isRecording)
        XCTAssertTrue(row.errorLabel.stringValue.contains("Capture an area"))
        XCTAssertEqual(changes, 0)

        // Unmodified Escape cancels recording and clears error without writing defaults.
        row.recorder.keyDown(with: keyEvent(keyCode: UInt16(kVK_Escape)))
        XCTAssertFalse(row.recorder.isRecording)
        XCTAssertTrue(row.errorLabel.isHidden)
        XCTAssertNil(defaults.object(forKey: "customShortcuts"))

        // Record a valid custom shortcut.
        row.recorder.performClick(nil)
        row.recorder.keyDown(with: keyEvent(keyCode: UInt16(kVK_ANSI_K), modifiers: [.control, .option]))
        XCTAssertFalse(row.recorder.isRecording)
        XCTAssertEqual(row.recorder.title, "⌃ ⌥ K")
        XCTAssertTrue(row.resetButton.isEnabled)
        XCTAssertEqual(changes, 1)

        // Unbind clears the shortcut without disabling the tool.
        row.clearButton.performClick(nil)
        XCTAssertEqual(row.recorder.title, "Not set")
        XCTAssertFalse(row.clearButton.isEnabled)
        XCTAssertTrue(row.resetButton.isEnabled)
        XCTAssertEqual(changes, 2)

        // Reset restores the default.
        row.resetButton.performClick(nil)
        XCTAssertEqual(row.recorder.title, "⌃ ⌥ C")
        XCTAssertTrue(row.clearButton.isEnabled)
        XCTAssertFalse(row.resetButton.isEnabled)
        XCTAssertEqual(changes, 3)
        XCTAssertEqual(recordingStates, [true, false, true, false])
    }

    func testSettingsWindowCancelsRecordingOnPageSwitchAndUpdatesDictationTitleWithoutWritingOnRefresh() throws {
        let controller = SettingsWindowController(settings: settings, apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }), present: { _ in })
        var recordingEvents: [Bool] = []
        var shortcutChanges = 0
        controller.onShortcutRecordingChanged = { recordingEvents.append($0) }
        controller.onShortcutsChanged = { shortcutChanges += 1 }

        controller.show(.dictation)
        controller.refresh()
        XCTAssertNil(defaults.object(forKey: "customShortcuts"))

        let dictationRow = try XCTUnwrap(controller.pages.shortcutRows(for: .dictation).first { $0.shortcut == .dictation })
        dictationRow.recorder.beginRecording()
        XCTAssertEqual(recordingEvents, [true])

        // Switching pages cancels recording and resumes hotkeys.
        controller.show(.windows)
        XCTAssertFalse(dictationRow.recorder.isRecording)
        XCTAssertEqual(recordingEvents, [true, false])

        // Customizing .dictation updates the Hold to dictate pop-up title.
        controller.show(.dictation)
        dictationRow.recorder.beginRecording()
        dictationRow.recorder.keyDown(with: keyEvent(keyCode: UInt16(kVK_ANSI_M), modifiers: [.control, .shift]))
        XCTAssertEqual(shortcutChanges, 1)
        XCTAssertEqual(controller.dictationKey.item(at: 1)?.title, "Control + Shift + M")
    }

    func testStatusMenuShowsCustomCombinationLabelAndLinksOnlyDefaultScreenshotConflict() {
        let menu = StatusMenu(sections: [])
        let customArea = KeyCombination(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(controlKey | optionKey))
        menu.updateHotkeyHealth(HotkeyHealth(issues: [
            .init(shortcut: .captureArea, combination: customArea, failure: .systemConflict)
        ]))
        let item = menu.menu.items.first { $0.title == "⚠️ ⌃⌥A (selected area) is used by macOS" }
        XCTAssertNotNil(item)
        XCTAssertNil(item?.action, "custom screenshot conflict should not open the macOS Shift+Command+3/4 guide")
        XCTAssertNotNil(menu.menu.items.first { $0.title == "Turn off or change the matching macOS shortcut" })
    }
}
