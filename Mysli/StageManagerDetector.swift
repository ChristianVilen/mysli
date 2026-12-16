import Foundation

// This seam costs more lines than the one read behind it — accepted as the
// price of testing WindowTilingController. If a second macOS-environment
// probe ever appears, widen this into one DesktopEnvironment interface
// rather than adding another single-property seam.
protocol StageManagerDetecting {
    var isStageManagerEnabled: Bool { get }
}

/// Reads the system Stage Manager settings fresh on every access — no
/// caching, since the user can toggle Stage Manager or its strip at any time.
/// Mysli is not sandboxed, so reading another app's UserDefaults domain works.
struct StageManagerDetector: StageManagerDetecting {
    var isStageManagerEnabled: Bool {
        guard let defaults = UserDefaults(suiteName: "com.apple.WindowManager") else { return false }
        let globallyEnabled = defaults.bool(forKey: "GloballyEnabled")
        let autoHideStrip = defaults.bool(forKey: "AutoHide")
        return globallyEnabled && !autoHideStrip
    }
}
