import Cocoa
import Sparkle

/// Sparkle checks once a day, downloads in the background, and installs at the next quit, as
/// `Info.plist` sets. Mysli never quits or restarts itself for an update.
@MainActor
final class SparkleUpdater: NSObject, AppUpdating {
    let version: String
    private let relaunchGate: UpdateRelaunchGate
    private let activation: OrdinaryWindowActivation
    private var controller: SPUStandardUpdaterController!

    /// False in a build without a feed URL. It does not start Sparkle.
    static func hasFeed(in bundle: Bundle = .main) -> Bool {
        guard let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String else { return false }
        return !feed.isEmpty
    }

    /// Nil in a build without a feed URL, so that Sparkle never starts there.
    static func start(relaunchGate: UpdateRelaunchGate, activation: OrdinaryWindowActivation = .shared,
                      bundle: Bundle = .main) -> SparkleUpdater? {
        guard hasFeed(in: bundle) else { return nil }
        return SparkleUpdater(version: bundle.shortVersion, relaunchGate: relaunchGate, activation: activation)
    }

    private init(version: String, relaunchGate: UpdateRelaunchGate, activation: OrdinaryWindowActivation) {
        self.version = version
        self.relaunchGate = relaunchGate
        self.activation = activation
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
    }

    var isAvailable: Bool { true }

    var installsAutomatically: Bool {
        get { controller.updater.automaticallyDownloadsUpdates }
        set { controller.updater.automaticallyDownloadsUpdates = newValue }
    }

    func checkForUpdates() {
        // Sparkle ignores a check while a background check runs. That session shows no window, so
        // it never ends with `standardUserDriverWillFinishUpdateSession`, and Mysli would stay regular.
        guard controller.updater.canCheckForUpdates else { return }
        activation.open(self)
        controller.checkForUpdates(nil)
    }
}

extension SparkleUpdater: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard relaunchGate.shouldPostpone(relaunch: installHandler) else { return false }
        Log.updates.notice("The update restarts Mysli when no recording, dictation, or meeting processing runs")
        return true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let error = error as NSError
        guard error.code != Int(SUError.noUpdateError.rawValue) else { return }
        Log.updates.error("Update stopped (code \(error.code)): \(error.localizedDescription)")
    }
}

extension SparkleUpdater: @preconcurrency SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Sparkle decides when a scheduled alert comes to the front, so only the user's own check activates Mysli.
    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        activation.open(self, activate: state.userInitiated)
    }

    func standardUserDriverWillFinishUpdateSession() {
        activation.close(self)
    }
}
