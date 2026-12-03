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
        isAvailable ? "Mysli \(version)" : "Mysli \(version) · Updates are off in this build"
    }
}

extension Bundle {
    var shortVersion: String { object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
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
