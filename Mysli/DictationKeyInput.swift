import Cocoa
import Carbon.HIToolbox

enum DictationKeyMode: String, CaseIterable, PublicLogValue {
    case fn, carbon
    var description: String { rawValue }
}

enum DictationKeyFailure: Error, Equatable, PublicLogValue {
    case permission, source, carbon
    var description: String {
        switch self {
        case .permission: return "permission"
        case .source: return "source"
        case .carbon: return "carbon"
        }
    }
}

enum FnKeyEvent: Equatable {
    case flagsChanged(keyCode: UInt16, fn: Bool, hasOtherModifiers: Bool = false)
    case keyDown(UInt16)
    /// The tap was briefly disabled and re-enabled; `fnHeld` reports whether Fn is still down.
    case interrupted(fnHeld: Bool)
    case lost
}

@MainActor
protocol FnEventSource: AnyObject {
    var isAvailable: Bool { get }
    func start(_ receive: @escaping (FnKeyEvent) -> Void) throws
    func stop()
}

@MainActor
final class SystemDictationKeyInput: DictationKeyInput {
    private enum FnHold { case up, down, cancelled }
    private static let interruptLogInterval: TimeInterval = 10
    private static let interruptBurstThreshold = 10

    private let manager: HotkeyManager
    private let source: any FnEventSource
    private let log: Log
    private let now: () -> TimeInterval
    private var receive: (@MainActor (DictationKeyEvent) -> Void)?
    private var generation = UUID()
    private var hold = FnHold.up
    private var cancellable = false
    private var updatingCarbon = false
    private var paused = false
    private var carbonHeld = false
    private(set) var mode: DictationKeyMode
    private(set) var failure: DictationKeyFailure?
    private var retainedIssues: [HotkeyRegistrationIssue] = []
    private var lastInterruptLogAt: TimeInterval?
    private var suppressedInterrupts = 0
    private var burstLoggedInWindow = false
    var onAvailabilityChange: (() -> Void)?

    init(manager: HotkeyManager, source: any FnEventSource = PassiveFnEventSource(),
         mode: DictationKeyMode = .fn,
         log: Log = .dictation,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.manager = manager
        self.source = source
        self.mode = mode
        self.log = log
        self.now = now
    }

    isolated deinit { stop() }

    var isAvailable: Bool {
        switch mode {
        case .fn: return source.isAvailable
        case .carbon:
            return requestsCarbon && (manager.isSuspended || (manager.isRegistered(.dictation)
                && (!cancellable || manager.isRegistered(.dictationEscape))))
        }
    }

    private var requestsCarbon: Bool {
        manager.isRunning && manager.dictationEnabled && manager.hasBinding(for: .dictation)
    }

    /// Stops input. The owner starts it again in the new mode.
    func configure(mode: DictationKeyMode) {
        guard mode != self.mode else { return }
        stop()
        retainedIssues = []
        self.mode = mode
        onAvailabilityChange?()
    }

    func start(_ receive: @escaping @MainActor (DictationKeyEvent) -> Void) throws {
        stop()
        retainedIssues = []
        failure = nil
        let token = UUID()
        generation = token
        self.receive = receive
        do {
            switch mode {
            case .fn:
                guard source.isAvailable else { throw DictationKeyFailure.permission }
                try source.start { [weak self] event in
                    guard let self, self.generation == token, self.receive != nil else { return }
                    self.handle(event)
                }
            case .carbon:
                manager.onDictation = { [weak self] event in
                    guard let self, self.generation == token, let receive = self.receive else { return }
                    self.carbonHeld = event == .pressed
                    receive(event)
                }
                manager.onDictationAvailabilityChange = { [weak self] in
                    guard let self, self.generation == token, self.receive != nil,
                          !self.updatingCarbon else { return }
                    self.onAvailabilityChange?()
                    self.carbonChanged()
                }
                updatingCarbon = true
                manager.dictationEnabled = true
                updatingCarbon = false
                guard requestsCarbon, self.receive != nil else { throw DictationKeyFailure.carbon }
                guard isAvailable else {
                    onAvailabilityChange?()
                    carbonChanged()
                    return
                }
            }
        } catch {
            stop()
            let keyFailure = error as? DictationKeyFailure
            failure = keyFailure
            let reason = keyFailure?.description ?? ErrorTag(error).description
            log.error("Dictation key input failed: mode=\(mode), reason=\(reason, privacy: .public)")
            onAvailabilityChange?()
            throw error
        }
        log.notice("Dictation key input ready: mode=\(mode)")
        onAvailabilityChange?()
    }

    func setCancellable(_ cancellable: Bool) throws {
        guard self.cancellable != cancellable else { return }
        guard receive != nil else {
            if cancellable { throw failure ?? DictationKeyFailure.source }
            return
        }
        self.cancellable = cancellable
        guard mode == .carbon else { return }
        updatingCarbon = true
        manager.dictationCancellable = cancellable
        updatingCarbon = false
        guard !cancellable || isAvailable else {
            retainedIssues = manager.issues.filter { $0.shortcut == .dictation || $0.shortcut == .dictationEscape }
            self.cancellable = false
            manager.dictationCancellable = false
            failure = .carbon
            onAvailabilityChange?()
            throw DictationKeyFailure.carbon
        }
        if cancellable {
            failure = nil
            retainedIssues = []
        }
    }

    func registrationIssues(enabled: Bool) -> [HotkeyRegistrationIssue] {
        enabled && mode == .carbon ? retainedIssues : []
    }

    func stop() {
        receive = nil
        generation = UUID()
        hold = .up
        cancellable = false
        paused = false
        carbonHeld = false
        lastInterruptLogAt = nil
        suppressedInterrupts = 0
        burstLoggedInWindow = false
        source.stop()
        manager.onDictation = nil
        manager.onDictationAvailabilityChange = nil
        manager.dictationCancellable = false
        manager.dictationEnabled = false
    }

    /// Keeps the request for a shortcut that macOS does not give now, so that the poll of `HotkeyManager` gets it
    /// back, as it does for the other shortcuts.
    private func carbonChanged() {
        guard requestsCarbon else { return fail() }
        let lost = !manager.isSuspended && !manager.isRegistered(.dictation)
        // The release of a held key does not arrive without a registration.
        if carbonHeld, lost || manager.isSuspended {
            carbonHeld = false
            receive?(.cancelled)
        }
        guard !manager.isSuspended, lost != paused, receive != nil else { return }
        paused = lost
        if lost {
            log.error("Dictation key input paused: mode=\(mode), reason=\(DictationKeyFailure.carbon). Tries again with the other shortcuts")
        } else {
            log.notice("Dictation key input resumed: mode=\(mode)")
        }
        receive?(lost ? .paused : .resumed)
    }

    private func fail() {
        let callback = receive
        receive = nil
        stop()
        let keyFailure: DictationKeyFailure = mode == .fn ? .source : .carbon
        failure = keyFailure
        log.error("Dictation key input lost: mode=\(mode), reason=\(keyFailure)")
        callback?(.unavailable)
        onAvailabilityChange?()
    }

    private func handle(_ event: FnKeyEvent) {
        switch event {
        case .lost: fail()
        case .interrupted(let fnHeld):
            recordInterruption(fnHeld: fnHeld)
            let wasDown = hold == .down
            hold = fnHeld ? .cancelled : .up
            if wasDown { receive?(.cancelled) }
        case .flagsChanged(let keyCode, let fn, let hasOtherModifiers):
            guard keyCode == UInt16(kVK_Function) else {
                if hold == .down { cancelHold() }
                return
            }
            if !fn {
                let wasHeld = hold == .down
                hold = .up
                if wasHeld { receive?(.released) }
            } else if hasOtherModifiers {
                if hold == .down {
                    cancelHold()
                } else {
                    hold = .cancelled
                }
            } else if hold == .up {
                hold = .down
                receive?(.pressed)
            }
        case .keyDown(let keyCode):
            if hold == .down { cancelHold() }
            else if keyCode == UInt16(kVK_Escape), cancellable { receive?(.cancelled) }
        }
    }

    private func cancelHold() {
        hold = .cancelled
        receive?(.cancelled)
    }

    private func recordInterruption(fnHeld: Bool) {
        let current = now()
        if let lastLog = lastInterruptLogAt {
            let elapsed = current - lastLog
            if elapsed >= Self.interruptLogInterval {
                let count = suppressedInterrupts + 1
                suppressedInterrupts = 0
                burstLoggedInWindow = false
                lastInterruptLogAt = current
                if count > 1 {
                    log.notice("Fn event tap interrupted: fnHeld=\(fnHeld), repeated=\(count) in \(Int(elapsed.rounded())) s")
                } else {
                    log.notice("Fn event tap interrupted: fnHeld=\(fnHeld)")
                }
            } else {
                suppressedInterrupts += 1
                if !burstLoggedInWindow, suppressedInterrupts + 1 >= Self.interruptBurstThreshold {
                    burstLoggedInWindow = true
                    log.error("Fn event tap interrupted repeatedly: count=\(suppressedInterrupts + 1), fnHeld=\(fnHeld)")
                }
            }
        } else {
            lastInterruptLogAt = current
            suppressedInterrupts = 0
            burstLoggedInWindow = false
            log.notice("Fn event tap interrupted: fnHeld=\(fnHeld)")
        }
    }
}

/// One passive listen-only event tap for Fn hold/release and chord/Escape keyDown events.
/// Never disable an active tap in place: calling `CGEvent.tapEnable(enable: false)` posts
/// `.tapDisabledByUserInput` back into the callback.
@MainActor
final class PassiveFnEventSource: FnEventSource {
    private static let blockingModifiers: CGEventFlags = [
        .maskShift, .maskControl, .maskAlternate, .maskCommand
    ]

    private final class Owner {
        weak var value: PassiveFnEventSource?
        init(_ value: PassiveFnEventSource) { self.value = value }
    }
    private static var owners: [ObjectIdentifier: Owner] = [:]
    private let isFnHeld: () -> Bool
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var receive: ((FnKeyEvent) -> Void)?

    init(isFnHeld: @escaping () -> Bool = {
        CGEventSource.flagsState(.combinedSessionState).contains(.maskSecondaryFn)
    }) {
        self.isFnHeld = isFnHeld
    }

    var isAvailable: Bool { CGPreflightListenEventAccess() }

    func start(_ receive: @escaping (FnKeyEvent) -> Void) throws {
        stop()
        guard isAvailable else { throw DictationKeyFailure.permission }
        let mask = (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
            | (CGEventMask(1) << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .listenOnly, eventsOfInterest: mask,
            callback: { _, type, event, context in
                if let context {
                    MainActor.assumeIsolated {
                        Unmanaged<PassiveFnEventSource>.fromOpaque(context).takeUnretainedValue()
                            .handle(type, event: event)
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            throw DictationKeyFailure.source
        }
        self.receive = receive
        self.tap = tap
        self.runLoopSource = source
        // The port's context belongs to Core Graphics, not the event callback's userInfo.
        Self.owners[ObjectIdentifier(tap)] = Owner(self)
        CFMachPortSetInvalidationCallBack(tap) { port, _ in
            guard let port else { return }
            Task { @MainActor in
                PassiveFnEventSource.owners[ObjectIdentifier(port)]?.value?.lost()
            }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func stop() {
        receive = nil
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
        runLoopSource = nil
        if let tap {
            Self.owners[ObjectIdentifier(tap)] = nil
            CFMachPortSetInvalidationCallBack(tap, nil)
            CFMachPortInvalidate(tap)
        }
        tap = nil
    }

    isolated deinit { stop() }

    private func lost() {
        let callback = receive
        stop()
        callback?(.lost)
    }

    enum TapAction: Equatable {
        case deliver(FnKeyEvent)
        case reenableAndDeliver(FnKeyEvent)
    }

    static func interpret(_ type: CGEventType, keyCode: UInt16, flags: CGEventFlags,
                          isFnHeld: () -> Bool) -> TapAction? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            return .reenableAndDeliver(.interrupted(fnHeld: isFnHeld()))
        case .flagsChanged:
            return .deliver(.flagsChanged(
                keyCode: keyCode,
                fn: flags.contains(.maskSecondaryFn),
                hasOtherModifiers: !flags.isDisjoint(with: blockingModifiers)
            ))
        case .keyDown:
            return .deliver(.keyDown(keyCode))
        default:
            return nil
        }
    }

    private func handle(_ type: CGEventType, event: CGEvent) {
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        guard let action = Self.interpret(type, keyCode: keyCode, flags: event.flags, isFnHeld: isFnHeld) else { return }
        switch action {
        case .deliver(let translated):
            receive?(translated)
        case .reenableAndDeliver(let translated):
            // macOS turns a tap off without invalidating it. Only port invalidation ends the tap.
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            receive?(translated)
        }
    }
}
