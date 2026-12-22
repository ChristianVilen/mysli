import Cocoa
import Carbon.HIToolbox

/// Owns registration state, including keys macOS has not yet released.
@MainActor
final class CarbonHotkeyRegistrar {
    private struct Registration {
        enum State { case active, pendingRelease }
        let id: UInt32
        let combination: KeyCombination
        let reference: EventHotKeyRef
        var state = State.active
    }

    private static let signature: OSType = 0x4D79736C // "Mysl"
    private let api: CarbonHotkeyAPI
    private var nextID: UInt32 = 0
    private var handler: EventHandlerRef?
    private var registrations: [HotkeyShortcut: Registration] = [:]
    var onAction: ((HotkeyAction) -> Void)?
    var onDictation: ((DictationKeyEvent) -> Void)?

    init(api: CarbonHotkeyAPI = CarbonHotkeyAPI()) { self.api = api }

    isolated deinit { stop() }

    func reconcile(desired: Set<HotkeyShortcut>) -> [HotkeyRegistrationIssue] {
        reconcile(desired: Dictionary(uniqueKeysWithValues: desired.compactMap { shortcut in
            shortcut.defaultCombination.map { (shortcut, $0) }
        }))
    }

    func reconcile(desired: [HotkeyShortcut: KeyCombination]) -> [HotkeyRegistrationIssue] {
        var failures: [HotkeyShortcut: (combination: KeyCombination, failure: HotkeyRegistrationFailure)] =
            systemIssues(for: desired).mapValues { (combination: $0.combination, failure: $0.failure) }
        // Preserve already-working registrations on a transient CopySymbolicHotKeys error;
        // only block brand-new registrations when the lookup fails.
        let available = desired.filter { shortcut, combination in
            guard let issue = failures[shortcut] else { return true }
            if case .systemLookupFailed = issue.failure,
               let active = registrations[shortcut],
               active.state == .active,
               active.combination == combination {
                return true
            }
            return false
        }
        for shortcut in HotkeyShortcut.allCases {
            if let registration = registrations[shortcut],
               registration.state == .pendingRelease || available[shortcut] != registration.combination {
                // Invalidate dispatch before attempting release, even if the OS refuses.
                registrations[shortcut]?.state = .pendingRelease
                let status = api.unregister(registration.reference)
                if status == noErr || status == eventHotKeyInvalidErr {
                    registrations[shortcut] = nil
                } else {
                    failures[shortcut] = (registration.combination, .releaseFailed(status))
                }
            }
            if let combination = available[shortcut], registrations[shortcut] == nil,
               let failure = register(shortcut, combination: combination) {
                failures[shortcut] = (combination, failure)
            }
        }
        return HotkeyShortcut.allCases.compactMap { shortcut in
            failures[shortcut].map { .init(shortcut: shortcut, combination: $0.combination, failure: $0.failure) }
        }
    }

    /// True while macOS sends the events of this shortcut, also when the last conflict check failed.
    func isRegistered(_ shortcut: HotkeyShortcut) -> Bool { registrations[shortcut]?.state == .active }

    func systemConflicts(for desired: [HotkeyShortcut: KeyCombination]) -> Set<HotkeyShortcut> {
        Set(systemIssues(for: desired).filter { $0.value.failure == .systemConflict }.keys)
    }

    @discardableResult
    func stop() -> [HotkeyRegistrationIssue] {
        let issues = reconcile(desired: [:])
        if let handler {
            _ = api.removeHandler(handler)
            self.handler = nil
        }
        return issues
    }

    // RegisterEventHotKey succeeds even when an enabled macOS shortcut uses the same keys, so only
    // this list shows a conflict. A failed lookup blocks registration instead of registering blindly.
    // Exception: macOS always lists Control+Command+Space (Edit ▸ Emoji & Symbols) as enabled with
    // no Keyboard Settings toggle to disable it; openEmojiPicker intentionally takes it over.
    private func systemIssues(for desired: [HotkeyShortcut: KeyCombination]) -> [HotkeyShortcut: (combination: KeyCombination, failure: HotkeyRegistrationFailure)] {
        let checked = desired.filter { !($0.key == .openEmojiPicker && $0.key.defaultCombination == $0.value) }
        guard !checked.isEmpty else { return [:] }
        var array: Unmanaged<CFArray>?
        let status = api.copySystemHotkeys(&array)
        guard status == noErr, let bindings = array?.takeRetainedValue() as? [[String: Any]] else {
            let error = status == noErr ? OSStatus(paramErr) : status
            return checked.mapValues { ($0, .systemLookupFailed(error)) }
        }
        var issues: [HotkeyShortcut: (combination: KeyCombination, failure: HotkeyRegistrationFailure)] = [:]
        for (shortcut, combination) in checked {
            if bindings.contains(where: {
                ($0[kHISymbolicHotKeyEnabled] as? Bool) == true &&
                ($0[kHISymbolicHotKeyCode] as? NSNumber)?.uint32Value == combination.keyCode &&
                ($0[kHISymbolicHotKeyModifiers] as? NSNumber)?.uint32Value == combination.modifiers
            }) {
                issues[shortcut] = (combination, .systemConflict)
            }
        }
        return issues
    }

    private func register(_ shortcut: HotkeyShortcut, combination: KeyCombination) -> HotkeyRegistrationFailure? {
        let handlerStatus = installHandler()
        guard handlerStatus == noErr else { return .registrationFailed(handlerStatus) }
        // Never reuse an ID: an event from a removed registration may still be queued.
        guard nextID < UInt32.max else { return .registrationFailed(OSStatus(eventInternalErr)) }
        nextID += 1
        var reference: EventHotKeyRef?
        let status = api.register(shortcut, combination, EventHotKeyID(signature: Self.signature, id: nextID), &reference)
        guard status == noErr, let reference else {
            return .registrationFailed(status == noErr ? OSStatus(eventInternalErr) : status)
        }
        registrations[shortcut] = Registration(id: nextID, combination: combination, reference: reference)
        return nil
    }

    private func installHandler() -> OSStatus {
        guard handler == nil else { return noErr }
        let types = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        return api.installHandler({ _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            return MainActor.assumeIsolated {
                let registrar = Unmanaged<CarbonHotkeyRegistrar>.fromOpaque(context).takeUnretainedValue()
                return registrar.receive(event)
            }
        }, types, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    private func receive(_ event: EventRef) -> OSStatus {
        let kind = GetEventKind(event)
        guard GetEventClass(event) == OSType(kEventClassKeyboard),
              kind == UInt32(kEventHotKeyPressed) || kind == UInt32(kEventHotKeyReleased) else {
            return OSStatus(eventNotHandledErr)
        }
        var key = EventHotKeyID()
        let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                       EventParamType(typeEventHotKeyID), nil,
                                       MemoryLayout<EventHotKeyID>.size, nil, &key)
        guard status == noErr, key.signature == Self.signature else { return OSStatus(eventNotHandledErr) }
        let pressed = kind == UInt32(kEventHotKeyPressed)
        guard let shortcut = registrations.first(where: { $0.value.id == key.id && $0.value.state == .active })?.key else {
            if pressed { Log.hotkeys.notice("Shortcut press ignored: its registration ended") }
            return OSStatus(eventNotHandledErr)
        }
        deliver(shortcut, pressed: pressed)
        return noErr
    }

    func deliver(_ shortcut: HotkeyShortcut, pressed: Bool) {
        if pressed { Log.hotkeys.info("Shortcut pressed: \(shortcut.shortDescription, privacy: .public)") }
        switch shortcut.binding {
        case .dictationHold: onDictation?(pressed ? .pressed : .released)
        case .dictationCancel: if pressed { onDictation?(.cancelled) }
        case .action(let action): if pressed { onAction?(action) }
        }
    }
}
