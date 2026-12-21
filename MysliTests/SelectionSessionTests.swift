import XCTest
@testable import Mysli

@MainActor
final class FakeOverlayPresenter: OverlayPresenting {
    private(set) var presentCount = 0
    private(set) var dismissCount = 0
    private(set) var lastLayout: [ScreenGeometry] = []
    private(set) var lastKeyScreen: ScreenGeometry?
    var makesOverlays = true
    var onPresent: (() -> Void)?
    private var handler: ((OverlayEvent) -> Void)?

    func present(on layout: [ScreenGeometry], keyScreen: ScreenGeometry?, backdrops: [CGImage?], handler: @escaping (OverlayEvent) -> Void) -> Bool {
        presentCount += 1
        lastLayout = layout
        lastKeyScreen = keyScreen
        self.handler = handler
        onPresent?()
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

    /// Starts run() in a child task and resumes once the presenter has been
    /// asked to present, so the test can emit overlay events deterministically.
    private func startRun(on layout: [ScreenGeometry]? = nil, mouseLocation: CGPoint) async -> Task<SelectionResult, Never> {
        let layout = layout ?? [screen]
        var task: Task<SelectionResult, Never>!
        await withCheckedContinuation { (presented: CheckedContinuation<Void, Never>) in
            presenter.onPresent = {
                self.presenter.onPresent = nil
                presented.resume()
            }
            task = Task { await self.session.run(on: layout, mouseLocation: mouseLocation) }
        }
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
        let result = await session.run(on: [screen], mouseLocation: mouseOnScreen)

        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(presenter.presentCount, 1)
        XCTAssertEqual(presenter.dismissCount, 1)

        presenter.makesOverlays = true
        let next = await startRun(mouseLocation: mouseOnScreen)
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

    // MARK: - OverlayPresenter multi-display wiring

    private func makeRealOverlaySession(
        windowListProvider: WindowListProvider = MockWindowListProvider(),
        shouldCreate: @escaping (ScreenGeometry) -> Bool = { _ in true },
        configure: @escaping (OverlayWindow) -> Void = { _ in },
        activateApp: @escaping @MainActor () -> Void = {},
        captureFrontmostAppRestore: @escaping @MainActor () -> (() -> Void)? = { nil },
        orderFrontOverlay: @escaping @MainActor (OverlayWindow) -> Void = { _ in },
        makeKeyOverlay: @escaping @MainActor (OverlayWindow) -> Void = { overlay in
            overlay.makeFirstResponder(overlay.selectionView)
        },
        closeOverlay: @escaping @MainActor (OverlayWindow) -> Void = { $0.close() }
    ) throws -> (presenter: OverlayPresenter, session: SelectionSession) {
        guard let hostScreen = NSScreen.screens.first else {
            throw XCTSkip("Requires an active display")
        }
        let realPresenter = OverlayPresenter(
            windowListProvider: windowListProvider,
            makeOverlay: { geometry, backdrop in
                guard shouldCreate(geometry) else { return nil }
                let overlay = OverlayWindow(screen: hostScreen, backdrop: backdrop)
                overlay.setFrame(geometry.frame, display: false)
                overlay.selectionView.frame = NSRect(origin: .zero, size: geometry.frame.size)
                configure(overlay)
                return overlay
            },
            activateApp: activateApp,
            captureFrontmostAppRestore: captureFrontmostAppRestore,
            orderFrontOverlay: orderFrontOverlay,
            makeKeyOverlay: makeKeyOverlay,
            closeOverlay: closeOverlay
        )
        return (realPresenter, SelectionSession(presenter: realPresenter))
    }

    private func startRealRun(
        windowListProvider: WindowListProvider = MockWindowListProvider(),
        shouldCreate: @escaping (ScreenGeometry) -> Bool = { _ in true },
        configure: @escaping (OverlayWindow) -> Void = { _ in },
        activateApp: @escaping @MainActor () -> Void = {},
        captureFrontmostAppRestore: @escaping @MainActor () -> (() -> Void)? = { nil },
        orderFrontOverlay: @escaping @MainActor (OverlayWindow) -> Void = { _ in },
        makeKeyOverlay: @escaping @MainActor (OverlayWindow) -> Void = { overlay in
            overlay.makeFirstResponder(overlay.selectionView)
        },
        closeOverlay: @escaping @MainActor (OverlayWindow) -> Void = { $0.close() },
        layout: [ScreenGeometry],
        mouseLocation: CGPoint,
        backdrops: [CGImage?] = []
    ) async throws -> (presenter: OverlayPresenter, task: Task<SelectionResult, Never>) {
        var onReady: (() -> Void)?
        let (realPresenter, realSession) = try makeRealOverlaySession(
            windowListProvider: windowListProvider,
            shouldCreate: shouldCreate,
            configure: configure,
            activateApp: activateApp,
            captureFrontmostAppRestore: captureFrontmostAppRestore,
            orderFrontOverlay: orderFrontOverlay,
            makeKeyOverlay: { overlay in
                makeKeyOverlay(overlay)
                onReady?()
                onReady = nil
            },
            closeOverlay: closeOverlay
        )
        var task: Task<SelectionResult, Never>!
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            onReady = { ready.resume() }
            task = Task {
                await realSession.run(on: layout, mouseLocation: mouseLocation, backdrops: backdrops)
            }
        }
        return (realPresenter, task)
    }

    func testOverlayPresenterFallsBackToFirstOverlayWhenKeyScreenIsNil() async throws {
        var keyOverlays: [OverlayWindow] = []
        let (realPresenter, runTask) = try await startRealRun(
            makeKeyOverlay: { overlay in
                keyOverlays.append(overlay)
                overlay.makeFirstResponder(overlay.selectionView)
            },
            layout: [screen, rightScreen],
            mouseLocation: CGPoint(x: -50_000, y: -50_000)
        )
        defer { if !realPresenter.overlayWindows.isEmpty { realPresenter.dismissAll() } }

        let firstOverlay = try XCTUnwrap(realPresenter.overlayWindows.first)
        XCTAssertEqual(keyOverlays.count, 1)
        XCTAssertTrue(keyOverlays.first === firstOverlay)
        XCTAssertTrue(firstOverlay.firstResponder === firstOverlay.selectionView)

        let esc = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        firstOverlay.selectionView.keyDown(with: esc)

        let result = await runTask.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertTrue(realPresenter.overlayWindows.isEmpty)
    }

    func testOverlayPresenterElectsRightScreenAsKeyAndFallsBackWhenKeyScreenVanishes() async throws {
        let rightMouse = CGPoint(x: rightScreen.frame.midX, y: rightScreen.frame.midY)
        var keyOverlays: [OverlayWindow] = []
        let (bothPresenter, bothTask) = try await startRealRun(
            makeKeyOverlay: { overlay in
                keyOverlays.append(overlay)
                overlay.makeFirstResponder(overlay.selectionView)
            },
            layout: [screen, rightScreen],
            mouseLocation: rightMouse
        )
        defer { if !bothPresenter.overlayWindows.isEmpty { bothPresenter.dismissAll() } }

        XCTAssertEqual(bothPresenter.overlayWindows.count, 2)
        XCTAssertTrue(keyOverlays.first === bothPresenter.overlayWindows[1])
        XCTAssertTrue(bothPresenter.overlayWindows[1].firstResponder === bothPresenter.overlayWindows[1].selectionView)
        bothPresenter.overlayWindows[1].selectionView.onCancel?()
        _ = await bothTask.value

        var fallbackKeyOverlays: [OverlayWindow] = []
        let (fallbackPresenter, fallbackTask) = try await startRealRun(
            shouldCreate: { $0 == self.screen },
            makeKeyOverlay: { overlay in
                fallbackKeyOverlays.append(overlay)
                overlay.makeFirstResponder(overlay.selectionView)
            },
            layout: [screen, rightScreen],
            mouseLocation: rightMouse
        )
        defer { if !fallbackPresenter.overlayWindows.isEmpty { fallbackPresenter.dismissAll() } }

        XCTAssertEqual(fallbackPresenter.overlayWindows.count, 1)
        XCTAssertTrue(fallbackKeyOverlays.first === fallbackPresenter.overlayWindows[0])
        fallbackPresenter.overlayWindows[0].selectionView.onCancel?()
        _ = await fallbackTask.value
    }

    func testOverlayPresenterSynchronizesModeAcrossDisplaysAndSelectsSecondDisplayWindow() async throws {
        let provider = MockWindowListProvider()
        let rightWindowFrame = CGRect(x: rightScreen.frame.midX - 100, y: rightScreen.frame.midY - 80, width: 200, height: 160)
        provider.windows = [
            WindowInfo(windowID: 99, frame: rightWindowFrame, ownerName: "Preview", layer: 0)
        ]
        var pointer = mouseOnScreen
        let (realPresenter, runTask) = try await startRealRun(
            windowListProvider: provider,
            configure: { overlay in overlay.selectionView.pointerLocation = { pointer } },
            layout: [screen, rightScreen],
            mouseLocation: mouseOnScreen
        )
        defer { if !realPresenter.overlayWindows.isEmpty { realPresenter.dismissAll() } }
        XCTAssertEqual(realPresenter.overlayWindows.count, 2)

        let primaryOverlay = realPresenter.overlayWindows[0]
        let secondaryOverlay = realPresenter.overlayWindows[1]

        let space = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: " ",
            charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ))
        primaryOverlay.selectionView.keyDown(with: space)

        XCTAssertEqual(primaryOverlay.selectionView.mode, .windowCapture)
        XCTAssertEqual(secondaryOverlay.selectionView.mode, .windowCapture)
        XCTAssertEqual(provider.callCount, 1)

        pointer = CGPoint(x: rightWindowFrame.midX, y: rightWindowFrame.midY)
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ))
        secondaryOverlay.selectionView.mouseUp(with: click)

        let result = await runTask.value
        XCTAssertEqual(result, .window(99, on: rightScreen))
    }

    func testOverlayPresenterAssignsBackdropsPerScreenAndClearsOnDismiss() async throws {
        let leftBackdrop = MockScreenCapture.makeImage(width: 4, height: 4, red: 1, green: 0, blue: 0)
        var createdOverlays: [OverlayWindow] = []
        let (realPresenter, runTask) = try await startRealRun(
            configure: { createdOverlays.append($0) },
            makeKeyOverlay: { _ in },
            layout: [screen, rightScreen],
            mouseLocation: mouseOnScreen,
            // Short backdrops array: trailing screen must receive nil safely.
            backdrops: [leftBackdrop]
        )
        defer { if !realPresenter.overlayWindows.isEmpty { realPresenter.dismissAll() } }
        XCTAssertEqual(realPresenter.overlayWindows.count, 2)
        XCTAssertEqual(createdOverlays.count, 2)

        XCTAssertTrue(realPresenter.overlayWindows[0].selectionView.backdrop === leftBackdrop)
        XCTAssertNil(realPresenter.overlayWindows[1].selectionView.backdrop)

        realPresenter.overlayWindows[0].selectionView.onCancel?()
        let result = await runTask.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertNil(createdOverlays[0].selectionView.backdrop)
        XCTAssertNil(createdOverlays[1].selectionView.backdrop)
    }

    func testOverlayPresenterKeepsBackdropAlignedWhenEarlierScreenVanishes() async throws {
        let leftBackdrop = MockScreenCapture.makeImage(width: 4, height: 4, red: 1, green: 0, blue: 0)
        let rightBackdrop = MockScreenCapture.makeImage(width: 4, height: 4, red: 0, green: 1, blue: 0)
        let (realPresenter, runTask) = try await startRealRun(
            shouldCreate: { $0 == self.rightScreen },
            makeKeyOverlay: { _ in },
            layout: [screen, rightScreen],
            mouseLocation: mouseOnScreen,
            backdrops: [leftBackdrop, rightBackdrop]
        )
        defer { if !realPresenter.overlayWindows.isEmpty { realPresenter.dismissAll() } }
        let soleOverlay = try XCTUnwrap(realPresenter.overlayWindows.first)
        XCTAssertEqual(realPresenter.overlayWindows.count, 1)
        XCTAssertTrue(soleOverlay.selectionView.backdrop === rightBackdrop)

        soleOverlay.selectionView.onCancel?()
        _ = await runTask.value
    }

    func testOverlayPresenterOrdersFrontBeforeActivatingRestoresBeforeClosingAndDismissesIdempotently() async throws {
        var events: [String] = []
        var created: [OverlayWindow] = []
        let labelFor: (OverlayWindow) -> Int = { overlay in
            created.firstIndex { $0 === overlay } ?? -1
        }
        let (realPresenter, runTask) = try await startRealRun(
            configure: { created.append($0) },
            activateApp: { events.append("activateMysli") },
            captureFrontmostAppRestore: {
                events.append("captureFrontmost")
                return { events.append("restorePrevious") }
            },
            orderFrontOverlay: { events.append("orderFront:\(labelFor($0))") },
            makeKeyOverlay: { events.append("makeKey:\(labelFor($0))") },
            closeOverlay: {
                events.append("close:\(labelFor($0))")
                $0.close()
            },
            layout: [screen, rightScreen],
            mouseLocation: mouseOnScreen
        )
        defer { if !realPresenter.overlayWindows.isEmpty { realPresenter.dismissAll() } }

        XCTAssertEqual(events, [
            "captureFrontmost",
            "orderFront:0",
            "orderFront:1",
            "activateMysli",
            "makeKey:0",
        ])

        realPresenter.overlayWindows[0].selectionView.onSelection?(CGRect(x: 10, y: 10, width: 100, height: 80))
        _ = await runTask.value

        XCTAssertEqual(events, [
            "captureFrontmost",
            "orderFront:0",
            "orderFront:1",
            "activateMysli",
            "makeKey:0",
            "restorePrevious",
            "close:0",
            "close:1",
        ])

        // A second dismissAll() must be a no-op.
        realPresenter.dismissAll()
        XCTAssertEqual(events.count, 8)
    }

    func testOverlayPresenterSkipsCaptureActivateAndRestoreWhenNoOverlayIsMade() async throws {
        var events: [String] = []
        let (realPresenter, realSession) = try makeRealOverlaySession(
            shouldCreate: { _ in false },
            activateApp: { events.append("activateMysli") },
            captureFrontmostAppRestore: {
                events.append("captureFrontmost")
                return { events.append("restorePrevious") }
            },
            orderFrontOverlay: { _ in events.append("orderFront") },
            makeKeyOverlay: { _ in events.append("makeKey") },
            closeOverlay: { _ in events.append("close") }
        )

        let result = await realSession.run(on: [screen], mouseLocation: mouseOnScreen)
        XCTAssertEqual(result, .cancelled)
        XCTAssertTrue(events.isEmpty)
        realPresenter.dismissAll()
        XCTAssertTrue(events.isEmpty)
    }
}
