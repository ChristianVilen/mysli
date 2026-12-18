import Foundation

@MainActor
protocol AppUpdating: AnyObject {
    var version: String { get }
    var isAvailable: Bool { get }
    var installsAutomatically: Bool { get set }
    func checkForUpdates()
}

extension AppUpdating {
    var versionText: String {
        let name = Bundle.main.appName
        return isAvailable ? "\(name) \(version)" : "\(name) \(version) · Updates are off in this build"
    }
}

extension Bundle {
    var shortVersion: String { object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
    /// "Mysli", or "Mysli RC" for the local test build.
    var appName: String { object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Mysli" }
}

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
