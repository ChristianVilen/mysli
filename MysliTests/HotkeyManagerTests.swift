import XCTest
import Carbon.HIToolbox
@testable import Mysli

@MainActor
final class HotkeyManagerTests: XCTestCase {
    func testDictationAndEscapeHaveSeparateFeatureGates() {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        manager.screenshotsEnabled = false
        manager.tilingEnabled = false
        manager.clipboardHistoryEnabled = true
        manager.start()
        defer { manager.stop() }
        XCTAssertEqual(system.reservedShortcuts, [.clipboardHistory])
        manager.dictationEnabled = true
        manager.dictationCancellable = true
        manager.clipboardHistoryEnabled = false
        XCTAssertEqual(system.reservedShortcuts, [.dictation, .dictationEscape])
        manager.dictationEnabled = false
        XCTAssertEqual(system.reservedShortcuts, [])
    }

    func testRegistrarDispatchesDictationReleaseButOtherActionsOnlyOnPress() {
        let system = FakeHotkeySystem()
        let registrar = CarbonHotkeyRegistrar(api: system.api)
        var actions: [HotkeyAction] = []
        var keys: [DictationKeyEvent] = []
        registrar.onAction = { actions.append($0) }
        registrar.onDictation = { keys.append($0) }
        XCTAssertEqual(registrar.reconcile(desired: [.dictation, .dictationEscape, .captureArea]), [])
        XCTAssertEqual(system.installedTypes.map(\.eventClass), [0x6B657962, 0x6B657962])
        XCTAssertEqual(system.installedTypes.map(\.eventKind), [5, 6])
        system.press(.captureArea)
        system.callback(.captureArea, kind: UInt32(kEventHotKeyReleased))?()
        system.press(.dictation)
        let staleRelease = system.callback(.dictation, kind: UInt32(kEventHotKeyReleased))!
        staleRelease()
        system.press(.dictationEscape)
        system.callback(.dictationEscape, kind: UInt32(kEventHotKeyReleased))?()
        system.callback(.dictation, kind: UInt32(kEventHotKeyPressed), eventClass: 0)?()
        system.callback(.dictation, kind: 99)?()
        system.releaseFailures.insert(.dictation)
        XCTAssertEqual(registrar.reconcile(desired: []), [.init(shortcut: .dictation, failure: .releaseFailed(-50))])
        staleRelease()
        system.releaseFailures = []
        XCTAssertEqual(registrar.reconcile(desired: [.dictation]), [])
        staleRelease()
        system.press(.dictation)
        XCTAssertEqual(actions, [.captureArea])
        XCTAssertEqual(keys, [.pressed, .released, .cancelled, .pressed])
        registrar.stop()
    }

    func testSystemLookupFailureBlocksRegistrationUntilTheCheckRecovers() {
        let system = FakeHotkeySystem()
        system.lookupFailure = OSStatus(memFullErr)
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        manager.tilingEnabled = false
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }

        manager.start()
        XCTAssertEqual(manager.issues, [
            .init(shortcut: .captureFullScreen, failure: .systemLookupFailed(-108)),
            .init(shortcut: .captureArea, failure: .systemLookupFailed(-108))
        ])
        XCTAssertTrue(system.reservedShortcuts.isEmpty)
        system.press(.captureArea)
        XCTAssertTrue(actions.isEmpty)

        system.lookupFailure = nil
        manager.refresh()
        XCTAssertTrue(manager.issues.isEmpty)
        system.press(.captureArea)
        XCTAssertEqual(actions, [.captureArea])
    }

    func testHandlerInstallationFailureIsReportedAndRecoveredByRefresh() {
        let system = FakeHotkeySystem()
        system.handlerFailure = OSStatus(memFullErr)
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        manager.tilingEnabled = false
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }

        manager.start()
        XCTAssertEqual(manager.issues, [
            .init(shortcut: .captureFullScreen, failure: .registrationFailed(-108)),
            .init(shortcut: .captureArea, failure: .registrationFailed(-108))
        ])
        XCTAssertTrue(system.reservedShortcuts.isEmpty)

        system.handlerFailure = nil
        manager.refresh()
        XCTAssertTrue(manager.issues.isEmpty)
        system.press(.captureFullScreen)
        XCTAssertEqual(actions, [.captureFullScreen])
    }

    func testEventsWithAnotherAppsSignatureDoNotDeliverActions() {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }
        manager.start()

        system.eventSignature = 0x4F746872 // Othr
        system.press(.captureArea)
        XCTAssertTrue(actions.isEmpty)

        system.eventSignature = nil
        system.press(.captureArea)
        XCTAssertEqual(actions, [.captureArea])
    }

    func testFailedReleaseStaysVisibleWhenFeatureIsDisabled() {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }
        manager.start()
        let oldPress = system.callbacks[.tileLeft]!
        system.releaseFailures.insert(.tileLeft)
        manager.tilingEnabled = false
        XCTAssertEqual(manager.issues, [.init(shortcut: .tileLeft, failure: .releaseFailed(-50))])
        XCTAssertNotNil(system.callbacks[.tileLeft])
        oldPress()
        XCTAssertTrue(actions.isEmpty)

        manager.tilingEnabled = true
        XCTAssertEqual(system.attempts[.tileLeft], 1, "do not register over a pending release")
        XCTAssertEqual(manager.issues, [.init(shortcut: .tileLeft, failure: .releaseFailed(-50))])
        system.releaseFailures = []
        manager.refresh()
        XCTAssertTrue(manager.issues.isEmpty)
        oldPress()
        system.press(.tileLeft)
        XCTAssertEqual(actions, [.tile(.half(.left))])
        XCTAssertEqual(system.attempts[.tileLeft], 2)
    }

    func testStopReportsPendingReleaseAndRepeatedStopCanCompleteIt() {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        manager.start()
        system.releaseFailures.insert(.tileRight)
        manager.stop()
        XCTAssertFalse(manager.isRunning)
        XCTAssertEqual(manager.issues, [.init(shortcut: .tileRight, failure: .releaseFailed(-50))])
        XCTAssertEqual(system.reservedShortcuts, [.tileRight])
        system.releaseFailures = []
        manager.stop()
        XCTAssertTrue(manager.issues.isEmpty)
        XCTAssertTrue(system.reservedShortcuts.isEmpty)
    }

    func testReleasingManagerReleasesItsShortcuts() {
        let system = FakeHotkeySystem()
        var manager: HotkeyManager? = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        manager?.start()
        manager = nil
        XCTAssertTrue(system.callbacks.isEmpty)
    }

    func testPollingRecoversAndWakeRenewsWithoutLeavingObserversAfterStop() async {
        let system = FakeHotkeySystem()
        system.failures[.tileLeft] = -9878
        let notifications = NotificationCenter()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api), pollInterval: 0.01, workspaceNotifications: notifications)
        defer { manager.stop() }
        manager.start()
        let recovered = expectation(description: "failed shortcut recovered")
        manager.onChange = { if manager.issues.isEmpty { recovered.fulfill() } }
        system.failures = [:]
        await fulfillment(of: [recovered], timeout: 1)
        manager.onChange = nil
        let oldPress = system.callbacks[.tileLeft]!
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        oldPress()
        system.press(.tileLeft)
        XCTAssertEqual(actions, [.tile(.half(.left))])
        XCTAssertEqual(system.attempts[.tileRight], 2)
        manager.stop()
        notifications.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        XCTAssertEqual(system.attempts[.tileRight], 2)
        XCTAssertTrue(system.callbacks.isEmpty)
    }

    func testSystemConflictsAreNeverRegisteredAndSettingsChangesAreReconciled() {
        let system = FakeHotkeySystem()
        system.conflicts.insert(.captureArea)
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        defer { manager.stop() }
        var changes = 0
        manager.onChange = { changes += 1 }
        manager.start()
        XCTAssertNil(system.attempts[.captureArea])
        XCTAssertEqual(manager.issues, [.init(shortcut: .captureArea, failure: .systemConflict)])
        manager.refresh()
        XCTAssertEqual(changes, 1)

        system.conflicts.insert(.tileLeft)
        manager.refresh()
        XCTAssertNil(system.callbacks[.tileLeft])
        XCTAssertNotNil(system.callbacks[.tileRight])
        system.conflicts = []
        manager.refresh()
        XCTAssertNotNil(system.callbacks[.captureArea])
        XCTAssertNotNil(system.callbacks[.tileLeft])
        XCTAssertTrue(manager.issues.isEmpty)
        XCTAssertEqual(changes, 3)
    }

    func testFailedShortcutIsReportedAndRetriedWithoutReplacingWorkingShortcuts() {
        let system = FakeHotkeySystem()
        system.failures[.captureArea] = -9878
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }
        manager.start()
        XCTAssertEqual(manager.issues, [.init(shortcut: .captureArea, failure: .registrationFailed(-9878))])
        system.press(.tileRight)
        XCTAssertEqual(actions, [.tile(.half(.right))])
        system.failures = [:]
        manager.refresh()
        system.press(.captureArea)
        XCTAssertEqual(actions, [.tile(.half(.right)), .captureArea])
        XCTAssertTrue(manager.issues.isEmpty)
        XCTAssertEqual(system.attempts[.captureArea], 2)
        XCTAssertEqual(system.attempts[.tileRight], 1)
        manager.start()
        XCTAssertEqual(system.attempts[.tileRight], 1)
    }

    func testOldCallbacksCannotActAfterDisableReenableOrStop() {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }
        manager.start()
        let oldPress = system.callbacks[.tileLeft]!
        manager.tilingEnabled = false
        oldPress()
        manager.tilingEnabled = true
        oldPress()
        system.press(.tileLeft)
        let beforeStop = system.callbacks[.tileLeft]!
        manager.stop()
        beforeStop()
        XCTAssertTrue(system.callbacks.isEmpty)
        XCTAssertEqual(actions, [.tile(.half(.left))])
    }

    func testFeatureTogglesReleaseTheirKeysAndKeepCaptureWorking() {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        defer { manager.stop() }
        manager.tilingEnabled = false
        manager.clipboardHistoryEnabled = true
        manager.start()
        XCTAssertEqual(Set(system.callbacks.keys), [.captureFullScreen, .captureArea, .clipboardHistory])

        manager.clipboardHistoryEnabled = false
        manager.tilingEnabled = true
        XCTAssertEqual(Set(system.callbacks.keys), [.captureFullScreen, .captureArea, .tileLeft, .tileRight, .tileTop, .tileBottom, .maximize, .center])
    }

    func testScreenshotSwitchGivesBothCaptureKeysBackToMacOS() {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        defer { manager.stop() }
        manager.tilingEnabled = false
        manager.clipboardHistoryEnabled = true
        manager.start()
        manager.screenshotsEnabled = false
        XCTAssertEqual(Set(system.callbacks.keys), [.clipboardHistory])

        manager.screenshotsEnabled = true
        XCTAssertEqual(Set(system.callbacks.keys), [.captureFullScreen, .captureArea, .clipboardHistory])
    }
    func testCustomCombinationRebindUnbindAndSuspendWorkThroughRegistrar() {
        let system = FakeHotkeySystem()
        var current = HotkeyShortcut.defaultCombinations
        let customCenter = KeyCombination(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(controlKey | optionKey))
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api), combinations: { current })
        manager.screenshotsEnabled = false
        manager.clipboardHistoryEnabled = false
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }

        manager.start()
        XCTAssertEqual(system.registeredCombinations[.center], HotkeyShortcut.center.defaultCombination)
        let oldCenterPress = system.callbacks[.center]!

        // Rebind .center to Control+Option+K: old registration is released, new combination registered.
        current[.center] = customCenter
        manager.refresh()
        XCTAssertEqual(system.registeredCombinations[.center], customCenter)
        oldCenterPress()
        XCTAssertTrue(actions.isEmpty)
        system.press(.center)
        XCTAssertEqual(actions, [.tile(.center)])

        // Unbind .center without disabling Window tiling: other tiling shortcuts stay registered.
        current.removeValue(forKey: .center)
        manager.refresh()
        XCTAssertNil(system.registeredCombinations[.center])
        XCTAssertEqual(system.registeredCombinations[.tileLeft], HotkeyShortcut.tileLeft.defaultCombination)

        // Suspending while recording releases all hotkeys and restores them on resume.
        manager.isSuspended = true
        XCTAssertTrue(system.reservedShortcuts.isEmpty)
        manager.isSuspended = false
        XCTAssertNil(system.registeredCombinations[.center])
        XCTAssertEqual(system.registeredCombinations[.tileLeft], HotkeyShortcut.tileLeft.defaultCombination)
    }

    func testCustomCombinationSystemConflictReportsCustomCombinationAndClearsWhenUnbound() {
        let system = FakeHotkeySystem()
        let customArea = KeyCombination(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(controlKey | optionKey))
        system.conflictCombinations.insert(customArea)
        var current = HotkeyShortcut.defaultCombinations
        current[.captureArea] = customArea
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api), combinations: { current })
        manager.tilingEnabled = false
        defer { manager.stop() }

        manager.start()
        XCTAssertEqual(manager.issues, [.init(shortcut: .captureArea, combination: customArea, failure: .systemConflict)])
        XCTAssertEqual(manager.issues.first?.label, "⌃⌥A (selected area)")
        XCTAssertNil(system.registeredCombinations[.captureArea])

        current.removeValue(forKey: .captureArea)
        manager.refresh()
        XCTAssertTrue(manager.issues.isEmpty)
    }

    func testLauncherSwitchGatesOpenLauncherShortcut() {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        manager.screenshotsEnabled = false
        manager.tilingEnabled = false
        manager.clipboardHistoryEnabled = false
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }

        manager.start()
        XCTAssertTrue(system.reservedShortcuts.isEmpty)

        manager.launcherEnabled = true
        XCTAssertEqual(system.reservedShortcuts, [.openLauncher, .openEmojiPicker])
        system.press(.openLauncher)
        system.press(.openEmojiPicker)
        XCTAssertEqual(actions, [.toggleLauncher, .toggleEmojiPicker])

        manager.launcherEnabled = false
        XCTAssertTrue(system.reservedShortcuts.isEmpty)
    }

    func testOpenEmojiPickerShortcutDefaultsCustomizationAndRouting() {
        XCTAssertEqual(
            HotkeyShortcut.openEmojiPicker.defaultCombination,
            KeyCombination(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | cmdKey))
        )
        XCTAssertTrue(HotkeyShortcut.openEmojiPicker.isCustomizable)
        XCTAssertTrue(HotkeyShortcut.openEmojiPicker.isLauncher)

        let system = FakeHotkeySystem()
        var current = HotkeyShortcut.defaultCombinations
        let customEmoji = KeyCombination(keyCode: UInt32(kVK_ANSI_E), modifiers: UInt32(controlKey | optionKey))
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api), combinations: { current })
        manager.screenshotsEnabled = false
        manager.tilingEnabled = false
        manager.clipboardHistoryEnabled = false
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }

        manager.start()
        XCTAssertNil(system.registeredCombinations[.openEmojiPicker])

        manager.launcherEnabled = true
        XCTAssertEqual(system.registeredCombinations[.openEmojiPicker], HotkeyShortcut.openEmojiPicker.defaultCombination)
        system.press(.openEmojiPicker)
        XCTAssertEqual(actions, [.toggleEmojiPicker])

        current[.openEmojiPicker] = customEmoji
        manager.refresh()
        XCTAssertEqual(system.registeredCombinations[.openEmojiPicker], customEmoji)
        system.press(.openEmojiPicker)
        XCTAssertEqual(actions, [.toggleEmojiPicker, .toggleEmojiPicker])

        manager.launcherEnabled = false
        XCTAssertNil(system.registeredCombinations[.openEmojiPicker])
    }

    func testDefaultEmojiPickerShortcutRegistersDespiteMacOSSymbolicHotkey() {
        let system = FakeHotkeySystem()
        system.conflicts.insert(.openEmojiPicker)
        let customConflict = KeyCombination(keyCode: UInt32(kVK_ANSI_E), modifiers: UInt32(controlKey | optionKey))
        system.conflictCombinations.insert(customConflict)

        var current = HotkeyShortcut.defaultCombinations
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api), combinations: { current })
        manager.screenshotsEnabled = false
        manager.tilingEnabled = false
        manager.clipboardHistoryEnabled = false
        manager.launcherEnabled = true
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }

        manager.start()
        XCTAssertTrue(manager.issues.isEmpty)
        XCTAssertEqual(system.registeredCombinations[.openEmojiPicker], HotkeyShortcut.openEmojiPicker.defaultCombination)
        system.press(.openEmojiPicker)
        XCTAssertEqual(actions, [.toggleEmojiPicker])

        // Rebinding to another macOS symbolic hotkey still reports a system conflict.
        current[.openEmojiPicker] = customConflict
        manager.refresh()
        XCTAssertEqual(manager.issues, [.init(shortcut: .openEmojiPicker, combination: customConflict, failure: .systemConflict)])
        XCTAssertNil(system.registeredCombinations[.openEmojiPicker])
    }

    func testOpenMenuSearchShortcutIsUnboundByDefaultAndRegistersWhenBound() {
        XCTAssertNil(HotkeyShortcut.openMenuSearch.defaultCombination)
        XCTAssertNil(HotkeyShortcut.defaultCombinations[.openMenuSearch])
        XCTAssertTrue(HotkeyShortcut.openMenuSearch.isCustomizable)
        XCTAssertTrue(HotkeyShortcut.openMenuSearch.isLauncher)

        let system = FakeHotkeySystem()
        var current = HotkeyShortcut.defaultCombinations
        let customMenu = KeyCombination(keyCode: UInt32(kVK_ANSI_M), modifiers: UInt32(controlKey | optionKey))
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api), combinations: { current })
        manager.screenshotsEnabled = false
        manager.tilingEnabled = false
        manager.clipboardHistoryEnabled = false
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }

        manager.start()
        manager.launcherEnabled = true
        XCTAssertNil(system.registeredCombinations[.openMenuSearch])
        XCTAssertEqual(system.reservedShortcuts, [.openLauncher, .openEmojiPicker])

        current[.openMenuSearch] = customMenu
        manager.refresh()
        XCTAssertEqual(system.registeredCombinations[.openMenuSearch], customMenu)
        system.press(.openMenuSearch)
        XCTAssertEqual(actions, [.toggleMenuSearch])

        manager.launcherEnabled = false
        XCTAssertNil(system.registeredCombinations[.openMenuSearch])
    }

    func testSettingsOpenMenuSearchUnboundByDefaultLifecycle() {
        let suite = "HotkeyManagerTests.OpenMenuSearch"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())

        let initial = settings.shortcutState(for: .openMenuSearch)
        XCTAssertNil(initial.combination)
        XCTAssertFalse(initial.isCustomized)
        XCTAssertNil(settings.shortcutCombinations[.openMenuSearch])
        XCTAssertNil(defaults.object(forKey: "customShortcuts"))

        let customMenu = KeyCombination(keyCode: UInt32(kVK_ANSI_M), modifiers: UInt32(controlKey | optionKey))
        XCTAssertNil(settings.setKeyCombination(customMenu, for: .openMenuSearch))
        let bound = settings.shortcutState(for: .openMenuSearch)
        XCTAssertEqual(bound.combination, customMenu)
        XCTAssertTrue(bound.isCustomized)
        XCTAssertEqual(settings.shortcutCombinations[.openMenuSearch], customMenu)

        settings.unbindShortcut(.openMenuSearch)
        let unbound = settings.shortcutState(for: .openMenuSearch)
        XCTAssertNil(unbound.combination)
        XCTAssertFalse(unbound.isCustomized)
        XCTAssertNil(defaults.object(forKey: "customShortcuts"))

        XCTAssertNil(settings.setKeyCombination(customMenu, for: .openMenuSearch))
        XCTAssertNil(settings.resetShortcut(.openMenuSearch))
        let reset = settings.shortcutState(for: .openMenuSearch)
        XCTAssertNil(reset.combination)
        XCTAssertFalse(reset.isCustomized)
        XCTAssertNil(defaults.object(forKey: "customShortcuts"))
    }

    func testOpenFileSearchShortcutIsUnboundByDefaultAndRegistersWhenBound() {
        XCTAssertNil(HotkeyShortcut.openFileSearch.defaultCombination)
        XCTAssertNil(HotkeyShortcut.defaultCombinations[.openFileSearch])
        XCTAssertTrue(HotkeyShortcut.openFileSearch.isCustomizable)
        XCTAssertTrue(HotkeyShortcut.openFileSearch.isLauncher)

        let system = FakeHotkeySystem()
        var current = HotkeyShortcut.defaultCombinations
        let customFiles = KeyCombination(keyCode: UInt32(kVK_ANSI_F), modifiers: UInt32(controlKey | optionKey))
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api), combinations: { current })
        manager.screenshotsEnabled = false
        manager.tilingEnabled = false
        manager.clipboardHistoryEnabled = false
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }

        manager.start()
        manager.launcherEnabled = true
        XCTAssertNil(system.registeredCombinations[.openFileSearch])
        XCTAssertEqual(system.reservedShortcuts, [.openLauncher, .openEmojiPicker])

        current[.openFileSearch] = customFiles
        manager.refresh()
        XCTAssertEqual(system.registeredCombinations[.openFileSearch], customFiles)
        system.press(.openFileSearch)
        XCTAssertEqual(actions, [.toggleFileSearch])

        manager.launcherEnabled = false
        XCTAssertNil(system.registeredCombinations[.openFileSearch])
    }

    func testSettingsOpenFileSearchUnboundByDefaultLifecycle() {
        let suite = "HotkeyManagerTests.OpenFileSearch"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())

        let initial = settings.shortcutState(for: .openFileSearch)
        XCTAssertNil(initial.combination)
        XCTAssertFalse(initial.isCustomized)
        XCTAssertNil(settings.shortcutCombinations[.openFileSearch])
        XCTAssertNil(defaults.object(forKey: "customShortcuts"))

        let customFiles = KeyCombination(keyCode: UInt32(kVK_ANSI_F), modifiers: UInt32(controlKey | optionKey))
        XCTAssertNil(settings.setKeyCombination(customFiles, for: .openFileSearch))
        let bound = settings.shortcutState(for: .openFileSearch)
        XCTAssertEqual(bound.combination, customFiles)
        XCTAssertTrue(bound.isCustomized)
        XCTAssertEqual(settings.shortcutCombinations[.openFileSearch], customFiles)

        settings.unbindShortcut(.openFileSearch)
        let unbound = settings.shortcutState(for: .openFileSearch)
        XCTAssertNil(unbound.combination)
        XCTAssertFalse(unbound.isCustomized)
        XCTAssertNil(defaults.object(forKey: "customShortcuts"))

        XCTAssertNil(settings.setKeyCombination(customFiles, for: .openFileSearch))
        XCTAssertNil(settings.resetShortcut(.openFileSearch))
        let reset = settings.shortcutState(for: .openFileSearch)
        XCTAssertNil(reset.combination)
        XCTAssertFalse(reset.isCustomized)
        XCTAssertNil(defaults.object(forKey: "customShortcuts"))
    }

    func testTransientSystemLookupFailurePreservesActiveRegistrationsAndBlocksNewOnes() {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        manager.tilingEnabled = false
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }

        manager.start()
        XCTAssertEqual(system.reservedShortcuts, [.captureFullScreen, .captureArea])

        system.lookupFailure = OSStatus(memFullErr)
        manager.clipboardHistoryEnabled = true
        XCTAssertEqual(system.reservedShortcuts, [.captureFullScreen, .captureArea],
                       "already-active shortcuts stay registered during a transient lookup failure")
        system.press(.captureArea)
        XCTAssertEqual(actions, [.captureArea])

        system.lookupFailure = nil
        manager.refresh()
        XCTAssertEqual(system.reservedShortcuts, [.captureFullScreen, .captureArea, .clipboardHistory])
    }

    func testSuspendingHotkeysNotifiesDictationAvailabilityChange() {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        manager.screenshotsEnabled = false
        manager.tilingEnabled = false
        manager.dictationEnabled = true
        var changes = 0
        manager.onDictationAvailabilityChange = { changes += 1 }
        manager.start()
        defer { manager.stop() }

        changes = 0
        manager.isSuspended = true
        XCTAssertEqual(changes, 1)
        manager.isSuspended = false
        XCTAssertEqual(changes, 2)
    }
}

/// Fake of `CarbonHotkeyAPI`.
/// Contract checked against real `CarbonHotkeyAPI` in `CarbonHotkeyContractTests` (real run).
@MainActor
final class FakeHotkeySystem {
    private struct Registered {
        let id: EventHotKeyID
        let combination: KeyCombination
        let reference: EventHotKeyRef
    }

    var releaseFailures: Set<HotkeyShortcut> = []
    var lookupFailure: OSStatus?
    var handlerFailure: OSStatus?
    var eventSignature: OSType?
    var failures: [HotkeyShortcut: OSStatus] = [:]
    var conflicts: Set<HotkeyShortcut> = []
    var conflictCombinations: Set<KeyCombination> = []
    var attempts: [HotkeyShortcut: Int] = [:]
    var installedTypes: [EventTypeSpec] = []
    private var active: [HotkeyShortcut: Registered] = [:]
    private var handler: EventHandlerUPP?
    private var context: UnsafeMutableRawPointer?
    var reservedShortcuts: Set<HotkeyShortcut> { Set(active.keys) }
    var registeredCombinations: [HotkeyShortcut: KeyCombination] { active.mapValues(\.combination) }

    var api: CarbonHotkeyAPI {
        CarbonHotkeyAPI(
            copySystemHotkeys: { array in
                if let failure = self.lookupFailure { return failure }
                let combinations = Set(self.conflicts.compactMap(\.defaultCombination)).union(self.conflictCombinations)
                let bindings: [[String: Any]] = combinations.map {
                    [kHISymbolicHotKeyEnabled: true, kHISymbolicHotKeyCode: $0.keyCode,
                     kHISymbolicHotKeyModifiers: $0.modifiers]
                }
                array = Unmanaged.passRetained(bindings as CFArray)
                return noErr
            },
            register: { shortcut, combination, id, reference in
                self.attempts[shortcut, default: 0] += 1
                if let failure = self.failures[shortcut] { return failure }
                guard self.active[shortcut] == nil,
                      !self.active.values.contains(where: { $0.combination == combination }) else {
                    return OSStatus(eventHotKeyExistsErr)
                }
                let ref = EventHotKeyRef(bitPattern: Int(id.id))!
                reference = ref
                self.active[shortcut] = Registered(id: id, combination: combination, reference: ref)
                return noErr
            },
            unregister: { reference in
                guard let shortcut = self.active.first(where: { $0.value.reference == reference })?.key else {
                    return OSStatus(eventHotKeyInvalidErr)
                }
                guard !self.releaseFailures.contains(shortcut) else { return OSStatus(paramErr) }
                self.active[shortcut] = nil
                return noErr
            },
            installHandler: { handler, types, context, reference in
                if let failure = self.handlerFailure { return failure }
                self.installedTypes = types
                self.handler = handler
                self.context = context
                reference = EventHandlerRef(bitPattern: 1)!
                return noErr
            },
            removeHandler: { _ in
                self.handler = nil
                self.context = nil
                return noErr
            }
        )
    }

    var callbacks: [HotkeyShortcut: () -> Void] {
        Dictionary(uniqueKeysWithValues: active.keys.compactMap { shortcut in
            callback(shortcut, kind: UInt32(kEventHotKeyPressed)).map { (shortcut, $0) }
        })
    }

    func callback(_ shortcut: HotkeyShortcut, kind: UInt32,
                  eventClass: OSType = OSType(kEventClassKeyboard)) -> (() -> Void)? {
        guard let handler, let context else { return nil }
        guard let registration = active[shortcut] else { return nil }
        return {
            var event: EventRef?
            precondition(CreateEvent(nil, eventClass, kind,
                                     GetCurrentEventTime(), 0, &event) == noErr)
            guard let event else { preconditionFailure("No event") }
            defer { ReleaseEvent(event) }
            var id = registration.id
            if let signature = self.eventSignature { id.signature = signature }
            precondition(SetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &id) == noErr)
            _ = handler(nil, event, context)
        }
    }

    func press(_ shortcut: HotkeyShortcut) { callbacks[shortcut]?() }
}

extension HotkeyRegistrationIssue {
    init(shortcut: HotkeyShortcut, failure: HotkeyRegistrationFailure) {
        guard let combination = shortcut.defaultCombination else {
            preconditionFailure("\(shortcut) has no default combination; pass combination explicitly")
        }
        self.init(shortcut: shortcut, combination: combination, failure: failure)
    }
}
