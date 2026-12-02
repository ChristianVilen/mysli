import Foundation

/// What the Help page and the status menu show and do for updates.
@MainActor
protocol AppUpdating: AnyObject {
    /// `CFBundleShortVersionString`, such as 1.2.0, or 1.2.0-local in a build without a version.
    var version: String { get }
    /// False in a build without a feed URL.
    var isAvailable: Bool { get }
    /// Only a user action sets it.
    var installsAutomatically: Bool { get set }
    func checkForUpdates()
}

extension AppUpdating {
    var versionText: String {
        isAvailable ? "Mysli \(version)" : "Mysli \(version) · Updates are off in this build"
    }
}

extension Bundle {
    var shortVersion: String { object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
}

/// A build without a feed URL, such as one from `just install`, never starts Sparkle, so that
/// Sparkle cannot replace a branch build with a release.
final class UpdatesOff: AppUpdating {
    let version: String
    var isAvailable: Bool { false }
    var installsAutomatically: Bool {
        get { false }
        set {}
    }

    init(version: String = Bundle.main.shortVersion) {
        self.version = version
    }

    func checkForUpdates() {}
}
