import XCTest
@testable import Mysli

@MainActor
final class StatusMenuTests: XCTestCase {
    func testDictationMarkPreservesTheOtherThreeCorners() throws {
        let existing = sut.icon(keepAwakeActive: true, recording: .recording, warning: .shortcutsUnavailable)
        let listening = sut.icon(keepAwakeActive: true, recording: .recording,
                                 warning: .shortcutsUnavailable, dictationListening: true)
        for (x, y) in [(13, 4), (13, 13), (4, 13)] {
            XCTAssertEqual(pixel(of: listening, atX: x, y: y, in: .aqua),
                           pixel(of: existing, atX: x, y: y, in: .aqua))
        }
        XCTAssertNotEqual(pixel(of: listening, atX: 4, y: 4, in: .aqua),
                          pixel(of: existing, atX: 4, y: 4, in: .aqua))
    }
    private var meetingsRoot: URL!
    private var sut: StatusMenu!

    override func setUpWithError() throws {
        try super.setUpWithError()
        meetingsRoot = try makeTemporaryDirectory()
        let recorder = MeetingRecorder(
            permissions: PermissionsManager(isAccessibilityTrusted: { true }, hasScreenCaptureAccess: { true },
                                            microphoneAccess: { .granted }),
            root: { [unowned self] in meetingsRoot },
            capture: FakeMeetingAudioCapture(),
            notifier: FakeNotifier(),
            sleepPreventer: FakeSleepPreventer())
        let meetingNotes = MeetingNotesController(
            recorder: recorder,
            root: { [unowned self] in meetingsRoot },
            processor: makeMeetingProcessor(),
            wordsToCheck: { WordReview.openQuestionCount(of: $0, knownWords: .empty) },
            listMeetings: MeetingListing.atOnce(),
            summaryEngines: { .automatic },
            notifier: FakeNotifier())
        let keepAwake = KeepAwakeController(wakeManager: WakeManager(preventer: FakeSleepPreventer()),
                                             keepDisplayAwake: true, notifier: FakeNotifier())
        sut = StatusMenu(sections: [keepAwake, meetingNotes])
    }

    private func item(titled title: String) -> NSMenuItem? {
        menuItems.first { $0.title == title }
    }

    private var menuItems: [NSMenuItem] { sut.menu.items }

    private func click(_ item: NSMenuItem) {
        _ = (item.target as? NSObject)?.perform(item.action, with: item)
    }

    func testRepeatedHealthDoesNotReplaceMenuItems() {
        let health = HotkeyHealth(issues: [.init(shortcut: .tileLeft, failure: .releaseFailed(-50))])
        sut.updateHotkeyHealth(health)
        let warning = sut.menu.items.first
        XCTAssertNotNil(item(titled: "⚠️ ⌃⌥← (tile left) could not be released"))
        XCTAssertNotNil(item(titled: "Mysli will retry automatically"))
        sut.updateHotkeyHealth(health)
        XCTAssertTrue(sut.menu.items.first === warning)
    }

    func testPermissionRecoveryKeepsTheShortcutWarningUntilRegistrationRecovers() {
        let issues = [HotkeyRegistrationIssue(shortcut: .captureArea, failure: .systemConflict)]
        sut.updateHotkeyHealth(.init(accessibilityMissing: true, issues: issues))
        sut.updateHotkeyHealth(.init(issues: issues))
        XCTAssertNil(item(titled: "⚠️ Window tiling and paste need Accessibility permission"))
        XCTAssertNotNil(item(titled: "⚠️ ⇧⌘4 (selected area) is used by macOS"))
        sut.updateHotkeyHealth(.healthy)
        XCTAssertFalse(menuItems.contains { $0.title.hasPrefix("⚠️") })
    }

    func testShortcutWarningsShowConflictsAndPermissionWithoutBlamingAnApp() {
        let health = HotkeyHealth(accessibilityMissing: true, issues: [
            .init(shortcut: .captureArea, failure: .systemConflict),
            .init(shortcut: .tileLeft, failure: .registrationFailed(-9878))
        ])
        sut.updateHotkeyHealth(health)
        XCTAssertNotNil(item(titled: "⚠️ ⇧⌘4 (selected area) is used by macOS"))
        XCTAssertNotNil(item(titled: "⚠️ Window tiling and paste need Accessibility permission"))
        XCTAssertNotNil(item(titled: "⚠️ ⌃⌥← (tile left) could not be registered"))
        XCTAssertNotNil(item(titled: "In Screenshots, turn off the matching macOS shortcut"))
        var opened = false
        sut.onOpenKeyboardSettings = { opened = true }
        click(item(titled: "Open Keyboard Settings…")!)
        XCTAssertTrue(opened)
        XCTAssertFalse(menuItems.contains { $0.title.contains("blocked by") || $0.title.contains("unlock") })
    }

    func testMenuEndsWithSettingsLogAndQuitAfterTheTools() throws {
        XCTAssertEqual(menuItems.suffix(5).map { $0.isSeparatorItem ? "-" : $0.title },
                       ["Settings…", "Check for Updates…", "Show Log…", "-", "Quit Mysli"])
        XCTAssertNil(item(titled: "Mysli…"))
        XCTAssertNil(item(titled: "Permissions…"))
        XCTAssertNotNil(item(titled: "Start Recording Meeting"))
        var shown = 0
        sut.onShowSettings = { shown += 1 }
        click(try XCTUnwrap(item(titled: "Settings…")))
        XCTAssertEqual(shown, 1)
    }

    func testCommandCommaInApplicationMenuOpensSettings() throws {
        var opened = 0
        sut.onShowSettings = { opened += 1 }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil, characters: ",", charactersIgnoringModifiers: ",",
            isARepeat: false, keyCode: 43))
        XCTAssertTrue(sut.applicationMenu().performKeyEquivalent(with: event))
        XCTAssertEqual(opened, 1)
    }

    func testSpotlightConflictShowsSpotlightGuidanceAndRoutesToLauncherShortcuts() throws {
        var shownLauncher = 0
        sut.onShowLauncherShortcuts = { shownLauncher += 1 }
        sut.updateHotkeyHealth(.init(issues: [.init(shortcut: .openLauncher, failure: .systemConflict)]))
        let warning = try XCTUnwrap(item(titled: "⚠️ ⌘Space (launcher) is used by macOS"))
        XCTAssertNotNil(item(titled: "In Spotlight, turn off the matching macOS shortcut"))
        click(warning)
        XCTAssertEqual(shownLauncher, 1)

        // Emoji picker conflicts must show generic shortcut guidance, never Spotlight guidance.
        sut.updateHotkeyHealth(.init(issues: [.init(shortcut: .openEmojiPicker, failure: .systemConflict)]))
        XCTAssertNil(item(titled: "In Spotlight, turn off the matching macOS shortcut"))
        XCTAssertNotNil(item(titled: "Turn off or change the matching macOS shortcut"))
    }

    func testApplicationMenuHasNoTopLevelLauncherMenuAndRoutesLauncherCommandsUnderEdit() throws {
        let appMenu = sut.applicationMenu()
        XCTAssertEqual(appMenu.items.map(\.title), ["Mysli", "File", "Edit"])
        let editItems = try XCTUnwrap(appMenu.items.first { $0.title == "Edit" }?.submenu?.items)
        let cmdK = try XCTUnwrap(editItems.first { $0.keyEquivalent == "k" && $0.keyEquivalentModifierMask == .command })
        XCTAssertEqual(cmdK.action, #selector(LauncherCommandHandling.toggleLauncherActions(_:)))
        let cmdReturn = try XCTUnwrap(editItems.first { $0.keyEquivalent == "\r" && $0.keyEquivalentModifierMask == .command })
        XCTAssertEqual(cmdReturn.action, #selector(LauncherCommandHandling.runLauncherSecondaryAction(_:)))
        let cmdY = try XCTUnwrap(editItems.first { $0.keyEquivalent == "y" && $0.keyEquivalentModifierMask == .command })
        XCTAssertEqual(cmdY.title, "Quick Look")
        XCTAssertEqual(cmdY.action, #selector(LauncherCommandHandling.toggleLauncherQuickLook(_:)))
    }

    func testMeetingNotesSectionFollowsKeepAwake() throws {
        let keepAwake = try XCTUnwrap(menuItems.firstIndex { $0.view is KeepAwakePanelView })
        let meetingNotes = try XCTUnwrap(menuItems.firstIndex { $0.title == "Meeting Notes" })
        let settings = try XCTUnwrap(menuItems.firstIndex { $0.title == "Settings…" })

        XCTAssertLessThan(keepAwake, meetingNotes)
        XCTAssertLessThan(meetingNotes, settings)
    }

    func testUtilitiesMenuSectionHidesWhenEmptySubmenusWhenEnabledAndPromotesActiveKeepAwake() throws {
        let suite = "StatusMenuTests.Utilities.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        var now = Date(timeIntervalSinceReferenceDate: 1000)
        let keepAwake = KeepAwakeController(
            wakeManager: WakeManager(preventer: FakeSleepPreventer(), now: { now }),
            now: { now },
            keepDisplayAwake: true,
            notifier: FakeNotifier()
        )
        let screenshots = ScreenshotsMenuSection(settings: settings, onDurationChanged: {})
        var screenshotsOn = false
        var keepAwakeOn = false
        let utilities = UtilitiesMenuSection(
            screenshots: screenshots,
            screenshotsEnabled: { screenshotsOn },
            keepAwake: keepAwake,
            keepAwakeEnabled: { keepAwakeOn }
        )
        let menu = StatusMenu(sections: [utilities])

        menu.menuWillOpen(menu.menu)
        XCTAssertNil(menu.menu.items.first { $0.title == "Utilities" }, "hidden when all menu utilities are off")

        keepAwakeOn = true
        menu.menuWillOpen(menu.menu)
        let utilitiesItem = try XCTUnwrap(menu.menu.items.first { $0.title == "Utilities" })
        let submenu = try XCTUnwrap(utilitiesItem.submenu)
        XCTAssertTrue(submenu.items.contains { $0.view is KeepAwakePanelView })
        XCTAssertFalse(submenu.items.contains { $0.title == "Show thumbnail for" })
        XCTAssertTrue(menu.menu.items.filter { !$0.isHidden }.allSatisfy { !$0.title.hasPrefix("Awake ·") })

        // Starting Keep Awake promotes status + Turn Off to the top level above Utilities.
        keepAwake.activate(.timed(30 * 60))
        menu.menuWillOpen(menu.menu)
        let activeHeader = try XCTUnwrap(menu.menu.items.first { !$0.isHidden && $0.title.hasPrefix("Awake ·") })
        let turnOff = try XCTUnwrap(menu.menu.items.first { !$0.isHidden && $0.title == "Turn Off" })
        let activeIndex = try XCTUnwrap(menu.menu.items.firstIndex(of: activeHeader))
        let utilitiesIndex = try XCTUnwrap(menu.menu.items.firstIndex(of: utilitiesItem))
        XCTAssertLessThan(activeIndex, utilitiesIndex)
        XCTAssertEqual(activeHeader.title, "Awake · 30 min left")

        now = now.addingTimeInterval(600)
        utilities.menuTick()
        XCTAssertEqual(activeHeader.title, "Awake · 20 min left")

        click(turnOff)
        XCTAssertFalse(keepAwake.isActive)
        XCTAssertTrue(activeHeader.isHidden)
        XCTAssertTrue(turnOff.isHidden)

        screenshotsOn = true
        menu.menuWillOpen(menu.menu)
        XCTAssertTrue(submenu.items.contains { $0.title == "Show thumbnail for" })
    }

    func testIconDiffersWhenKeepAwakeIsActive() {
        let plain = sut.icon(keepAwakeActive: false, recording: nil, warning: [])
        let badged = sut.icon(keepAwakeActive: true, recording: nil, warning: [])
        XCTAssertNotEqual(plain.tiffRepresentation, badged.tiffRepresentation)
    }

    func testStatusItemDescriptionIncludesKeepAwakeWhenActive() {
        let idle = StatusItemDescription(appName: "Mysli", phase: .idle, dictationListening: false, warning: [], keepAwakeActive: false)
        let awake = StatusItemDescription(appName: "Mysli", phase: .idle, dictationListening: false, warning: [], keepAwakeActive: true)
        XCTAssertEqual(idle.accessibilityLabel, "Mysli")
        XCTAssertEqual(idle.toolTip, "Mysli")
        XCTAssertEqual(awake.accessibilityLabel, "Mysli, keep awake")
        XCTAssertEqual(awake.toolTip, "Mysli: keep awake")
    }

    func testRecordingAddsItsOwnDotNextToTheOthers() {
        let plain = sut.icon(keepAwakeActive: false, recording: nil, warning: [])
        let recording = sut.icon(keepAwakeActive: false, recording: .recording, warning: [])
        let others = sut.icon(keepAwakeActive: true, recording: nil, warning: .shortcutsUnavailable)
        let all = sut.icon(keepAwakeActive: true, recording: .recording, warning: .shortcutsUnavailable)

        XCTAssertNotEqual(plain.tiffRepresentation, recording.tiffRepresentation)
        XCTAssertNotEqual(others.tiffRepresentation, all.tiffRepresentation)
    }

    func testThePausedMarkDiffersFromTheRecordingMarkAndFromNoMark() {
        let plain = sut.icon(keepAwakeActive: false, recording: nil, warning: [])
        let recording = sut.icon(keepAwakeActive: false, recording: .recording, warning: [])
        let paused = sut.icon(keepAwakeActive: false, recording: .paused, warning: [])

        XCTAssertNotEqual(paused.tiffRepresentation, recording.tiffRepresentation)
        XCTAssertNotEqual(paused.tiffRepresentation, plain.tiffRepresentation)
    }

    func testAShortcutProblemShowsTheNoEntryMarkAndOnlyAMissingPermissionShowsTheTriangle() {
        func image(_ warning: StatusWarning) -> Data? {
            sut.icon(keepAwakeActive: false, recording: nil, warning: warning).tiffRepresentation
        }
        XCTAssertEqual(image([.shortcutsUnavailable, .accessibilityMissing]), image(.shortcutsUnavailable))
        XCTAssertEqual(image(.accessibilityMissing), image(.screenRecordingMissing))
        XCTAssertNotEqual(image(.accessibilityMissing), image(.shortcutsUnavailable))
    }

    func testIconWithoutMarksIsATemplateSoMacOSColorsIt() {
        XCTAssertTrue(sut.icon(keepAwakeActive: false, recording: nil, warning: []).isTemplate)
    }

    func testMarkedIconPaintsTheBowlInTheMenuBarTextColor() throws {
        let icon = sut.icon(keepAwakeActive: true, recording: nil, warning: [])
        // (5, 12) in the 18-point icon is inside the bowl and outside every mark.
        let onDark = try XCTUnwrap(pixel(of: icon, atX: 5, y: 12, in: .darkAqua))
        let onLight = try XCTUnwrap(pixel(of: icon, atX: 5, y: 12, in: .aqua))
        XCTAssertGreaterThan(onDark.alphaComponent, 0.5)
        XCTAssertGreaterThan(onDark.brightnessComponent, 0.7)
        XCTAssertGreaterThan(onLight.alphaComponent, 0.5)
        XCTAssertLessThan(onLight.brightnessComponent, 0.3)
    }

    /// Draws `image` at 1 pixel per point under `appearance`; `y` counts down from the top edge.
    private func pixel(of image: NSImage, atX x: Int, y: Int, in appearance: NSAppearance.Name) -> NSColor? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 18, pixelsHigh: 18, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep),
              let named = NSAppearance(named: appearance) else { return nil }
        named.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            image.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
            NSGraphicsContext.restoreGraphicsState()
        }
        return rep.colorAt(x: x, y: y)
    }
}
