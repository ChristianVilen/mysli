import Foundation

enum ReadyUpdate: Equatable, Sendable {
    case ready(version: String)
    case waitingForIdle(version: String)

    var version: String {
        switch self {
        case .ready(let version), .waitingForIdle(let version): return version
        }
    }

    var isWaitingForIdle: Bool {
        if case .waitingForIdle = self { return true }
        return false
    }
}

@MainActor
protocol AppUpdating: AnyObject {
    var version: String { get }
    var isAvailable: Bool { get }
    var installsAutomatically: Bool { get set }
    var readyUpdate: ReadyUpdate? { get }
    var onReadyUpdateChange: (() -> Void)? { get set }
    func checkForUpdates()
    func restartToInstallUpdate()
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
    var readyUpdate: ReadyUpdate? { nil }
    var onReadyUpdateChange: (() -> Void)?

    init(version: String = Bundle.main.shortVersion) {
        self.version = version
    }

    func checkForUpdates() {}
    func restartToInstallUpdate() {}
}

@MainActor
final class ReadyUpdateCoordinator {
    private(set) var readyUpdate: ReadyUpdate?
    var onChange: (() -> Void)?

    private let relaunchGate: UpdateRelaunchGate
    private let notifier: Notifying?
    private let appName: () -> String
    private var installHandler: (() -> Void)?

    init(relaunchGate: UpdateRelaunchGate,
         notifier: Notifying? = nil,
         appName: @escaping () -> String = { Bundle.main.appName }) {
        self.relaunchGate = relaunchGate
        self.notifier = notifier
        self.appName = appName
    }

    func markReady(version: String, install: @escaping () -> Void) {
        installHandler = install
        guard readyUpdate?.version != version else { return }
        readyUpdate = .ready(version: version)
        onChange?()
        let name = appName()
        notifier?.post(
            title: "\(name) \(version) is ready",
            body: "Click to restart \(name) and install the update.",
            onClick: .restartToUpdate
        )
    }

    func restartToInstall() {
        guard case .ready(let version) = readyUpdate, let handler = installHandler else { return }
        if relaunchGate.shouldPostpone(relaunch: { [weak self] in self?.installHandler?() }) {
            readyUpdate = .waitingForIdle(version: version)
            onChange?()
        } else {
            handler()
        }
    }

    func markWaitingForIdle() {
        guard case .ready(let version) = readyUpdate else { return }
        readyUpdate = .waitingForIdle(version: version)
        onChange?()
    }

    func clear() {
        installHandler = nil
        guard readyUpdate != nil else { return }
        readyUpdate = nil
        onChange?()
    }
}
