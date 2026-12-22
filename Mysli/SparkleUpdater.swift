import Cocoa
import Sparkle

/// `Info.plist` sets when Sparkle checks for updates and when it installs them.
@MainActor
final class SparkleUpdater: NSObject, AppUpdating {
    let version: String
    private let relaunchGate: UpdateRelaunchGate
    private let activation: OrdinaryWindowActivation
    private var controller: SPUStandardUpdaterController!
    private var showsScheduledUpdateInFocus = false

    static func hasFeed(in bundle: Bundle = .main) -> Bool {
        guard let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String else { return false }
        return !feed.isEmpty
    }

    /// Nil without a feed URL, so that Sparkle never replaces a branch build with a release.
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
        // Sparkle ignores a check while a background check or download runs. That session shows
        // no window, so it never ends with `standardUserDriverWillFinishUpdateSession`, and Mysli
        // would stay regular.
        guard controller.updater.canCheckForUpdates else {
            let alert = NSAlert()
            alert.messageText = "\(Bundle.main.appName) is already checking for updates"
            alert.informativeText = "Try again in a moment."
            alert.addButton(withTitle: "OK")
            NSApp.activate()
            alert.runModal()
            return
        }
        activation.open(self)
        controller.checkForUpdates(nil)
    }
}

extension SparkleUpdater: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard relaunchGate.shouldPostpone(relaunch: installHandler) else { return false }
        Log.updates.notice("The update restarts Mysli when Mysli is idle")
        return true
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        Log.updates.notice("Update check found version \(item.displayVersionString, privacy: .public)")
    }

    /// Sparkle also calls this when a check finds no update.
    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        showsScheduledUpdateInFocus = false
        activation.close(self)
        let nsError = error as NSError
        guard nsError.domain == SUSparkleErrorDomain, nsError.code == Int(SUError.noUpdateError.rawValue) else {
            return Log.updates.error("Update check or update failed: \(ErrorTag(error))")
        }
        let reason = (nsError.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber).flatMap {
            SPUNoUpdateFoundReason(rawValue: $0.int32Value)
        }
        switch reason {
        case .systemIsTooOld, .systemIsTooNew:
            Log.updates.notice("Update check: the newest version does not support this macOS")
        default:
            Log.updates.notice("Update check: up to date")
        }
    }
}

extension SparkleUpdater: @preconcurrency SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                              andInImmediateFocus immediateFocus: Bool) -> Bool {
        showsScheduledUpdateInFocus = immediateFocus
        return true
    }

    /// Sparkle decides when a scheduled update comes to the front. Mysli activates only then,
    /// or for the user's own check.
    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        activation.open(self, activate: state.userInitiated || showsScheduledUpdateInFocus)
    }

    func standardUserDriverWillFinishUpdateSession() {
        showsScheduledUpdateInFocus = false
        activation.close(self)
    }
}
