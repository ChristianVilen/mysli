import Cocoa
import ApplicationServices

/// Stable identity for a window (either an external `AXUIElement` or one of
/// Mysli's own `NSWindow`s), for use as a dictionary key (e.g. per-window
/// tiling and split-resize state). AXUIElement is a CFTypeRef without value
/// semantics, so AX identity/equality go through `CFHash`/`CFEqual`. Local
/// windows lazily attach a monotonic token alongside a weak box so nothing
/// retains the window, equality/hashing stay stable after deallocation, and
/// memory-address reuse by a new window never collides with an old handle.
struct WindowHandle: Hashable {
    private final class LocalWindowToken {
        let id: UInt64
        init(id: UInt64) { self.id = id }
    }

    @MainActor private static var tokenAssociationKey: UInt8 = 0
    @MainActor private static var nextLocalWindowID: UInt64 = 1

    @MainActor
    private static func localWindowID(for window: NSWindow) -> UInt64 {
        if let existing = objc_getAssociatedObject(window, &tokenAssociationKey) as? LocalWindowToken {
            return existing.id
        }
        let id = nextLocalWindowID
        nextLocalWindowID &+= 1
        objc_setAssociatedObject(window, &tokenAssociationKey, LocalWindowToken(id: id), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return id
    }

    private final class WeakWindowBox {
        let id: UInt64
        @MainActor weak var window: NSWindow?

        @MainActor
        init(_ window: NSWindow) {
            self.id = WindowHandle.localWindowID(for: window)
            self.window = window
        }
    }

    private enum Storage {
        case ax(AXUIElement)
        case local(WeakWindowBox)
    }

    private let storage: Storage

    init(element: AXUIElement) {
        self.storage = .ax(element)
    }

    @MainActor
    init(localWindow: NSWindow) {
        self.storage = .local(WeakWindowBox(localWindow))
    }

    var axElement: AXUIElement? {
        switch storage {
        case .ax(let element): element
        case .local: nil
        }
    }

    @MainActor
    var localWindow: NSWindow? {
        switch storage {
        case .ax: nil
        case .local(let box): box.window
        }
    }

    static func == (lhs: WindowHandle, rhs: WindowHandle) -> Bool {
        switch (lhs.storage, rhs.storage) {
        case (.ax(let a), .ax(let b)):
            return CFEqual(a, b)
        case (.local(let a), .local(let b)):
            return a.id == b.id
        case (.ax, .local), (.local, .ax):
            return false
        }
    }

    func hash(into hasher: inout Hasher) {
        switch storage {
        case .ax(let element):
            hasher.combine(0)
            hasher.combine(CFHash(element))
        case .local(let box):
            hasher.combine(1)
            hasher.combine(box.id)
        }
    }
}

struct FocusedWindow {
    let handle: WindowHandle
    let frame: CGRect // NS screen coordinates (bottom-left origin)

    init(element: AXUIElement, frame: CGRect) {
        self.handle = WindowHandle(element: element)
        self.frame = frame
    }

    @MainActor
    init(localWindow: NSWindow, frame: CGRect) {
        self.handle = WindowHandle(localWindow: localWindow)
        self.frame = frame
    }
}

@MainActor
protocol WindowControlling {
    func focusedWindow() -> FocusedWindow?
    /// Reads the current frame of `handle` in NS screen coordinates, or nil
    /// when the window no longer exists or its frame cannot be read.
    func frame(of handle: WindowHandle) -> CGRect?
    /// Moves/resizes `handle` from `currentFrame` to `frame` (both NS space),
    /// then re-reads the window's actual resulting frame and returns it (also
    /// NS space) — some apps snap to a cell grid or otherwise adjust what was
    /// asked for, and callers may want to compare against what actually
    /// happened. A failed set is logged but doesn't stop the re-read, so the
    /// caller still gets back whatever frame the window actually ended up at.
    /// Returns nil when the window cannot be moved (full-screen or unsettable
    /// attributes) or if the re-read (or NS/AX conversion) itself fails.
    @discardableResult
    func setFrame(_ frame: CGRect, of handle: WindowHandle, from currentFrame: CGRect) -> CGRect?
}

@MainActor
protocol WindowFrameObserving: AnyObject {
    func observe(
        _ handle: WindowHandle,
        onFrameChanged: @escaping @MainActor () -> Void,
        onDestroyed: @escaping @MainActor () -> Void
    )
    func stopObserving(_ handle: WindowHandle)
    func stopAll()
}

/// Low-level Accessibility operations for moving/resizing one window, in AX
/// (top-left origin) coordinates. Extracted so the cross-display step order
/// can be unit-tested without touching real windows.
struct AXWindowFrameOps {
    let isFullScreen: () -> Bool
    let isPositionSettable: () -> Bool
    let isSizeSettable: () -> Bool
    let setPosition: (CGPoint) -> Void
    let setSize: (CGSize) -> Void
    let readFrame: () -> CGRect?
}

/// Reads and moves external windows via the Accessibility API and Mysli's own
/// ordinary windows directly via AppKit. All coordinates crossing this boundary
/// are NS space (bottom-left origin); AX top-left conversion happens internally.
@MainActor
struct AccessibilityWindowControl: WindowControlling {
    /// Caps how long a single AX round trip can block the main thread. A
    /// hung target app can otherwise stall an AX call for several seconds
    /// per attribute read/write.
    var messagingTimeout: Float = 0.5
    var frontmostPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    var ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    var localFocusedWindow: @MainActor () -> NSWindow? = { NSApp?.keyWindow.flatMap { $0.isVisible ? $0 : nil } }

    /// Only Mysli's ordinary titled windows at normal level (Workspace, Settings,
    /// Word Review) may be tiled — never panels, floating/overlay windows,
    /// borderless windows, miniaturized windows, sheets, or windows presenting a sheet.
    static func isTilableOwnWindow(_ window: NSWindow) -> Bool {
        !(window is NSPanel)
            && window.level == .normal
            && window.styleMask.contains(.titled)
            && !window.isMiniaturized
            && !window.isSheet
            && window.attachedSheet == nil
    }

    func focusedWindow() -> FocusedWindow? {
        // Resolve the frontmost app through NSWorkspace, not the system-wide
        // AX focused-application attribute. That attribute read has to
        // round-trip through the focused app's accessibility server, and
        // Electron/WebView2 apps (Microsoft Teams) leave theirs unresponsive
        // until first contact, so the read fails with kAXErrorCannotComplete
        // and tiling silently does nothing. NSWorkspace answers locally.
        guard let frontmost = frontmostPID() else {
            Log.tiling.error("No frontmost application; cannot resolve focused window")
            return nil
        }
        if frontmost == ownPID {
            // Calling synchronous AX onto our own PID from the MainActor would
            // deadlock waiting for ourselves, so read our own ordinary windows
            // directly through AppKit instead.
            guard let window = localFocusedWindow(),
                  Self.isTilableOwnWindow(window) else {
                Log.tiling.info("Tiling ignored: the focused window is a panel, a sheet, or has a sheet")
                return nil
            }
            return FocusedWindow(localWindow: window, frame: window.frame)
        }

        guard let primaryScreenHeight = Self.primaryScreenHeight() else {
            Log.tiling.error("No screens available; cannot resolve focused window")
            return nil
        }

        let app = AXUIElementCreateApplication(frontmost)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)

        guard let window = Self.axElement(kAXFocusedWindowAttribute as CFString, from: app, label: "focused window"),
              let nsFrame = readNSFrame(of: window, primaryScreenHeight: primaryScreenHeight) else {
            return nil
        }
        return FocusedWindow(element: window, frame: nsFrame)
    }

    func frame(of handle: WindowHandle) -> CGRect? {
        guard let element = handle.axElement else {
            guard let window = handle.localWindow, !window.isMiniaturized else { return nil }
            return window.frame
        }
        guard let primaryScreenHeight = Self.primaryScreenHeight() else { return nil }
        return readNSFrame(of: element, primaryScreenHeight: primaryScreenHeight)
    }

    private func readNSFrame(of element: AXUIElement, primaryScreenHeight: CGFloat) -> CGRect? {
        // A timeout applies only to the element it is set on, not to elements read from it.
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        guard let position = Self.axPoint(kAXPositionAttribute as CFString, from: element, label: "window position"),
              let size = Self.axSize(kAXSizeAttribute as CFString, from: element, label: "window size") else {
            return nil
        }
        let axFrame = CGRect(origin: position, size: size)
        return ScreenCoordinates.flipVertical(axFrame, primaryScreenHeight: primaryScreenHeight)
    }

    @discardableResult
    func setFrame(_ frame: CGRect, of handle: WindowHandle, from currentFrame: CGRect) -> CGRect? {
        guard let element = handle.axElement else {
            return setLocalFrame(frame, of: handle, from: currentFrame)
        }

        guard let primaryScreenHeight = Self.primaryScreenHeight() else {
            Log.tiling.error("No screens available; cannot set window frame")
            return nil
        }

        AXUIElementSetMessagingTimeout(element, messagingTimeout)

        // NS (bottom-left origin) -> AX (top-left origin); the flip is its
        // own inverse, so both directions are the same transform.
        let targetAX = ScreenCoordinates.flipVertical(frame, primaryScreenHeight: primaryScreenHeight)
        let currentAX = ScreenCoordinates.flipVertical(currentFrame, primaryScreenHeight: primaryScreenHeight)

        let ops = AXWindowFrameOps(
            isFullScreen: {
                Self.axBool("AXFullScreen" as CFString, from: element)
            },
            isPositionSettable: {
                Self.isAttributeSettable(kAXPositionAttribute as CFString, on: element)
            },
            isSizeSettable: {
                Self.isAttributeSettable(kAXSizeAttribute as CFString, on: element)
            },
            setPosition: { point in
                var mutable = point
                guard let value = AXValueCreate(.cgPoint, &mutable) else {
                    Log.tiling.error("Failed to create AXValue for target position")
                    return
                }
                let error = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
                if error != .success {
                    Log.tiling.error("Failed to set window position (AXError \(error.rawValue))")
                }
            },
            setSize: { size in
                var mutable = size
                guard let value = AXValueCreate(.cgSize, &mutable) else {
                    Log.tiling.error("Failed to create AXValue for target size")
                    return
                }
                let error = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
                if error != .success {
                    Log.tiling.error("Failed to set window size (AXError \(error.rawValue))")
                }
            },
            readFrame: {
                guard let pos = Self.axPoint(kAXPositionAttribute as CFString, from: element, label: "window position after set"),
                      let size = Self.axSize(kAXSizeAttribute as CFString, from: element, label: "window size after set") else {
                    return nil
                }
                return CGRect(origin: pos, size: size)
            }
        )

        guard let achievedAX = Self.applyAXFrame(target: targetAX, from: currentAX, ops: ops) else {
            return nil
        }
        return ScreenCoordinates.flipVertical(achievedAX, primaryScreenHeight: primaryScreenHeight)
    }

    private func setLocalFrame(_ frame: CGRect, of handle: WindowHandle, from currentFrame: CGRect) -> CGRect? {
        guard let window = handle.localWindow,
              !window.isMiniaturized,
              window.attachedSheet == nil else { return nil }
        if window.styleMask.contains(.fullScreen) {
            Log.tiling.info("Skipping full-screen window")
            return nil
        }

        let resizeNeeded = abs(frame.width - currentFrame.width) > 0.5
            || abs(frame.height - currentFrame.height) > 0.5
        if resizeNeeded {
            guard window.styleMask.contains(.resizable) else {
                Log.tiling.error("Window size not settable; leaving window untouched")
                return nil
            }
            window.setFrame(frame, display: true)
        } else {
            window.setFrameOrigin(frame.origin)
        }
        return window.frame
    }

    /// Applies `target` (in AX coordinates) to a window currently at `current`:
    /// - Skips native macOS full-screen windows.
    /// - Uses a position-only move when the size does not change (e.g. Center
    ///   on fixed-size windows whose `kAXSizeAttribute` is not settable).
    /// - When resizing, shrinks any dimension that is getting smaller *before*
    ///   moving so a wide window moving to another display's far half doesn't
    ///   overhang the desktop edge and get clamped back; grows only *after*
    ///   moving onto the destination display so the target display's bounds
    ///   apply; then runs one corrective pass if the achieved frame drifted.
    static func applyAXFrame(target: CGRect, from current: CGRect, ops: AXWindowFrameOps) -> CGRect? {
        if ops.isFullScreen() {
            Log.tiling.info("Skipping full-screen window")
            return nil
        }
        guard ops.isPositionSettable() else {
            Log.tiling.error("Window position not settable; leaving window untouched")
            return nil
        }

        let resizeNeeded = abs(target.width - current.width) > 0.5
            || abs(target.height - current.height) > 0.5
        guard resizeNeeded else {
            ops.setPosition(target.origin)
            guard let achieved = ops.readFrame() else { return nil }
            if !TilingLayoutEngine.isWithinTolerance(achieved.origin, target.origin) {
                ops.setPosition(target.origin)
                return ops.readFrame()
            }
            return achieved
        }

        guard ops.isSizeSettable() else {
            Log.tiling.error("Window size not settable; leaving window untouched")
            return nil
        }

        let preShrinkSize = CGSize(
            width: min(current.width, target.width),
            height: min(current.height, target.height)
        )
        let didPreShrink = abs(preShrinkSize.width - current.width) > 0.5
            || abs(preShrinkSize.height - current.height) > 0.5
        if didPreShrink {
            ops.setSize(preShrinkSize)
        }

        ops.setPosition(target.origin)
        let alreadyAtTargetSize = didPreShrink
            && abs(preShrinkSize.width - target.width) <= 0.5
            && abs(preShrinkSize.height - target.height) <= 0.5
        if !alreadyAtTargetSize {
            ops.setSize(target.size)
        }

        guard let achieved = ops.readFrame() else { return nil }
        let positionOff = !TilingLayoutEngine.isWithinTolerance(achieved.origin, target.origin)
        let sizeOff = !TilingLayoutEngine.isWithinTolerance(achieved.size, target.size)
        guard positionOff || sizeOff else { return achieved }

        if positionOff {
            ops.setPosition(target.origin)
        }
        if sizeOff {
            ops.setSize(target.size)
            if positionOff {
                ops.setPosition(target.origin)
            }
        }
        return ops.readFrame()
    }

    // MARK: - AX read helpers

    private static func isAttributeSettable(_ attribute: CFString, on element: AXUIElement) -> Bool {
        var settable: DarwinBoolean = false
        let error = AXUIElementIsAttributeSettable(element, attribute, &settable)
        return error == .success && settable.boolValue
    }

    private static func axBool(_ attribute: CFString, from element: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute, &ref)
        guard error == .success, let value = ref, CFGetTypeID(value) == CFBooleanGetTypeID() else {
            return false
        }
        return CFBooleanGetValue((value as! CFBoolean))
    }

    /// Reads an attribute expected to hold another `AXUIElement` (e.g. the
    /// focused window), logging the attribute name and `AXError` on failure.
    private static func axElement(_ attribute: CFString, from element: AXUIElement, label: String) -> AXUIElement? {
        var ref: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute, &ref)
        guard error == .success else {
            Log.tiling.error("Failed to read \(label, privacy: .public) (AXError \(error.rawValue))")
            return nil
        }
        guard let value = ref, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            Log.tiling.error("\(label, privacy: .public) attribute was not an AXUIElement")
            return nil
        }
        return (value as! AXUIElement)
    }

    /// Reads an attribute expected to hold an `AXValue` (position/size),
    /// logging the attribute name and `AXError` on failure. Shared by
    /// `axPoint`/`axSize`, which unpack the concrete type.
    private static func axValue(_ attribute: CFString, from element: AXUIElement, label: String) -> AXValue? {
        var ref: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute, &ref)
        guard error == .success else {
            Log.tiling.error("Failed to read \(label, privacy: .public) (AXError \(error.rawValue))")
            return nil
        }
        guard let value = ref, CFGetTypeID(value) == AXValueGetTypeID() else {
            Log.tiling.error("\(label, privacy: .public) attribute was not an AXValue")
            return nil
        }
        return (value as! AXValue)
    }

    /// Reads and unpacks an `AXValue` attribute expected to hold a `CGPoint`
    /// (e.g. `kAXPositionAttribute`), logging on failure.
    private static func axPoint(_ attribute: CFString, from element: AXUIElement, label: String) -> CGPoint? {
        guard let value = axValue(attribute, from: element, label: label) else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(value, .cgPoint, &point) else {
            Log.tiling.error("Failed to unpack \(label, privacy: .public) as CGPoint")
            return nil
        }
        return point
    }

    /// Reads and unpacks an `AXValue` attribute expected to hold a `CGSize`
    /// (e.g. `kAXSizeAttribute`), logging on failure.
    private static func axSize(_ attribute: CFString, from element: AXUIElement, label: String) -> CGSize? {
        guard let value = axValue(attribute, from: element, label: label) else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(value, .cgSize, &size) else {
            Log.tiling.error("Failed to unpack \(label, privacy: .public) as CGSize")
            return nil
        }
        return size
    }

    /// The primary screen's height, or nil if no screens are available (so
    /// callers bail out instead of silently flipping coordinates around 0).
    private static func primaryScreenHeight() -> CGFloat? {
        NSScreen.screens.first?.frame.height
    }
}

/// Observes resize, move, minimize, and destroy events on tiled windows using
/// `AXObserver` for external windows and `NotificationCenter` for Mysli's own
/// ordinary `NSWindow`s (no event taps or polling). Coalesces rapid drag
/// notifications so left-edge `Moved` + `Resized` bursts collapse into one
/// frame read, and cleans up automatically when observed apps hide/terminate
/// or displays change.
@MainActor
final class AccessibilityWindowFrameObserver: WindowFrameObserving {
    typealias CoalesceScheduler = @MainActor (_ interval: TimeInterval, _ action: @escaping @MainActor () -> Void) -> (() -> Void)

    private final class Registration {
        enum Backing {
            case ax(element: AXUIElement, observer: AXObserver)
            case local(tokens: [NSObjectProtocol])
        }

        let handle: WindowHandle
        let pid: pid_t
        let backing: Backing
        let onFrameChanged: @MainActor () -> Void
        let onDestroyed: @MainActor () -> Void
        var cancelPendingCoalesce: (() -> Void)?

        init(
            handle: WindowHandle,
            pid: pid_t,
            backing: Backing,
            onFrameChanged: @escaping @MainActor () -> Void,
            onDestroyed: @escaping @MainActor () -> Void
        ) {
            self.handle = handle
            self.pid = pid
            self.backing = backing
            self.onFrameChanged = onFrameChanged
            self.onDestroyed = onDestroyed
        }
    }

    private static let observedNotifications: [CFString] = [
        kAXResizedNotification as CFString,
        kAXMovedNotification as CFString,
        kAXUIElementDestroyedNotification as CFString,
        kAXWindowMiniaturizedNotification as CFString
    ]

    private static let coalesceInterval: TimeInterval = 0.016

    private let notificationCenter: NotificationCenter
    private let scheduleCoalesce: CoalesceScheduler
    private var registrations: [WindowHandle: Registration] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?

    init(
        notificationCenter: NotificationCenter = .default,
        scheduleCoalesce: @escaping CoalesceScheduler = AccessibilityWindowFrameObserver.defaultScheduleCoalesce
    ) {
        self.notificationCenter = notificationCenter
        self.scheduleCoalesce = scheduleCoalesce
    }

    isolated deinit {
        stopAll()
    }

    private static func defaultScheduleCoalesce(
        interval: TimeInterval,
        action: @escaping @MainActor () -> Void
    ) -> () -> Void {
        let timer = Timer(timeInterval: interval, repeats: false) { _ in
            MainActor.assumeIsolated {
                action()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        return { timer.invalidate() }
    }

    func observe(
        _ handle: WindowHandle,
        onFrameChanged: @escaping @MainActor () -> Void,
        onDestroyed: @escaping @MainActor () -> Void
    ) {
        stopObserving(handle)

        if let element = handle.axElement {
            observeAX(handle, element: element, onFrameChanged: onFrameChanged, onDestroyed: onDestroyed)
        } else if let window = handle.localWindow {
            observeLocal(handle, window: window, onFrameChanged: onFrameChanged, onDestroyed: onDestroyed)
        }
    }

    private func observeAX(
        _ handle: WindowHandle,
        element: AXUIElement,
        onFrameChanged: @escaping @MainActor () -> Void,
        onDestroyed: @escaping @MainActor () -> Void
    ) {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid != 0 else {
            Log.tiling.error("Split resize is off for a window: its app was not found")
            return
        }

        var observerRef: AXObserver?
        let createError = AXObserverCreate(pid, axObserverCallback, &observerRef)
        guard createError == .success, let axObserver = observerRef else {
            Log.tiling.error("Split resize is off for a window: no observer (AXError \(createError.rawValue))")
            return
        }

        let registration = Registration(
            handle: handle,
            pid: pid,
            backing: .ax(element: element, observer: axObserver),
            onFrameChanged: onFrameChanged,
            onDestroyed: onDestroyed
        )
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var registeredAny = false
        var lastError = AXError.success
        for notification in Self.observedNotifications {
            let err = AXObserverAddNotification(axObserver, element, notification, refcon)
            if err == .success || err == .notificationAlreadyRegistered {
                registeredAny = true
            } else {
                lastError = err
            }
        }
        guard registeredAny else {
            Log.tiling.error("Split resize is off for a window: the app sends no window changes (AXError \(lastError.rawValue))")
            return
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(axObserver), .commonModes)
        registrations[handle] = registration
        installLifecycleObserversIfNeeded()
    }

    private func observeLocal(
        _ handle: WindowHandle,
        window: NSWindow,
        onFrameChanged: @escaping @MainActor () -> Void,
        onDestroyed: @escaping @MainActor () -> Void
    ) {
        var tokens: [NSObjectProtocol] = []
        let frameEvents: [NSNotification.Name] = [
            NSWindow.didResizeNotification,
            NSWindow.didMoveNotification
        ]
        for name in frameEvents {
            let token = notificationCenter.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.scheduleFrameChanged(for: handle) }
                } else {
                    Task { @MainActor [weak self] in self?.scheduleFrameChanged(for: handle) }
                }
            }
            tokens.append(token)
        }
        let destroyEvents: [NSNotification.Name] = [
            NSWindow.didMiniaturizeNotification,
            NSWindow.willCloseNotification
        ]
        for name in destroyEvents {
            let token = notificationCenter.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.handleDestroyed(for: handle) }
                } else {
                    Task { @MainActor [weak self] in self?.handleDestroyed(for: handle) }
                }
            }
            tokens.append(token)
        }

        let registration = Registration(
            handle: handle,
            pid: ProcessInfo.processInfo.processIdentifier,
            backing: .local(tokens: tokens),
            onFrameChanged: onFrameChanged,
            onDestroyed: onDestroyed
        )
        registrations[handle] = registration
        installLifecycleObserversIfNeeded()
    }

    func stopObserving(_ handle: WindowHandle) {
        guard let registration = registrations.removeValue(forKey: handle) else { return }
        tearDown(registration)
        if registrations.isEmpty {
            removeLifecycleObservers()
        }
    }

    func stopAll() {
        let active = registrations.values
        registrations.removeAll()
        for registration in active {
            tearDown(registration)
        }
        removeLifecycleObservers()
    }

    private func tearDown(_ registration: Registration) {
        registration.cancelPendingCoalesce?()
        registration.cancelPendingCoalesce = nil
        switch registration.backing {
        case .ax(let element, let observer):
            // Detach from the run loop first so no further callbacks can race teardown.
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(observer),
                .commonModes
            )
            for notification in Self.observedNotifications {
                AXObserverRemoveNotification(observer, element, notification)
            }
        case .local(let tokens):
            for token in tokens {
                notificationCenter.removeObserver(token)
            }
        }
    }

    private func installLifecycleObserversIfNeeded() {
        guard workspaceObservers.isEmpty else { return }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let appEvents: [NSNotification.Name] = [
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didHideApplicationNotification
        ]
        for name in appEvents {
            let token = workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let pid = app.processIdentifier
                MainActor.assumeIsolated {
                    self?.invalidateRegistrations(forPID: pid)
                }
            }
            workspaceObservers.append(token)
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.invalidateAllRegistrations()
            }
        }
    }

    private func removeLifecycleObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            workspaceCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
    }

    private func invalidateRegistrations(forPID pid: pid_t) {
        let affected = registrations.values.filter { $0.pid == pid }
        for registration in affected {
            registration.onDestroyed()
        }
    }

    private func invalidateAllRegistrations() {
        let affected = Array(registrations.values)
        for registration in affected {
            registration.onDestroyed()
        }
    }

    fileprivate func handleNotification(element: AXUIElement, notification: CFString) {
        let handle = WindowHandle(element: element)
        if CFEqual(notification, kAXUIElementDestroyedNotification as CFString)
            || CFEqual(notification, kAXWindowMiniaturizedNotification as CFString) {
            handleDestroyed(for: handle)
            return
        }
        scheduleFrameChanged(for: handle)
    }

    private func handleDestroyed(for handle: WindowHandle) {
        guard let registration = registrations[handle] else { return }
        registration.cancelPendingCoalesce?()
        registration.cancelPendingCoalesce = nil
        registration.onDestroyed()
    }

    private func scheduleFrameChanged(for handle: WindowHandle) {
        guard let registration = registrations[handle] else { return }
        if registration.cancelPendingCoalesce != nil { return }
        var firedSynchronously = false
        let cancel = scheduleCoalesce(Self.coalesceInterval) { [weak self] in
            firedSynchronously = true
            guard let self, let reg = self.registrations[handle] else { return }
            reg.cancelPendingCoalesce = nil
            reg.onFrameChanged()
        }
        if !firedSynchronously, let reg = registrations[handle], reg === registration {
            reg.cancelPendingCoalesce = cancel
        }
    }
}

private func axObserverCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let target = Unmanaged<AccessibilityWindowFrameObserver>.fromOpaque(refcon).takeUnretainedValue()
    MainActor.assumeIsolated {
        target.handleNotification(element: element, notification: notification)
    }
}
