import XCTest
@testable import Mysli

@MainActor
final class ReadyUpdateCoordinatorTests: XCTestCase {
    private var activity = UpdateRelaunchGate.Activity()
    private var checks: [@MainActor () -> Void] = []
    private var notifier: FakeNotifier!

    override func setUp() {
        super.setUp()
        activity = UpdateRelaunchGate.Activity()
        checks = []
        notifier = FakeNotifier()
    }

    private func makeCoordinator() -> ReadyUpdateCoordinator {
        let gate = UpdateRelaunchGate(
            activity: { [unowned self] in activity },
            schedule: { [unowned self] _, check in checks.append(check) }
        )
        return ReadyUpdateCoordinator(relaunchGate: gate, notifier: notifier, appName: { "Mysli" })
    }

    private func runDueChecks() {
        let due = checks
        checks = []
        due.forEach { $0() }
    }

    func testMarkReadyUpdatesStateNotifiesChangeAndPostsOnePassiveNotification() {
        let coordinator = makeCoordinator()
        var changes = 0
        coordinator.onChange = { changes += 1 }

        coordinator.markReady(version: "1.3.0") {}

        XCTAssertEqual(coordinator.readyUpdate, .ready(version: "1.3.0"))
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(notifier.permissionRequests, 0)
        XCTAssertEqual(notifier.posted.count, 1)
        XCTAssertEqual(notifier.posted.first?.title, "Mysli 1.3.0 is ready")
        XCTAssertEqual(notifier.posted.first?.body, "Click to restart Mysli and install the update.")
        XCTAssertEqual(notifier.posted.first?.click, .restartToUpdate)
    }

    func testDuplicateMarkReadyForSameVersionUpdatesInstallHandlerWithoutDuplicateNotice() {
        let coordinator = makeCoordinator()
        var changes = 0
        var firstCalls = 0
        var secondCalls = 0
        coordinator.onChange = { changes += 1 }

        coordinator.markReady(version: "1.3.0") { firstCalls += 1 }
        coordinator.markReady(version: "1.3.0") { secondCalls += 1 }

        XCTAssertEqual(changes, 1)
        XCTAssertEqual(notifier.posted.count, 1)

        coordinator.restartToInstall()
        XCTAssertEqual(firstCalls, 0)
        XCTAssertEqual(secondCalls, 1)
    }

    func testRestartToInstallWhileIdleInvokesHandlerImmediately() {
        let coordinator = makeCoordinator()
        var installs = 0
        coordinator.markReady(version: "1.3.0") { installs += 1 }

        coordinator.restartToInstall()

        XCTAssertEqual(installs, 1)
        XCTAssertEqual(coordinator.readyUpdate, .ready(version: "1.3.0"))
        XCTAssertTrue(checks.isEmpty)
    }

    func testRestartToInstallWhileBusyWaitsForIdleIgnoresRepeatClicksAndInstallsOnce() {
        activity.recorder = .recording
        let coordinator = makeCoordinator()
        var changes = 0
        var installs = 0
        coordinator.onChange = { changes += 1 }
        coordinator.markReady(version: "1.3.0") { installs += 1 }

        coordinator.restartToInstall()
        XCTAssertEqual(coordinator.readyUpdate, .waitingForIdle(version: "1.3.0"))
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(installs, 0)

        coordinator.restartToInstall()
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(installs, 0)

        runDueChecks()
        XCTAssertEqual(installs, 0)

        activity.recorder = .idle
        runDueChecks()
        XCTAssertEqual(installs, 1)

        runDueChecks()
        XCTAssertEqual(installs, 1)
    }

    func testMarkWaitingForIdleTransitionsOnlyFromReady() {
        let coordinator = makeCoordinator()
        var changes = 0
        coordinator.onChange = { changes += 1 }

        coordinator.markWaitingForIdle()
        XCTAssertNil(coordinator.readyUpdate)
        XCTAssertEqual(changes, 0)

        coordinator.markReady(version: "1.3.0") {}
        coordinator.markWaitingForIdle()
        XCTAssertEqual(coordinator.readyUpdate, .waitingForIdle(version: "1.3.0"))
        XCTAssertEqual(changes, 2)

        coordinator.markWaitingForIdle()
        XCTAssertEqual(changes, 2)
    }

    func testClearResetsStateNotifiesChangeAndIgnoresLaterRestartCalls() {
        let coordinator = makeCoordinator()
        var changes = 0
        var installs = 0
        coordinator.onChange = { changes += 1 }

        coordinator.clear()
        XCTAssertEqual(changes, 0)

        coordinator.markReady(version: "1.3.0") { installs += 1 }
        coordinator.clear()
        XCTAssertNil(coordinator.readyUpdate)
        XCTAssertEqual(changes, 2)

        coordinator.restartToInstall()
        XCTAssertEqual(installs, 0)
    }
}
