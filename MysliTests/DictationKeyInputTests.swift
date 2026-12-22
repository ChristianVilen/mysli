import os
import XCTest
@testable import Mysli

@MainActor
final class DictationKeyInputTests: XCTestCase {
    func testAConflictAtStartIsReportedUntilItClearsAndThenTheKeyWorks() throws {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        manager.screenshotsEnabled = false
        manager.tilingEnabled = false
        manager.start()
        defer { manager.stop() }
        let keys = SystemDictationKeyInput(manager: manager, source: FakeFnSource(), mode: .carbon)
        for failure in [HotkeyRegistrationFailure.registrationFailed(-50), .systemConflict] {
            var events: [DictationKeyEvent] = []
            if failure == .systemConflict { system.conflicts.insert(.dictation) } else { system.failures[.dictation] = -50 }
            try keys.start { events.append($0) }
            XCTAssertEqual(manager.issues, [.init(shortcut: .dictation, failure: failure)])
            XCTAssertFalse(keys.isAvailable)
            system.failures = [:]
            system.conflicts = []
            manager.refresh()
            XCTAssertEqual(manager.issues, [])
            system.press(.dictation)
            XCTAssertEqual(events, [.paused, .resumed, .pressed])
            keys.stop()
            XCTAssertTrue(system.reservedShortcuts.isEmpty)
            XCTAssertNil(manager.onDictation)
            XCTAssertNil(manager.onDictationAvailabilityChange)
        }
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

    func testShortcutRecordingCancelsAHeldKeyAndKeepsTheInput() throws {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        manager.start()
        defer { manager.stop() }
        let keys = SystemDictationKeyInput(manager: manager, source: FakeFnSource(), mode: .carbon)
        var events: [DictationKeyEvent] = []
        try keys.start { events.append($0) }
        system.press(.dictation)
        manager.isSuspended = true
        XCTAssertTrue(system.reservedShortcuts.isEmpty)
        manager.isSuspended = false
        system.press(.dictation)
        XCTAssertEqual(events, [.pressed, .cancelled, .pressed])
    }

    func testAShortRegistrationFailureAfterWakeRecoversWithoutANewStart() throws {
        let system = FakeHotkeySystem()
        let notifications = NotificationCenter()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api), workspaceNotifications: notifications)
        manager.start()
        defer { manager.stop() }
        let keys = SystemDictationKeyInput(manager: manager, source: FakeFnSource(), mode: .carbon)
        var events: [DictationKeyEvent] = []
        try keys.start { events.append($0) }
        system.failures[.dictation] = -50
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertFalse(keys.isAvailable)
        system.failures = [:]
        manager.refresh()
        XCTAssertTrue(keys.isAvailable)
        system.press(.dictation)
        XCTAssertEqual(events.last, .pressed)
    }

    func testAFailedConflictCheckKeepsARegisteredKeyWorking() throws {
        let system = FakeHotkeySystem()
        let manager = HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api))
        manager.start()
        defer { manager.stop() }
        let keys = SystemDictationKeyInput(manager: manager, source: FakeFnSource(), mode: .carbon)
        var events: [DictationKeyEvent] = []
        try keys.start { events.append($0) }
        system.lookupFailure = -108
        manager.refresh()
        system.press(.dictation)
        XCTAssertEqual(events, [.pressed])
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

    func testPassiveFnEventSourceInterpretsTapDisabledAndModifierFlags() {
        XCTAssertEqual(
            PassiveFnEventSource.interpret(.tapDisabledByTimeout, keyCode: 0, flags: [], isFnHeld: { true }),
            .reenableAndDeliver(.interrupted(fnHeld: true))
        )
        XCTAssertEqual(
            PassiveFnEventSource.interpret(.tapDisabledByUserInput, keyCode: 0, flags: [], isFnHeld: { false }),
            .reenableAndDeliver(.interrupted(fnHeld: false))
        )
        XCTAssertEqual(
            PassiveFnEventSource.interpret(.flagsChanged, keyCode: 63, flags: [.maskSecondaryFn], isFnHeld: { true }),
            .deliver(.flagsChanged(keyCode: 63, fn: true, hasOtherModifiers: false))
        )
        XCTAssertEqual(
            PassiveFnEventSource.interpret(.flagsChanged, keyCode: 63, flags: [.maskSecondaryFn, .maskShift], isFnHeld: { true }),
            .deliver(.flagsChanged(keyCode: 63, fn: true, hasOtherModifiers: true))
        )
        XCTAssertEqual(
            PassiveFnEventSource.interpret(.keyDown, keyCode: 53, flags: [], isFnHeld: { false }),
            .deliver(.keyDown(53))
        )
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

    func testLogsStartFailureReadyLostAndRateLimitedInterruptions() throws {
        let recorded = OSAllocatedUnfairLock(initialState: [(LogLevel, String)]())
        let log = Log(category: "dictation", output: LogOutput(unified: { line in
            recorded.withLock { $0.append((line.level, line.message)) }
        }))
        var clock: TimeInterval = 100
        let source = FakeFnSource()
        source.isAvailable = false
        let keys = SystemDictationKeyInput(manager: HotkeyManager(), source: source, mode: .fn, log: log, now: { clock })

        XCTAssertThrowsError(try keys.start { _ in })
        var lines = recorded.withLock { $0 }
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].0, .error)
        XCTAssertEqual(lines[0].1, "Dictation key input failed: mode=fn, reason=permission")

        source.isAvailable = true
        try keys.start { _ in }
        lines = recorded.withLock { $0 }
        XCTAssertEqual(lines.last?.0, .notice)
        XCTAssertEqual(lines.last?.1, "Dictation key input ready: mode=fn")

        // First interruption logs immediately.
        source.send(.interrupted(fnHeld: false))
        lines = recorded.withLock { $0 }
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[2].0, .notice)
        XCTAssertEqual(lines[2].1, "Fn event tap interrupted: fnHeld=false")

        // Rapid burst emits one error at count=10 and suppresses the rest inside the 10 s window.
        for _ in 0..<19 {
            clock += 0.05
            source.send(.interrupted(fnHeld: true))
        }
        lines = recorded.withLock { $0 }
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines[3].0, .error)
        XCTAssertEqual(lines[3].1, "Fn event tap interrupted repeatedly: count=10, fnHeld=true")

        // After the rate-limit interval passes, the next interruption emits the summary count.
        clock += 12
        source.send(.interrupted(fnHeld: false))
        lines = recorded.withLock { $0 }
        XCTAssertEqual(lines.count, 5)
        XCTAssertEqual(lines[4].0, .notice)
        XCTAssertEqual(lines[4].1, "Fn event tap interrupted: fnHeld=false, repeated=20 in 13 s")

        // Tap invalidation logs loss with mode and reason.
        source.send(.lost)
        lines = recorded.withLock { $0 }
        XCTAssertEqual(lines.count, 6)
        XCTAssertEqual(lines[5].0, .error)
        XCTAssertEqual(lines[5].1, "Dictation key input lost: mode=fn, reason=source")
    }
}

@MainActor
final class FakeFnSource: FnEventSource {
    var isAvailable = true
    var fails = false
    var receive: ((FnKeyEvent) -> Void)?
    func start(_ receive: @escaping (FnKeyEvent) -> Void) throws {
        if fails { throw DictationKeyFailure.source }
        self.receive = receive
    }
    func stop() { receive = nil }
    func send(_ event: FnKeyEvent) { receive?(event) }
}
