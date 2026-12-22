import AppKit
import Carbon.HIToolbox
import Testing
@testable import Mysli

/// The screenshot shortcuts while Mysli's own status menu is open.
@MainActor
struct StatusMenuHotkeyTests {
    private let system = FakeHotkeySystem()
    private let keys = FakeLocalKeyMonitor()

    private func makeManager(
        combinations: @escaping () -> [HotkeyShortcut: KeyCombination] = { HotkeyShortcut.defaultCombinations }
    ) -> HotkeyManager {
        HotkeyManager(registrar: CarbonHotkeyRegistrar(api: system.api), combinations: combinations,
                      keyMonitor: keys.api, workspaceNotifications: NotificationCenter())
    }

    @Test func `An open menu releases only the screenshot shortcuts, and a closed menu registers them again`() {
        let manager = makeManager()
        defer { manager.stop() }
        manager.start()
        let all = system.reservedShortcuts
        var problemChanges = 0
        manager.onChange = { problemChanges += 1 }

        manager.isStatusMenuOpen = true
        #expect(system.reservedShortcuts == all.subtracting([.captureArea, .captureFullScreen]))
        #expect(keys.installed == 1)

        manager.refresh()
        #expect(system.reservedShortcuts == all.subtracting([.captureArea, .captureFullScreen]),
                "the timer refresh keeps them released")

        manager.isStatusMenuOpen = false
        #expect(system.reservedShortcuts == all)
        #expect(keys.installed == 0)
        #expect(system.attempts[.tileLeft] == 1)
        #expect(manager.issues.isEmpty)
        #expect(problemChanges == 0)
    }

    @Test func `A screenshot key press in the open menu runs its action one time and stops there`() throws {
        var current = HotkeyShortcut.defaultCombinations
        current[.captureArea] = KeyCombination(keyCode: UInt32(kVK_ANSI_4), modifiers: UInt32(controlKey | cmdKey))
        let manager = makeManager(combinations: { current })
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }
        manager.start()
        let pressBeforeOpen = try #require(system.callbacks[.captureArea])
        manager.isStatusMenuOpen = true

        #expect(try keys.press(kVK_ANSI_4, [.control, .command]) == .stopped)
        #expect(actions == [.captureArea])
        #expect(try keys.press(kVK_ANSI_3, [.command, .shift, .capsLock]) == .stopped)
        #expect(actions == [.captureArea, .captureFullScreen])

        manager.isStatusMenuOpen = false
        pressBeforeOpen()
        #expect(actions == [.captureArea, .captureFullScreen], "a late Carbon event of the same press does nothing")
        system.press(.captureArea)
        #expect(actions == [.captureArea, .captureFullScreen, .captureArea])
    }

    @Test func `Other keys, extra modifiers, and repeats go on to the menu`() throws {
        let manager = makeManager()
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }
        manager.start()
        manager.isStatusMenuOpen = true

        #expect(try keys.press(kVK_ANSI_5, [.command, .shift]) == .passedOn)
        #expect(try keys.press(kVK_ANSI_4, [.command]) == .passedOn)
        #expect(try keys.press(kVK_ANSI_4, [.command, .shift, .option]) == .passedOn)
        #expect(try keys.press(kVK_ANSI_4, [.command, .shift], isRepeat: true) == .passedOn)
        #expect(try keys.press(kVK_LeftArrow, [.control, .option]) == .passedOn)
        #expect(actions.isEmpty)
    }

    @Test func `Nothing is released while Screenshots is off or its shortcuts are unbound`() {
        let off = makeManager()
        off.screenshotsEnabled = false
        off.start()
        let reserved = system.reservedShortcuts
        off.isStatusMenuOpen = true
        #expect(system.reservedShortcuts == reserved)
        #expect(keys.installed == 0)
        off.stop()

        var current = HotkeyShortcut.defaultCombinations
        current[.captureArea] = nil
        current[.captureFullScreen] = nil
        let unbound = makeManager(combinations: { current })
        defer { unbound.stop() }
        unbound.start()
        unbound.isStatusMenuOpen = true
        #expect(system.reservedShortcuts == reserved)
        #expect(keys.installed == 0)
    }

    @Test func `A shortcut that another app takes while the menu is open is reported when the menu closes`() {
        let manager = makeManager()
        defer { manager.stop() }
        manager.start()
        manager.isStatusMenuOpen = true
        system.failures[.captureArea] = OSStatus(eventHotKeyExistsErr)
        manager.refresh()
        #expect(manager.issues.isEmpty)

        manager.isStatusMenuOpen = false
        #expect(manager.issues == [.init(shortcut: .captureArea, failure: .registrationFailed(OSStatus(eventHotKeyExistsErr)))])
        #expect(system.reservedShortcuts.contains(.captureFullScreen))
    }

    @Test func `A menu that opens again without a close, and a quit while it is open, leave no monitor`() {
        let manager = makeManager()
        manager.start()
        manager.isStatusMenuOpen = true
        manager.isStatusMenuOpen = true
        #expect(keys.installed == 1)

        manager.stop()
        #expect(keys.installed == 0)
        manager.isStatusMenuOpen = false
        #expect(system.reservedShortcuts.isEmpty)
    }

    @Test func `A shortcut that macOS could not check stays registered, because it could not come back`() {
        let manager = makeManager()
        defer { manager.stop() }
        manager.start()
        let all = system.reservedShortcuts
        system.lookupFailure = OSStatus(memFullErr)
        manager.isStatusMenuOpen = true
        #expect(system.reservedShortcuts == all)
        #expect(keys.installed == 0)
    }

    @Test func `Shortcuts that come back while the menu is open go to the monitor`() throws {
        let manager = makeManager()
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }
        manager.start()
        manager.isStatusMenuOpen = true
        manager.isSuspended = true
        #expect(keys.installed == 0)

        manager.isSuspended = false
        #expect(system.reservedShortcuts.isDisjoint(with: [.captureArea, .captureFullScreen]))
        #expect(try keys.press(kVK_ANSI_4, [.command, .shift]) == .stopped)
        #expect(actions == [.captureArea])
    }
}

/// Fake of `LocalKeyMonitorAPI`. In a real run on macOS 27.3 (2026-12-22), a local monitor got a key press at once
/// while the app's own menu was open, but only for keys that are not a registered hotkey. The effect of nil from
/// the handler is from the Apple documentation. A repeat inside an open menu is not verified.
@MainActor
private final class FakeLocalKeyMonitor {
    enum Outcome { case stopped, passedOn }

    private var handlers: [Int: (NSEvent) -> NSEvent?] = [:]
    private var nextToken = 0
    var installed: Int { handlers.count }

    var api: LocalKeyMonitorAPI {
        LocalKeyMonitorAPI(
            install: { handler in
                self.nextToken += 1
                self.handlers[self.nextToken] = handler
                return self.nextToken
            },
            remove: { token in
                guard let token = token as? Int else { return }
                self.handlers[token] = nil
            }
        )
    }

    func press(_ keyCode: Int, _ modifiers: NSEvent.ModifierFlags, isRepeat: Bool = false) throws -> Outcome {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: isRepeat, keyCode: UInt16(keyCode)))
        for handler in handlers.values where handler(event) == nil { return .stopped }
        return .passedOn
    }
}
