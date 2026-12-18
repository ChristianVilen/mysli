import XCTest
@testable import Mysli

@MainActor
final class DictationKeyInputTests: XCTestCase {
    func testCarbonConflictSurvivesCleanupAndClearsOnRetryModeChangeAndDisable() throws {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        manager.screenshotsEnabled = false
        manager.tilingEnabled = false
        manager.start()
        defer { manager.stop() }
        let keys = SystemDictationKeyInput(manager: manager, source: FakeFnSource(), mode: .carbon)
        system.failures[.dictation] = -50
        XCTAssertThrowsError(try keys.start { _ in XCTFail("Failed input delivered an event") })
        XCTAssertEqual(keys.registrationIssues(enabled: true), [.init(shortcut: .dictation, failure: .registrationFailed(-50))])
        keys.stop()
        XCTAssertEqual(keys.registrationIssues(enabled: true), [.init(shortcut: .dictation, failure: .registrationFailed(-50))])
        XCTAssertTrue(system.reservedShortcuts.isEmpty)
        XCTAssertNil(manager.onDictation)
        XCTAssertNil(manager.onDictationAvailabilityChange)
        system.failures = [:]
        try keys.start { _ in }
        XCTAssertEqual(keys.registrationIssues(enabled: true), [])
        XCTAssertEqual(system.reservedShortcuts, [.dictation])
        keys.stop()
        system.conflicts.insert(.dictation)
        XCTAssertThrowsError(try keys.start { _ in })
        XCTAssertEqual(keys.registrationIssues(enabled: true), [.init(shortcut: .dictation, failure: .systemConflict)])
        keys.configure(mode: .fn)
        XCTAssertEqual(keys.registrationIssues(enabled: true), [])
        keys.configure(mode: .carbon)
        XCTAssertThrowsError(try keys.start { _ in })
        keys.stop()
        XCTAssertEqual(keys.registrationIssues(enabled: false), [])
    }

    func testCarbonEscapeLifecycleFailureAndModeChange() throws {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        manager.screenshotsEnabled = false
        manager.tilingEnabled = false
        manager.start()
        defer { manager.stop() }
        let source = FakeFnSource()
        let keys = SystemDictationKeyInput(manager: manager, source: source, mode: .carbon)
        var events: [DictationKeyEvent] = []
        try keys.start { events.append($0) }
        XCTAssertEqual(system.reservedShortcuts, [.dictation])
        system.failures[.dictationEscape] = -50
        XCTAssertThrowsError(try keys.setCancellable(true))
        XCTAssertEqual(keys.registrationIssues(enabled: true), [.init(shortcut: .dictationEscape, failure: .registrationFailed(-50))])
        XCTAssertEqual(system.reservedShortcuts, [.dictation])
        system.failures = [:]
        try keys.setCancellable(true)
        XCTAssertEqual(keys.registrationIssues(enabled: true), [])
        system.press(.dictationEscape)
        XCTAssertEqual(system.reservedShortcuts, [.dictation, .dictationEscape])
        try keys.setCancellable(false)
        XCTAssertEqual(system.reservedShortcuts, [.dictation])
        try keys.setCancellable(true)
        keys.configure(mode: .fn)
        XCTAssertEqual(system.reservedShortcuts, [])
        XCTAssertEqual(events, [.cancelled])
        try keys.start { events.append($0) }
        source.send(.flagsChanged(keyCode: 63, fn: true))
        keys.stop()
        XCTAssertEqual(events, [.cancelled, .pressed])
    }

    func testCarbonLossCancelsWorkAndUnregistersEscape() throws {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        manager.start()
        defer { manager.stop() }
        let keys = SystemDictationKeyInput(manager: manager, source: FakeFnSource(), mode: .carbon)
        var events: [DictationKeyEvent] = []
        try keys.start { events.append($0) }
        try keys.setCancellable(true)
        manager.stop()
        XCTAssertEqual(events, [.unavailable])
        XCTAssertFalse(system.reservedShortcuts.contains(.dictationEscape))
    }
    func testFnRequiresPhysicalPressAndCancelsChordsUntilRelease() throws {
        let source = FakeFnSource()
        let keys = SystemDictationKeyInput(manager: HotkeyManager(), source: source)
        var events: [DictationKeyEvent] = []
        try keys.start { events.append($0) }
        source.send(.keyDown(123))
        source.send(.flagsChanged(keyCode: 123, fn: true))
        source.send(.flagsChanged(keyCode: 63, fn: true))
        source.send(.flagsChanged(keyCode: 63, fn: true))
        source.send(.keyDown(123))
        source.send(.flagsChanged(keyCode: 63, fn: true))
        source.send(.flagsChanged(keyCode: 63, fn: false))
        source.send(.flagsChanged(keyCode: 63, fn: true))
        source.send(.flagsChanged(keyCode: 63, fn: false))
        XCTAssertEqual(events, [.pressed, .cancelled, .pressed, .released])
    }

    func testFunctionRowAndOtherModifierCancelAndEscapeWorksAfterRelease() throws {
        let source = FakeFnSource()
        let keys = SystemDictationKeyInput(manager: HotkeyManager(), source: source)
        var events: [DictationKeyEvent] = []
        try keys.start { events.append($0) }
        for event in [FnKeyEvent.keyDown(96), .flagsChanged(keyCode: 96, fn: true)] { source.send(event) }
        source.send(.flagsChanged(keyCode: 63, fn: true))
        source.send(.keyDown(96))
        source.send(.flagsChanged(keyCode: 63, fn: false))
        source.send(.flagsChanged(keyCode: 63, fn: true))
        source.send(.flagsChanged(keyCode: 56, fn: true))
        source.send(.flagsChanged(keyCode: 63, fn: false))
        source.send(.flagsChanged(keyCode: 63, fn: true))
        source.send(.flagsChanged(keyCode: 63, fn: false))
        try keys.setCancellable(true)
        source.send(.keyDown(53))
        XCTAssertEqual(events, [.pressed, .cancelled, .pressed, .cancelled, .pressed, .released, .cancelled])
    }

    func testInterruptedTapCancelsAHoldAndKeepsListening() throws {
        let source = FakeFnSource()
        let keys = SystemDictationKeyInput(manager: HotkeyManager(), source: source)
        var events: [DictationKeyEvent] = []
        try keys.start { events.append($0) }
        source.send(.interrupted(fnHeld: false))
        source.send(.flagsChanged(keyCode: 63, fn: true))
        source.send(.interrupted(fnHeld: true))
        source.send(.flagsChanged(keyCode: 63, fn: false))
        source.send(.flagsChanged(keyCode: 63, fn: true))
        XCTAssertEqual(events, [.pressed, .cancelled, .pressed])
        XCTAssertNil(keys.failure)
        keys.stop()
    }

    func testInterruptedTapWhenFnWasReleasedResetsHoldSoNextPressIsNotSwallowed() throws {
        let source = FakeFnSource()
        let keys = SystemDictationKeyInput(manager: HotkeyManager(), source: source)
        var events: [DictationKeyEvent] = []
        try keys.start { events.append($0) }

        // Fn released while tap was disabled during an active hold.
        source.send(.flagsChanged(keyCode: 63, fn: true))
        source.send(.interrupted(fnHeld: false))
        source.send(.flagsChanged(keyCode: 63, fn: true))
        source.send(.flagsChanged(keyCode: 63, fn: false))
        XCTAssertEqual(events, [.pressed, .cancelled, .pressed, .released])

        // Fn released while tap was disabled after a chord already moved hold to .cancelled.
        events = []
        source.send(.flagsChanged(keyCode: 63, fn: true))
        source.send(.keyDown(0))
        source.send(.interrupted(fnHeld: false))
        source.send(.flagsChanged(keyCode: 63, fn: true))
        source.send(.flagsChanged(keyCode: 63, fn: false))
        XCTAssertEqual(events, [.pressed, .cancelled, .pressed, .released])
        keys.stop()
    }

    func testFnPressWhileAnotherModifierIsHeldIsIgnoredUntilFnReleases() throws {
        let source = FakeFnSource()
        let keys = SystemDictationKeyInput(manager: HotkeyManager(), source: source)
        var events: [DictationKeyEvent] = []
        try keys.start { events.append($0) }

        // Shift held before Fn (for example Shift+Fn+DownArrow).
        source.send(.flagsChanged(keyCode: 56, fn: false, hasOtherModifiers: true))
        source.send(.flagsChanged(keyCode: 63, fn: true, hasOtherModifiers: true))
        source.send(.keyDown(125))
        // Releasing Shift while Fn is still down must not trigger a late press.
        source.send(.flagsChanged(keyCode: 56, fn: true, hasOtherModifiers: false))
        source.send(.flagsChanged(keyCode: 63, fn: true, hasOtherModifiers: false))
        source.send(.flagsChanged(keyCode: 63, fn: false, hasOtherModifiers: false))
        XCTAssertEqual(events, [])

        // Subsequent clean Fn press works normally.
        source.send(.flagsChanged(keyCode: 63, fn: true))
        source.send(.flagsChanged(keyCode: 63, fn: false))
        XCTAssertEqual(events, [.pressed, .released])
        keys.stop()
    }

    func testKeyDownTapStaysDisabledWhenIdleAndEnablesOnlyDuringHoldOrCancellableWork() throws {
        let source = FakeFnSource()
        let keys = SystemDictationKeyInput(manager: HotkeyManager(), source: source)
        var events: [DictationKeyEvent] = []
        try keys.start { events.append($0) }
        XCTAssertFalse(source.keyDownEnabled)

        source.send(.flagsChanged(keyCode: 63, fn: true))
        XCTAssertTrue(source.keyDownEnabled)

        source.send(.flagsChanged(keyCode: 63, fn: false))
        XCTAssertFalse(source.keyDownEnabled)

        try keys.setCancellable(true)
        XCTAssertTrue(source.keyDownEnabled)
        source.send(.keyDown(53))
        try keys.setCancellable(false)
        XCTAssertFalse(source.keyDownEnabled)
        source.send(.keyDown(53))

        XCTAssertEqual(events, [.pressed, .released, .cancelled])
        keys.stop()
        XCTAssertFalse(source.keyDownEnabled)
    }

    func testStopAndSourceFailureRejectStaleCallbacks() throws {
        let source = FakeFnSource()
        let keys = SystemDictationKeyInput(manager: HotkeyManager(), source: source)
        var events: [DictationKeyEvent] = []
        try keys.start { events.append($0) }
        let stale = source.receive!
        source.send(.flagsChanged(keyCode: 63, fn: true))
        source.send(.lost)
        XCTAssertThrowsError(try keys.setCancellable(true))
        stale(.flagsChanged(keyCode: 63, fn: false))
        try keys.start { events.append($0) }
        source.send(.flagsChanged(keyCode: 63, fn: true))
        keys.stop()
        stale(.flagsChanged(keyCode: 63, fn: true))
        XCTAssertEqual(events, [.pressed, .unavailable, .pressed])
    }

    func testStartFailsWithoutPermissionAndWorksOnceItIsGranted() throws {
        let source = FakeFnSource()
        source.isAvailable = false
        let keys = SystemDictationKeyInput(manager: HotkeyManager(), source: source)
        XCTAssertThrowsError(try keys.start { _ in })
        XCTAssertFalse(keys.isAvailable)
        source.isAvailable = true
        try keys.start { _ in }
        XCTAssertTrue(keys.isAvailable)
        keys.stop()
    }

    func testSourceCreationFailureAndModeChangeInvalidateCallbacks() throws {
        let source = FakeFnSource()
        source.fails = true
        let keys = SystemDictationKeyInput(manager: HotkeyManager(), source: source)
        XCTAssertThrowsError(try keys.start { _ in })
        XCTAssertEqual(keys.failure, .source)
        source.fails = false
        var events: [DictationKeyEvent] = []
        try keys.start { events.append($0) }
        let stale = source.receive!
        source.send(.flagsChanged(keyCode: 63, fn: true))
        keys.configure(mode: .carbon)
        XCTAssertNil(source.receive)
        stale(.flagsChanged(keyCode: 63, fn: true))
        XCTAssertEqual(events, [.pressed])
    }
}

@MainActor
final class FakeFnSource: FnEventSource {
    var isAvailable = true
    var fails = false
    private(set) var keyDownEnabled = false
    var receive: ((FnKeyEvent) -> Void)?
    func start(_ receive: @escaping (FnKeyEvent) -> Void) throws {
        if fails { throw DictationKeyFailure.source }
        keyDownEnabled = false
        self.receive = receive
    }
    func setKeyDownEnabled(_ enabled: Bool) { keyDownEnabled = enabled }
    func stop() {
        receive = nil
        keyDownEnabled = false
    }
    func send(_ event: FnKeyEvent) {
        if case .keyDown = event, !keyDownEnabled { return }
        receive?(event)
    }
}
