import Cocoa

/// Finds the System Settings window for the permission guide. It reads only the window list of the
/// window server. Never use Accessibility or AppleScript here, and never write to System Settings.
@MainActor
final class SystemSettingsWindow {
    enum State: Equatable {
        /// System Settings has no window that this reader found on screen.
        case absent
        /// The window is minimized, on another Space, or System Settings is hidden.
        case hidden
        /// In AppKit screen coordinates.
        case onScreen(CGRect)

        var exists: Bool { self != .absent }

        var frame: CGRect? {
            guard case .onScreen(let frame) = self else { return nil }
            return frame
        }
    }

    static let bundleIdentifier = "com.apple.systempreferences"
    /// A smaller window of System Settings is not its main window.
    private static let minimumSide: CGFloat = 100
    /// The guide reads the state on each display frame. After a full search finds the window on screen, a read
    /// asks the window server for this window only, which costs much less than the whole list.
    /// The whole list also holds off-screen windows that System Settings never shows, so an off-screen
    /// window counts only when it is this one.
    private var found: CGWindowID?
    private let windowInfo: @MainActor (CGWindowID) -> [CFString: Any]?
    private let largestOnScreen: @MainActor () -> (id: CGWindowID, window: [CFString: Any])?
    private let primaryScreenHeight: @MainActor () -> CGFloat?

    init(
        windowInfo: @escaping @MainActor (CGWindowID) -> [CFString: Any]? = SystemSettingsWindow.info(for:),
        largestOnScreen: @escaping @MainActor () -> (id: CGWindowID, window: [CFString: Any])? = SystemSettingsWindow.largestOnScreenWindow,
        primaryScreenHeight: @escaping @MainActor () -> CGFloat? = { NSScreen.screens.first?.frame.height }
    ) {
        self.windowInfo = windowInfo
        self.largestOnScreen = largestOnScreen
        self.primaryScreenHeight = primaryScreenHeight
    }

    /// Window bounds and owner PIDs need no Screen Recording permission.
    func state() -> State {
        if let found, let window = windowInfo(found) {
            if window[kCGWindowIsOnscreen] as? Bool == true, Self.isNormal(window),
               let frame = frame(of: window) {
                return .onScreen(frame)
            }
            // The tracked window is off-screen or no longer normal; switch to another visible
            // System Settings window if one exists, otherwise treat the tracked window as hidden
            // (which also covers closing the window with Cmd+W while System Settings stays resident).
            if let largest = largestOnScreen() {
                self.found = largest.id
                return frame(of: largest.window).map(State.onScreen) ?? .hidden
            }
            return .hidden
        }
        found = nil
        guard let largest = largestOnScreen() else { return .absent }
        found = largest.id
        return frame(of: largest.window).map(State.onScreen) ?? .hidden
    }

    private static func info(for id: CGWindowID) -> [CFString: Any]? {
        (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[CFString: Any]])?.first
    }

    private static func largestOnScreenWindow() -> (id: CGWindowID, window: [CFString: Any])? {
        let owners = Set(NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier)
            .map(\.processIdentifier))
        guard !owners.isEmpty,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[CFString: Any]] else { return nil }
        let candidates = windows.compactMap { window -> (id: CGWindowID, window: [CFString: Any], area: CGFloat)? in
            guard Self.isNormal(window),
                  let owner = window[kCGWindowOwnerPID] as? pid_t, owners.contains(owner),
                  let id = window[kCGWindowNumber] as? CGWindowID, let bounds = Self.bounds(of: window),
                  min(bounds.width, bounds.height) >= Self.minimumSide else { return nil }
            return (id, window, bounds.width * bounds.height)
        }
        return candidates.max { $0.area < $1.area }.map { ($0.id, $0.window) }
    }

    private static func isNormal(_ window: [CFString: Any]) -> Bool {
        window[kCGWindowLayer] as? Int == 0 && (window[kCGWindowAlpha] as? CGFloat ?? 0) > 0
    }

    private func frame(of window: [CFString: Any]) -> CGRect? {
        guard let primaryHeight = primaryScreenHeight(), let bounds = Self.bounds(of: window) else { return nil }
        return ScreenCoordinates.flipVertical(bounds, primaryScreenHeight: primaryHeight)
    }

    private static func bounds(of window: [CFString: Any]) -> CGRect? {
        guard let bounds = window[kCGWindowBounds] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds as CFDictionary)
    }
}
