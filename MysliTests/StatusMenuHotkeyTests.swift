import AppKit
import Carbon.HIToolbox
import Testing
@testable import Mysli

/// The shortcuts of the menu rows while Mysli's own status menu is open.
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

    @Test func `An open menu releases only the shortcuts of its rows, and a closed menu registers them again`() {
        let manager = makeManager()
        defer { manager.stop() }
        manager.clipboardHistoryEnabled = true
        manager.launcherEnabled = true
        manager.start()
        let all = system.reservedShortcuts
        let kept = all.subtracting([.captureArea, .captureFullScreen, .clipboardHistory, .openLauncher])
        var problemChanges = 0
        manager.onChange = { problemChanges += 1 }

        manager.isStatusMenuOpen = true
        #expect(system.reservedShortcuts == kept)
        #expect(keys.installed == 1)

        manager.refresh()
        #expect(system.reservedShortcuts == kept, "the timer refresh keeps them released")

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

    @Test func `Other keys, their repeats, and extra modifiers go on to the menu`() throws {
        let manager = makeManager()
        defer { manager.stop() }
        var actions: [HotkeyAction] = []
        manager.onAction = { actions.append($0) }
        manager.start()
        manager.isStatusMenuOpen = true

        #expect(try keys.press(kVK_ANSI_5, [.command, .shift]) == .passedOn)
        #expect(try keys.press(kVK_ANSI_4, [.command]) == .passedOn)
        #expect(try keys.press(kVK_ANSI_4, [.command, .shift, .option]) == .passedOn)
        #expect(try keys.press(kVK_ANSI_5, [.command, .shift], isRepeat: true) == .passedOn)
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

    @Test(arguments: [HotkeyShortcut.captureArea, .captureFullScreen, .clipboardHistory, .openLauncher])
    func `One key press in the open menu starts exactly one action`(shortcut: HotkeyShortcut) throws {
        let combination = try #require(shortcut.defaultCombination)
        let open = OpenMenu(manager: makeManager(), keys: keys, system: system)
        defer { open.close() }
        try open.press(combination)
        #expect(open.started == [shortcut], "\(open.started)")
        for _ in 0..<3 { try open.press(combination, isRepeat: true) }
        #expect(open.started == [shortcut], "a held key starts nothing more: \(open.started)")
    }

    @Test func `A shortcut that the user changed starts one action, and its old keys start none`() throws {
        var current = HotkeyShortcut.defaultCombinations
        let old = try #require(current[.captureArea])
        let custom = KeyCombination(keyCode: UInt32(kVK_ANSI_4), modifiers: UInt32(controlKey | cmdKey))
        current[.captureArea] = custom
        let open = OpenMenu(manager: makeManager(combinations: { current }), keys: keys, system: system, combinations: current)
        defer { open.close() }
        try open.press(custom)
        try open.press(custom, isRepeat: true)
        try open.press(old)
        #expect(open.started == [.captureArea], "\(open.started)")
    }

    @Test func `A shortcut that macOS does not release, or that stays registered, never starts two actions`() throws {
        let combination = try #require(HotkeyShortcut.captureArea.defaultCombination)
        system.releaseFailures = [.captureArea]
        let refused = OpenMenu(manager: makeManager(), keys: keys, system: system)
        refused.registeredKeysArrive = true
        try refused.press(combination)
        try refused.press(combination, isRepeat: true)
        #expect(refused.started == [.captureArea], "\(refused.started)")
        system.releaseFailures = []
        refused.close()

        let unchecked = OpenMenu(manager: makeManager(), keys: keys, system: system) {
            system.lookupFailure = OSStatus(memFullErr)
        }
        defer { unchecked.close() }
        #expect(keys.installed == 0)
        try unchecked.press(combination)
        #expect(unchecked.started.isEmpty)
        unchecked.registeredKeysArrive = true
        try unchecked.press(combination)
        try unchecked.press(combination, isRepeat: true)
        #expect(unchecked.started == [.captureArea], "\(unchecked.started)")
    }
}

/// The real menu with the real `HotkeyManager`, and every action that a key press starts through one or the other.
/// A key goes to the local monitor first, and to the menu when the monitor passes it on (Apple documentation of
/// `addLocalMonitorForEvents`). A row that a key starts closes the menu, as a click does (not verified).
@MainActor
private final class OpenMenu {
    /// In a real run on macOS 27.3 (2026-12-22), nothing in the app got the key of a registered hotkey while the
    /// menu was open. A hotkey that macOS refused to release is not verified, so its test also takes the worst case.
    var registeredKeysArrive = false
    private let manager: HotkeyManager
    private let keys: FakeLocalKeyMonitor
    private let system: FakeHotkeySystem
    private var statusMenu: StatusMenu!
    private(set) var started: [HotkeyShortcut] = []

    init(manager: HotkeyManager, keys: FakeLocalKeyMonitor, system: FakeHotkeySystem,
         combinations: [HotkeyShortcut: KeyCombination] = HotkeyShortcut.defaultCombinations,
         beforeOpening: () -> Void = {}) {
        self.manager = manager
        self.keys = keys
        self.system = system
        manager.clipboardHistoryEnabled = true
        manager.launcherEnabled = true
        statusMenu = StatusMenu(sections: [ToolsMenuSection(isOn: { _ in true }, combinations: { combinations },
                                                            start: { [unowned self] in
            started.append($0)
            close()
        })])
        manager.onAction = { [unowned self] action in
            started += HotkeyShortcut.allCases.filter { if case .action(action) = $0.binding { true } else { false } }
        }
        statusMenu.onMenuWillOpen = { manager.isStatusMenuOpen = true }
        statusMenu.onMenuDidClose = { manager.isStatusMenuOpen = false }
        manager.start()
        beforeOpening()
        statusMenu.menuWillOpen(statusMenu.menu)
    }

    func press(_ combination: KeyCombination, isRepeat: Bool = false) throws {
        guard statusMenu.isOpen,
              registeredKeysArrive || !system.registeredCombinations.values.contains(combination) else { return }
        let (outcome, event) = try keys.send(Int(combination.keyCode), combination.modifierFlags, isRepeat: isRepeat)
        if outcome == .passedOn { statusMenu.menu.performKeyEquivalent(with: event) }
    }

    func close() {
        guard statusMenu.isOpen else { return }
        statusMenu.menuDidClose(statusMenu.menu)
        manager.stop()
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
        try send(keyCode, modifiers, isRepeat: isRepeat).0
    }

    func send(_ keyCode: Int, _ modifiers: NSEvent.ModifierFlags, isRepeat: Bool = false) throws -> (Outcome, NSEvent) {
        let characters = KeyCombination(keyCode: UInt32(keyCode), modifiers: 0).menuKeyEquivalent ?? ""
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: isRepeat, keyCode: UInt16(keyCode)))
        for handler in handlers.values where handler(event) == nil { return (.stopped, event) }
        return (.passedOn, event)
    }
}
