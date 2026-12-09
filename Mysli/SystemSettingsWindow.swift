import Cocoa

/// Finds the System Settings window for the permission guide. It reads only the window list of the
/// window server. Never use Accessibility or AppleScript here, and never write to System Settings.
@MainActor
final class SystemSettingsWindow {
    private static let bundleIdentifier = "com.apple.systempreferences"
    /// The guide reads the frame on each display frame. After a full search finds the window, a read
    /// asks the window server for this window only, which costs much less than the whole list.
    private var found: CGWindowID?

    /// The largest on-screen System Settings window in AppKit screen coordinates, or nil when there
    /// is none. Window bounds and owner PIDs need no Screen Recording permission.
    func frame() -> CGRect? {
        guard let primaryHeight = NSScreen.screens.first?.frame.height,
              let bounds = foundWindowBounds() ?? largestWindowBounds() else { return nil }
        return ScreenCoordinates.flipVertical(bounds, primaryScreenHeight: primaryHeight)
    }

    private func foundWindowBounds() -> CGRect? {
        guard let found else { return nil }
        guard let window = (CGWindowListCopyWindowInfo(.optionIncludingWindow, found) as? [[CFString: Any]])?.first,
              window[kCGWindowIsOnscreen] as? Bool == true, let bounds = Self.bounds(of: window) else {
            self.found = nil
            return nil
        }
        return bounds
    }

    private func largestWindowBounds() -> CGRect? {
        let owners = Set(NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier)
            .map(\.processIdentifier))
        guard !owners.isEmpty,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[CFString: Any]] else { return nil }
        let candidates = windows.compactMap { window -> (id: CGWindowID, bounds: CGRect)? in
            guard window[kCGWindowLayer] as? Int == 0,
                  let owner = window[kCGWindowOwnerPID] as? pid_t, owners.contains(owner),
                  let id = window[kCGWindowNumber] as? CGWindowID, let bounds = Self.bounds(of: window) else { return nil }
            return (id, bounds)
        }
        guard let largest = candidates.max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })
        else { return nil }
        found = largest.id
        return largest.bounds
    }

    private static func bounds(of window: [CFString: Any]) -> CGRect? {
        guard let bounds = window[kCGWindowBounds] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds as CFDictionary)
    }
}
