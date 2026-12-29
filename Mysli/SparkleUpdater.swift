import Cocoa
import Sparkle

/// `Info.plist` sets when Sparkle checks for updates and when it installs them.
@MainActor
final class SparkleUpdater: NSObject, AppUpdating {
    let version: String
    private let relaunchGate: UpdateRelaunchGate
    private let activation: OrdinaryWindowActivation
    private let readyUpdates: ReadyUpdateCoordinator
    private var controller: SPUStandardUpdaterController!
    private var showsScheduledUpdateInFocus = false

    static func hasFeed(in bundle: Bundle = .main) -> Bool {
        guard let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String else { return false }
        return !feed.isEmpty
    }

    /// Nil without a feed URL, so that Sparkle never replaces a branch build with a release.
    static func start(relaunchGate: UpdateRelaunchGate,
                      activation: OrdinaryWindowActivation = .shared,
                      notifier: Notifying = SystemNotifier.shared,
                      bundle: Bundle = .main) -> SparkleUpdater? {
        guard hasFeed(in: bundle) else { return nil }
        return SparkleUpdater(version: bundle.shortVersion, relaunchGate: relaunchGate,
                              activation: activation, notifier: notifier)
    }

    private init(version: String, relaunchGate: UpdateRelaunchGate,
                 activation: OrdinaryWindowActivation, notifier: Notifying) {
        self.version = version
        self.relaunchGate = relaunchGate
        self.activation = activation
        self.readyUpdates = ReadyUpdateCoordinator(relaunchGate: relaunchGate, notifier: notifier)
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
    }

    var isAvailable: Bool { true }
    var readyUpdate: ReadyUpdate? { readyUpdates.readyUpdate }
    var onReadyUpdateChange: (() -> Void)? {
        get { readyUpdates.onChange }
        set { readyUpdates.onChange = newValue }
    }

    var installsAutomatically: Bool {
        get { controller.updater.automaticallyDownloadsUpdates }
        set { controller.updater.automaticallyDownloadsUpdates = newValue }
    }

    func restartToInstallUpdate() {
        readyUpdates.restartToInstall()
    }

    func checkForUpdates() {
        if let ready = readyUpdates.readyUpdate {
            activation.open(self)
            defer { activation.close(self) }
            let alert = NSAlert()
            let appName = Bundle.main.appName
            switch ready {
            case .ready(let version):
                alert.messageText = "\(appName) \(version) is ready to install"
                alert.informativeText = "Restart \(appName) to install the update. Restarting clears your clipboard history."
                alert.addButton(withTitle: "Restart to Update")
                alert.addButton(withTitle: "Later")
                NSApp.activate()
                if alert.runModal() == .alertFirstButtonReturn {
                    readyUpdates.restartToInstall()
                }
            case .waitingForIdle(let version):
                alert.messageText = "\(appName) \(version) will install when idle"
                alert.informativeText = "\(appName) will restart automatically as soon as your current work finishes."
                alert.addButton(withTitle: "OK")
                NSApp.activate()
                alert.runModal()
            }
            return
        }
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
    /// Returning true stalls Sparkle's scheduler while keeping the ready update in Mysli's UI
    /// until the user chooses Restart to Update (or quits).
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        Log.updates.notice("Update \(item.displayVersionString, privacy: .public) is ready to install")
        readyUpdates.markReady(version: item.displayVersionString, install: immediateInstallHandler)
        return true
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard relaunchGate.shouldPostpone(relaunch: installHandler) else { return false }
        readyUpdates.markWaitingForIdle()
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
        readyUpdates.clear()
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

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        readyUpdates.clear()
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
