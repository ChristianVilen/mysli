import XCTest
@testable import Mysli

final class KeepAwakeControllerTests: XCTestCase {
    private var clock: Date!
    private var preventer: FakeSleepPreventer!
    private var expiry: TestWakeExpiry!
    private var manager: WakeManager!
    private var rekku: FakeRekkuAwakeObserver!
    private var notifier: FakeNotifier!
    private var workspaceCenter: NotificationCenter!
    private var controller: KeepAwakeController!
    private var menu: NSMenu!

    override func setUp() {
        super.setUp()
        clock = Date(timeIntervalSince1970: 1_000_000)
        preventer = FakeSleepPreventer()
        expiry = TestWakeExpiry()
        manager = WakeManager(preventer: preventer, now: { self.clock }, scheduleExpiry: expiry.schedule)
        rekku = FakeRekkuAwakeObserver()
        notifier = FakeNotifier()
        workspaceCenter = NotificationCenter()
        controller = KeepAwakeController(wakeManager: manager, now: { self.clock }, keepDisplayAwake: true,
                                         notifier: notifier, rekku: rekku, appName: "Mysli RC",
                                         workspaceNotificationCenter: workspaceCenter)
        menu = NSMenu()
        controller.buildMenuSection(into: menu)
    }

    override func tearDown() {
        controller.stopObserving()
        controller.deactivate()
        super.tearDown()
    }

    // MARK: - Panel lookups

    private var panel: KeepAwakePanelView { controller.panelView }

    private var turnOffItem: NSMenuItem {
        menu.items.first { $0.title == "Turn Off" }!
    }

    private var cancelRekkuTimerItem: NSMenuItem {
        menu.items.first { $0.title == "Cancel Rekku Timer" }!
    }

    private var rekkuStatusItem: NSMenuItem? {
        menu.items.first { $0.title.hasPrefix("Rekku · ") && !$0.isHidden }
    }

    /// Chip indices follow `KeepAwakeController.presets` order.
    private func chipIndex(_ chip: String) -> Int {
        KeepAwakeController.presets.firstIndex { $0.chip == chip }!
    }

    /// Drives the panel's segmented control exactly as a click would.
    private func clickChip(_ chip: String) {
        panel.durationControl.selectedSegment = chipIndex(chip)
        panel.durationClicked(panel.durationControl)
    }

    /// Invokes an item's target/action exactly as a click would, without
    /// needing a live menu tracking session.
    private func click(_ item: NSMenuItem) {
        _ = item.target?.perform(item.action, with: item)
    }

    // MARK: - Clicking chips (exercises index → preset decode)

    func testClickingIndefiniteChipActivatesAndSelectsIt() {
        clickChip("∞")

        XCTAssertTrue(controller.isActive)
        XCTAssertEqual(preventer.beginCount, 1)
        XCTAssertFalse(turnOffItem.isHidden)
        XCTAssertEqual(panel.durationControl.selectedSegment, chipIndex("∞"))
    }

    func testActivateTimedSelectsMatchingChipAndShowsCountdown() {
        controller.activate(.timed(30 * 60))

        XCTAssertTrue(controller.isActive)
        XCTAssertEqual(panel.durationControl.selectedSegment, chipIndex("30m"))
    }

    func testCountdownTitleTracksTheInjectedClock() throws {
        let header = try XCTUnwrap(menu.items.first { $0.isSectionHeader })
        controller.activate(.timed(60 * 60))
        XCTAssertEqual(header.title, "Awake · 1h left")

        clock = clock.addingTimeInterval(15 * 60)
        controller.menuWillOpen()
        XCTAssertEqual(header.title, "Awake · 45 min left")
    }

    // MARK: - Turn off

    func testClickingTurnOffDeactivates() {
        controller.activate(.indefinite)
        click(turnOffItem)

        XCTAssertFalse(controller.isActive)
        XCTAssertEqual(preventer.endCount, 1)
        XCTAssertTrue(turnOffItem.isHidden)
        XCTAssertEqual(panel.durationControl.selectedSegment, -1)
    }

    // MARK: - Keep display awake preference

    func testMenuDisplayToggleKeepsTheCurrentSessionAndExpiry() throws {
        let toggle = try XCTUnwrap(menu.items.first { $0.title == "Keep screen on" })
        XCTAssertEqual(toggle.state, .on)
        clickChip("1h")
        let expiry = manager.session?.expiresAt
        clock = clock.addingTimeInterval(60)
        click(toggle)
        XCTAssertEqual(toggle.state, .off)
        XCTAssertEqual(preventer.lastKeepDisplayAwake, false)
        XCTAssertEqual(manager.session?.expiresAt, expiry)
        XCTAssertTrue(controller.isActive)
        click(toggle)
        XCTAssertEqual(toggle.state, .on)
        XCTAssertEqual(preventer.lastKeepDisplayAwake, true)
        XCTAssertEqual(manager.session?.expiresAt, expiry)
    }

    func testMenuDisplayToggleReportsTheChoiceWithoutStartingASession() throws {
        var reported: [Bool] = []
        controller.onDisplayAwakeChanged = { reported.append($0) }
        let toggle = try XCTUnwrap(menu.items.first { $0.title == "Keep screen on" })
        click(toggle)
        XCTAssertEqual(reported, [false])
        XCTAssertFalse(controller.isActive)
        XCTAssertEqual(preventer.beginCount, 0)
    }

    // MARK: - State-change hook (drives the status-bar icon)

    func testOnStateChangeFiresOnActivateAndDeactivate() {
        var changes = 0
        controller.onStateChange = { changes += 1 }

        controller.activate(.indefinite)
        XCTAssertEqual(changes, 1)

        controller.deactivate()
        XCTAssertEqual(changes, 2)
    }

    // MARK: - formatRemaining boundaries

    func testFormatRemaining() {
        XCTAssertEqual(KeepAwakeController.formatRemaining(0), "less than a minute left")
        XCTAssertEqual(KeepAwakeController.formatRemaining(59), "1 min left")
        XCTAssertEqual(KeepAwakeController.formatRemaining(25 * 60), "25 min left")
        XCTAssertEqual(KeepAwakeController.formatRemaining(60 * 60), "1h left")
        XCTAssertEqual(KeepAwakeController.formatRemaining(61 * 60), "1h 1m left")
        XCTAssertEqual(KeepAwakeController.formatRemaining(2 * 60 * 60), "2h left")
    }

    // MARK: - Rekku integration

    func testRekkuInactiveHidesStatusAndCancelItems() {
        XCTAssertFalse(controller.isActive)
        XCTAssertNil(rekkuStatusItem)
        XCTAssertTrue(cancelRekkuTimerItem.isHidden)
    }

    func testRekkuAgentsOnlyShowsStatusAndActivatesIndicatorWithoutCancelItem() {
        var changes = 0
        controller.onStateChange = { changes += 1 }

        rekku.setState(RekkuAwakeState(activeAgents: 1, manualUntil: nil))
        XCTAssertTrue(controller.isActive)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(rekkuStatusItem?.title, "Rekku · 1 agent active")
        XCTAssertEqual(rekkuStatusItem?.isEnabled, false)
        XCTAssertTrue(cancelRekkuTimerItem.isHidden)
        XCTAssertTrue(turnOffItem.isHidden)

        rekku.setState(RekkuAwakeState(activeAgents: 2, manualUntil: nil))
        XCTAssertEqual(rekkuStatusItem?.title, "Rekku · 2 agents active")
        XCTAssertTrue(cancelRekkuTimerItem.isHidden)
    }

    func testRekkuManualTimerOnlyShowsCountdownAndCancelItem() {
        let expiry = clock.addingTimeInterval(105 * 60)
        rekku.setState(RekkuAwakeState(activeAgents: 0, manualUntil: expiry))

        XCTAssertTrue(controller.isActive)
        XCTAssertEqual(rekkuStatusItem?.title, "Rekku · 1h 45m left")
        XCTAssertFalse(cancelRekkuTimerItem.isHidden)

        click(cancelRekkuTimerItem)
        XCTAssertEqual(rekku.cancelCount, 1)
    }

    func testRekkuBothAgentsAndManualTimerShowsCombinedStatusAndCancelItem() {
        let expiry = clock.addingTimeInterval(105 * 60)
        rekku.setState(RekkuAwakeState(activeAgents: 2, manualUntil: expiry))

        XCTAssertTrue(controller.isActive)
        XCTAssertEqual(rekkuStatusItem?.title, "Rekku · 2 agents active · 1h 45m left")
        XCTAssertFalse(cancelRekkuTimerItem.isHidden)
    }

    func testIsActiveCombinesMysliAndRekkuIndependently() {
        controller.activate(.indefinite)
        rekku.setState(RekkuAwakeState(activeAgents: 1, manualUntil: nil))
        XCTAssertTrue(controller.isActive)

        controller.deactivate()
        XCTAssertTrue(controller.isActive)
        XCTAssertTrue(turnOffItem.isHidden)
        XCTAssertEqual(rekkuStatusItem?.title, "Rekku · 1 agent active")

        rekku.setState(.inactive)
        XCTAssertFalse(controller.isActive)
        XCTAssertNil(rekkuStatusItem)
    }

    func testActiveSessionLabelIgnoresRekkuOnlyStateAndSelectRequestsPermissionForTimedSessions() {
        XCTAssertNil(controller.activeSessionLabel)

        rekku.setState(RekkuAwakeState(activeAgents: 2, manualUntil: clock.addingTimeInterval(30 * 60)))
        XCTAssertTrue(controller.isActive)
        XCTAssertNil(controller.activeSessionLabel)

        controller.select(.indefinite)
        XCTAssertEqual(controller.activeSessionLabel, "On")
        XCTAssertEqual(notifier.permissionRequests, 0)

        controller.select(.timed(60 * 60))
        XCTAssertEqual(controller.activeSessionLabel, "1h left")
        XCTAssertEqual(notifier.permissionRequests, 1)

        clock = clock.addingTimeInterval(15 * 60)
        XCTAssertEqual(controller.activeSessionLabel, "45 min left")

        controller.deactivate()
        XCTAssertNil(controller.activeSessionLabel)
    }

    func testMenuOpenAndTickRefreshRekkuAndDetectExpiredTimer() {
        let expiry = clock.addingTimeInterval(60)
        rekku.setState(RekkuAwakeState(activeAgents: 0, manualUntil: expiry))
        var changes = 0
        controller.onStateChange = { changes += 1 }

        controller.menuWillOpen()
        XCTAssertEqual(rekku.refreshCount, 1)
        XCTAssertEqual(changes, 0)

        clock = expiry.addingTimeInterval(1)
        controller.menuTick()
        XCTAssertEqual(rekku.refreshCount, 2)
        XCTAssertFalse(controller.isActive)
        XCTAssertNil(rekkuStatusItem)
        XCTAssertTrue(cancelRekkuTimerItem.isHidden)
        XCTAssertEqual(changes, 1)
    }

    func testExpiryPostsEndedNotificationWithInjectedAppName() {
        controller.activate(.timed(30 * 60))
        XCTAssertTrue(expiry.isPending)

        expiry.fire()

        XCTAssertFalse(controller.isActive)
        XCTAssertEqual(notifier.posted.count, 1)
        XCTAssertEqual(notifier.posted.first?.title, "Mysli RC")
        XCTAssertEqual(notifier.posted.first?.body, "Keep-awake ended — your Mac can sleep again.")
    }

    func testMenuWillOpenAndMenuTickExpirePastDueSessionWhenSleepPausedTimer() throws {
        let header = try XCTUnwrap(menu.items.first { $0.isSectionHeader })
        controller.activate(.timed(30 * 60))
        var stateChanges = 0
        controller.onStateChange = { stateChanges += 1 }

        // Advance the wall clock past `expiresAt` without firing the run-loop timer.
        clock = clock.addingTimeInterval(31 * 60)
        controller.menuWillOpen()

        XCTAssertFalse(controller.isActive)
        XCTAssertFalse(expiry.isPending)
        XCTAssertEqual(preventer.endCount, 1)
        XCTAssertEqual(header.title, "Keep Awake")
        XCTAssertEqual(stateChanges, 1)
        XCTAssertEqual(notifier.posted.count, 1)

        // Verify `menuTick()` does the same check.
        controller.activate(.timed(60 * 60))
        clock = clock.addingTimeInterval(60 * 60)
        controller.menuTick()

        XCTAssertFalse(controller.isActive)
        XCTAssertEqual(preventer.endCount, 2)
        XCTAssertEqual(notifier.posted.count, 2)
    }

    func testSystemWakeReschedulesRemainingTimeAndExpiresPastDueSession() {
        controller.startObserving()
        controller.activate(.timed(60 * 60))
        XCTAssertEqual(expiry.intervals, [3600])

        // Waking 20 minutes into a 1-hour session reschedules the timer for the remaining 40 minutes.
        clock = clock.addingTimeInterval(20 * 60)
        workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(controller.isActive)
        XCTAssertEqual(expiry.intervals, [3600, 2400])
        XCTAssertEqual(notifier.posted.count, 0)

        // Waking after the remaining 40 minutes have elapsed expires immediately.
        clock = clock.addingTimeInterval(45 * 60)
        workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertFalse(controller.isActive)
        XCTAssertFalse(preventer.isPreventing)
        XCTAssertEqual(notifier.posted.count, 1)
        XCTAssertEqual(notifier.posted.first?.title, "Mysli RC")
    }

    /// Writes PNGs of the duration chips, idle and running, in light and dark, when
    /// MYSLI_KEEP_AWAKE_SNAPSHOTS names a folder. The other rows of the section are native menu
    /// items, which only the open menu draws:
    ///
    ///     TEST_RUNNER_MYSLI_KEEP_AWAKE_SNAPSHOTS="$HOME/keep-awake-snapshots" xcodebuild -project Mysli.xcodeproj \
    ///         -scheme Mysli test -only-testing:MysliTests/KeepAwakeControllerTests/testWritesAPictureOfIdleAndRunning
    @MainActor
    func testWritesAPictureOfIdleAndRunning() throws {
        let folder = try pictureFolder("MYSLI_KEEP_AWAKE_SNAPSHOTS",
                                       skipMessage: "Set MYSLI_KEEP_AWAKE_SNAPSHOTS to a folder to write pictures of the Keep Awake chips.")
        try writePictures(of: panel, named: "01-idle", in: folder)
        controller.activate(.timed(60 * 60))
        try writePictures(of: panel, named: "02-running", in: folder)
    }
}

private final class FakeRekkuAwakeObserver: RekkuAwakeObserving {
    private(set) var state: RekkuAwakeState = .inactive
    var onStateChange: (() -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var refreshCount = 0
    private(set) var cancelCount = 0

    func start() { startCount += 1 }
    func stop() { stopCount += 1 }
    func refresh() { refreshCount += 1 }
    func cancelManualTimer() { cancelCount += 1 }

    func setState(_ newState: RekkuAwakeState) {
        state = newState
        onStateChange?()
    }
}

private final class TestWakeExpiry {
    private(set) var intervals: [TimeInterval] = []
    private var pending: (id: Int, work: () -> Void)?
    var isPending: Bool { pending != nil }

    func schedule(_ interval: TimeInterval, _ work: @escaping () -> Void) -> () -> Void {
        intervals.append(interval)
        let id = intervals.count
        pending = (id, work)
        return { [weak self] in
            if self?.pending?.id == id { self?.pending = nil }
        }
    }

    func fire() {
        let work = pending?.work
        pending = nil
        work?()
    }
}
