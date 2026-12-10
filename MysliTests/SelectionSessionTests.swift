import XCTest
@testable import Mysli

@MainActor
final class FakeOverlayPresenter: OverlayPresenting {
    private(set) var presentCount = 0
    private(set) var dismissCount = 0
    private(set) var lastLayout: [ScreenGeometry] = []
    private(set) var lastKeyScreen: ScreenGeometry?
    var makesOverlays = true
    private var handler: ((OverlayEvent) -> Void)?

    func present(on layout: [ScreenGeometry], keyScreen: ScreenGeometry?, handler: @escaping (OverlayEvent) -> Void) -> Bool {
        presentCount += 1
        lastLayout = layout
        lastKeyScreen = keyScreen
        self.handler = handler
        return makesOverlays
    }

    func dismissAll() {
        dismissCount += 1
    }

    func emit(_ event: OverlayEvent) {
        handler?(event)
    }
}

@MainActor
final class SelectionSessionTests: XCTestCase {
    private let screen = ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                        visibleFrame: CGRect(x: 0, y: 25, width: 1440, height: 875))
    private let rightScreen = ScreenGeometry(frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
                                             visibleFrame: CGRect(x: 1440, y: 0, width: 1920, height: 1080))
    private var presenter: FakeOverlayPresenter!
    private var session: SelectionSession!

    override func setUp() {
        super.setUp()
        presenter = FakeOverlayPresenter()
        session = SelectionSession(presenter: presenter)
    }

    /// Starts run() in a child task and yields until the presenter has been
    /// asked to present, so the test can emit overlay events.
    private func startRun(on layout: [ScreenGeometry]? = nil, mouseLocation: CGPoint) async -> Task<SelectionResult, Never> {
        let layout = layout ?? [screen]
        let task = Task { await self.session.run(on: layout, mouseLocation: mouseLocation) }
        for _ in 0..<100 where presenter.presentCount == 0 { await Task.yield() }
        return task
    }

    private var mouseOnScreen: CGPoint {
        CGPoint(x: screen.frame.midX, y: screen.frame.midY)
    }

    // MARK: - Results

    func testRectSelectionCarriesEmittingScreen() async {
        let task = await startRun(mouseLocation: mouseOnScreen)
        let rect = CGRect(x: 10, y: 20, width: 300, height: 200)
        presenter.emit(.rectSelected(rect, screen: screen))
        let result = await task.value
        XCTAssertEqual(result, .rect(rect, on: screen))
    }

    func testWindowSelectionFallsBackToEmittingScreenWhenNoOverlap() async {
        let task = await startRun(mouseLocation: mouseOnScreen)
        let offscreen = CGRect(x: -99999, y: -99999, width: 10, height: 10)
        let info = WindowInfo(windowID: 42, frame: offscreen, ownerName: "Test", layer: 0)
        presenter.emit(.windowSelected(info, screen: screen))
        let result = await task.value
        XCTAssertEqual(result, .window(42, on: screen))
    }

    func testWindowSelectionPicksScreenContainingWindow() async {
        let task = await startRun(on: [screen, rightScreen], mouseLocation: mouseOnScreen)
        let onRight = CGRect(x: rightScreen.frame.midX - 50, y: rightScreen.frame.midY - 50, width: 100, height: 100)
        let info = WindowInfo(windowID: 7, frame: onRight, ownerName: "Test", layer: 0)
        presenter.emit(.windowSelected(info, screen: screen))
        let result = await task.value
        XCTAssertEqual(result, .window(7, on: rightScreen))
    }

    // MARK: - Lifecycle

    func testSecondRunWhileActiveResumesCancelled() async {
        let task = await startRun(mouseLocation: mouseOnScreen)
        let second = await session.run(on: [screen], mouseLocation: mouseOnScreen)
        XCTAssertEqual(second, .cancelled)
        XCTAssertEqual(presenter.presentCount, 1, "second run must not present overlays")
        let rect = CGRect(x: 0, y: 0, width: 5, height: 5)
        presenter.emit(.rectSelected(rect, screen: screen))
        let first = await task.value
        XCTAssertEqual(first, .rect(rect, on: screen), "first run must be unaffected by the second call")
    }

    func testTeardownHappensBeforeResultAndOnce() async {
        let task = await startRun(mouseLocation: mouseOnScreen)
        XCTAssertEqual(presenter.dismissCount, 0)
        presenter.emit(.cancelled)
        let result = await task.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(presenter.dismissCount, 1)
    }

    func testDuplicateEventsResumeOnce() async {
        let task = await startRun(mouseLocation: mouseOnScreen)
        let rect = CGRect(x: 1, y: 2, width: 30, height: 40)
        presenter.emit(.rectSelected(rect, screen: screen))
        presenter.emit(.cancelled) // e.g. Esc still arriving from another overlay
        let result = await task.value
        XCTAssertEqual(result, .rect(rect, on: screen))
        XCTAssertEqual(presenter.dismissCount, 1)
    }

    func testEmptyScreenListResumesCancelled() async {
        let result = await session.run(on: [], mouseLocation: .zero)
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(presenter.presentCount, 0)
    }

    func testNoOverlayMadeCancelsAndAllowsANextRun() async {
        presenter.makesOverlays = false
        let task = Task { await self.session.run(on: [screen], mouseLocation: mouseOnScreen) }
        for _ in 0..<100 where presenter.presentCount == 0 { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        let finishedByItself = presenter.dismissCount == 1
        // Release a hung session so a failing run ends instead of waiting forever.
        if !finishedByItself { presenter.emit(.cancelled) }
        let result = await task.value

        XCTAssertTrue(finishedByItself, "a session with no overlay must not wait for an event")
        XCTAssertEqual(result, .cancelled)

        presenter.makesOverlays = true
        let next = await startRun(mouseLocation: mouseOnScreen)
        for _ in 0..<20 where presenter.presentCount < 2 { await Task.yield() }
        XCTAssertEqual(presenter.presentCount, 2)
        presenter.emit(.cancelled)
        let nextResult = await next.value
        XCTAssertEqual(nextResult, .cancelled)
    }

    // MARK: - Key-screen election

    func testKeyScreenElectionFollowsMouse() async {
        let task = await startRun(mouseLocation: mouseOnScreen)
        XCTAssertEqual(presenter.lastKeyScreen, screen)
        presenter.emit(.cancelled)
        _ = await task.value
    }

    func testNoKeyScreenWhenMouseOutsideAllScreens() async {
        let task = await startRun(mouseLocation: CGPoint(x: -100000, y: -100000))
        XCTAssertEqual(presenter.presentCount, 1)
        XCTAssertNil(presenter.lastKeyScreen)
        presenter.emit(.cancelled)
        _ = await task.value
    }
}
