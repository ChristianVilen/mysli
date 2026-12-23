import Cocoa

struct WindowInfo {
    let windowID: CGWindowID
    let frame: CGRect // NS screen coordinates (bottom-left origin)
    let ownerName: String
    let layer: Int
}

protocol WindowListProvider {
    func windowsOnScreen() -> [WindowInfo]
}

class CGWindowListProvider: WindowListProvider {
    func windowsOnScreen() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[CFString: Any]] else { return [] }
        let ordinaryWindowIDs = MainActor.assumeIsolated {
            Set(NSApp.windows.filter(Self.isOrdinary).compactMap { CGWindowID(exactly: $0.windowNumber) })
        }
        return Self.windows(in: list, ownPID: ProcessInfo.processInfo.processIdentifier,
                            ownOrdinaryWindowIDs: ordinaryWindowIDs,
                            primaryHeight: NSScreen.screens.first?.frame.height ?? 0)
    }

    /// False for Mysli's panels and overlays, which are never a target to capture or tile.
    @MainActor
    static func isOrdinary(_ window: NSWindow) -> Bool {
        window.styleMask.contains(.titled) && !(window is NSPanel)
    }

    /// The windows of Mysli's open menu and its submenus, which can still fade out when a row starts its action.
    /// Not verified in the real app: that a menu window has the pop-up menu level, and that a capture without
    /// these windows shows no part of the menu.
    static func ownMenuWindowIDs() -> Set<CGWindowID> {
        guard let list = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[CFString: Any]] else { return [] }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return Set(list.compactMap { window in
            guard window[kCGWindowOwnerPID] as? Int32 == ownPID, window[kCGWindowLayer] as? Int == menuLevel else { return nil }
            return window[kCGWindowNumber] as? CGWindowID
        })
    }

    static func windows(in list: [[CFString: Any]], ownPID: pid_t, ownOrdinaryWindowIDs: Set<CGWindowID>,
                        primaryHeight: CGFloat) -> [WindowInfo] {
        list.compactMap { dict -> WindowInfo? in
            guard let pid = dict[kCGWindowOwnerPID] as? Int32,
                  let id = dict[kCGWindowNumber] as? CGWindowID,
                  pid != ownPID || ownOrdinaryWindowIDs.contains(id),
                  let layer = dict[kCGWindowLayer] as? Int, layer == 0,
                  let bounds = dict[kCGWindowBounds] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"],
                  let w = bounds["Width"], let h = bounds["Height"] else { return nil }

            // Convert CG (top-left) to NS (bottom-left)
            let nsFrame = ScreenCoordinates.flipVertical(
                CGRect(x: x, y: y, width: w, height: h),
                primaryScreenHeight: primaryHeight
            )
            return WindowInfo(windowID: id, frame: nsFrame, ownerName: dict[kCGWindowOwnerName as CFString] as? String ?? "", layer: layer)
        }
    }
}
