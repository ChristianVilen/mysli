import AppKit
import Foundation
import Testing
@testable import Mysli

@MainActor
final class FakeSelection: SelectionRunning {
    var result: SelectionResult = .cancelled
    var onRun: (() -> Void)?
    private(set) var runCount = 0
    private(set) var lastBackdrops: [CGImage?] = []

    func run(on layout: [ScreenGeometry], mouseLocation: CGPoint, backdrops: [CGImage?]) async -> SelectionResult {
        runCount += 1
        lastBackdrops = backdrops
        onRun?()
        return result
    }
}

final class FakeCapture: CaptureProviding {
    var result: CaptureResult?
    /// Per-screen frozen images returned by `freeze(...)`. When nil, returns a
    /// 1x1 frozen image per screen so interactive tests exercise the normal frozen path.
    var frozenImages: [CapturedImage?]?
    var onFreeze: (() async -> Void)?
    /// Thrown in place of `result`, as when the screenshot could not be saved.
    var saveError: Error?
    var freezeError: Error?
    private(set) var calls: [String] = []
    private(set) var lastExcludedWindowIDs: Set<CGWindowID>?
    private(set) var lastFreezeExcludedWindowIDs: Set<CGWindowID>?
    private(set) var lastCroppedRect: CGRect?
    private(set) var lastCroppedScreenFrame: CGRect?
    private(set) var lastCroppedImage: CapturedImage?

    func freeze(screenFrames: [CGRect], primaryHeight: CGFloat, excludingWindowIDs: Set<CGWindowID>) async throws -> [CapturedImage?] {
        calls.append("freeze")
        lastFreezeExcludedWindowIDs = excludingWindowIDs
        await onFreeze?()
        if let freezeError { throw freezeError }
        if let frozenImages {
            return frozenImages
        }
        return screenFrames.map { _ in CapturedImage(cgImage: MockScreenCapture.make1x1Image(), pointScale: 2) }
    }

    func capture(rect: CGRect, from frozen: CapturedImage, screenFrame: CGRect) async throws -> CaptureResult? {
        calls.append("crop")
        lastCroppedRect = rect
        lastCroppedScreenFrame = screenFrame
        lastCroppedImage = frozen
        return try resultOrSaveError()
    }

    func capture(rect: CGRect, screenFrame: CGRect, primaryHeight: CGFloat, excludingWindowIDs: Set<CGWindowID>) async throws -> CaptureResult? {
        calls.append("rect")
        lastExcludedWindowIDs = excludingWindowIDs
        return try resultOrSaveError()
    }

    func captureWindow(windowID: CGWindowID) async throws -> CaptureResult? {
        calls.append("window:\(windowID)")
        return try resultOrSaveError()
    }

    func captureFullScreen(screenFrame: CGRect, primaryHeight: CGFloat, excludingWindowIDs: Set<CGWindowID>) async throws -> CaptureResult? {
        calls.append("fullscreen")
        lastExcludedWindowIDs = excludingWindowIDs
        return try resultOrSaveError()
    }

    private func resultOrSaveError() throws -> CaptureResult? {
        if let saveError { throw saveError }
        return result
    }
}

@MainActor
final class FakeThumbnails: ThumbnailPresenting {
    var activeWindowIDs: Set<CGWindowID> = []
    private(set) var added: [(screen: ScreenGeometry, duration: TimeInterval)] = []

    func add(image: NSImage, result: CaptureResult, screen: ScreenGeometry, duration: TimeInterval) {
        added.append((screen, duration))
    }
}

@MainActor
struct CaptureFlowTests {
    private let screen = ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                        visibleFrame: CGRect(x: 0, y: 25, width: 1440, height: 875))
    private let rightScreen = ScreenGeometry(frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
                                             visibleFrame: CGRect(x: 1440, y: 0, width: 1920, height: 1080))
    private let diskFull = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "The disk is full."])

    private var mouseOnScreen: CGPoint {
        CGPoint(x: screen.frame.midX, y: screen.frame.midY)
    }

    private func makeFixture(
        endMenuTracking: @escaping @MainActor () async -> Void = {},
        extraExcludedWindowIDs: @escaping @MainActor () -> Set<CGWindowID> = { [] }
    ) -> (selection: FakeSelection, capture: FakeCapture, thumbnails: FakeThumbnails,
          flashed: Box<[ScreenGeometry]>, alerts: Box<[String]>, sleeps: Box<[TimeInterval]>,
          reclaims: Box<Int>, flow: CaptureFlow) {
        let selection = FakeSelection()
        let capture = FakeCapture()
        capture.result = CaptureResult(image: NSImage(), fileURL: URL(fileURLWithPath: "/tmp/mysli-test.png"))
        let thumbnails = FakeThumbnails()
        let flashed = Box<[ScreenGeometry]>([])
        let alerts = Box<[String]>([])
        let sleeps = Box<[TimeInterval]>([])
        let reclaims = Box(0)
        let flow = CaptureFlow(
            selection: selection,
            capture: capture,
            thumbnails: thumbnails,
            thumbnailDuration: { 5.0 },
            flash: { flashed.value.append($0) },
            alertSaveFailure: { alerts.value.append($0.localizedDescription) },
            alertCaptureFailure: { alerts.value.append("No picture") },
            endMenuTracking: endMenuTracking,
            extraExcludedWindowIDs: extraExcludedWindowIDs,
            settleDelay: 0.05,
            sleep: { sleeps.value.append($0) },
            reclaimMemory: { reclaims.value += 1 }
        )
        return (selection, capture, thumbnails, flashed, alerts, sleeps, reclaims, flow)
    }

    @Test func `Rect selection with a frozen image crops it without settle delay or live capture`() async {
        let f = makeFixture()
        let rect = CGRect(x: 1, y: 2, width: 300, height: 200)
        f.selection.result = .rect(rect, on: screen)
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.capture.calls == ["freeze", "crop"])
        #expect(f.capture.lastCroppedRect == rect)
        #expect(f.capture.lastCroppedScreenFrame == screen.frame)
        #expect(f.sleeps.value.isEmpty)
        #expect(f.thumbnails.added.count == 1)
        #expect(f.thumbnails.added.first?.screen == screen)
        #expect(f.thumbnails.added.first?.duration == 5.0)
        #expect(f.flashed.value.isEmpty)
    }

    @Test func `Rect selection with failed freeze falls back to live capture with settle delay`() async {
        let f = makeFixture()
        f.capture.frozenImages = [nil]
        f.selection.result = .rect(CGRect(x: 1, y: 2, width: 300, height: 200), on: screen)
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.capture.calls == ["freeze", "rect"])
        #expect(f.sleeps.value == [0.05])
        #expect(f.selection.lastBackdrops.count == 1)
        #expect(f.selection.lastBackdrops[0] == nil)
        #expect(f.thumbnails.added.count == 1)
        #expect(f.thumbnails.added.first?.screen == screen)
    }

    @Test func `Window selection still captures live with settle delay`() async {
        let f = makeFixture()
        f.selection.result = .window(42, on: screen)
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.capture.calls == ["freeze", "window:42"])
        #expect(f.sleeps.value == [0.05])
        #expect(f.thumbnails.added.count == 1)
        #expect(f.thumbnails.added.first?.screen == screen)
        #expect(f.flashed.value.isEmpty)
    }

    @Test func `End menu tracking runs after freeze and before selection`() async {
        let events = Box<[String]>([])
        let f = makeFixture(endMenuTracking: { events.value.append("endMenuTracking") })
        let backdrop = MockScreenCapture.makeImage(width: 4, height: 4)
        f.capture.frozenImages = [CapturedImage(cgImage: backdrop, pointScale: 2)]
        f.capture.onFreeze = { events.value.append("freeze") }
        f.selection.onRun = { events.value.append("selection") }
        f.selection.result = .cancelled

        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)

        #expect(events.value == ["freeze", "endMenuTracking", "selection"])
        #expect(f.selection.lastBackdrops.count == 1)
        #expect(f.selection.lastBackdrops[0] === backdrop)
    }

    @Test func `Cancelled selection stores nothing`() async {
        let f = makeFixture()
        f.selection.result = .cancelled
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.selection.runCount == 1)
        #expect(f.capture.calls == ["freeze"])
        #expect(f.sleeps.value.isEmpty)
        #expect(f.alerts.value.isEmpty)
        #expect(f.thumbnails.added.isEmpty)
    }

    @Test func `Multi-display partial freeze crops frozen secondary screen and falls back on unfrozen screen`() async {
        let rightImage = MockScreenCapture.makeImage(width: 10, height: 10)
        let f = makeFixture()
        f.capture.frozenImages = [nil, CapturedImage(cgImage: rightImage, pointScale: 2)]
        f.selection.result = .rect(CGRect(x: 10, y: 20, width: 100, height: 80), on: rightScreen)

        await f.flow.start(.interactive, layout: [screen, rightScreen], mouseLocation: mouseOnScreen)

        #expect(f.selection.lastBackdrops.count == 2)
        #expect(f.selection.lastBackdrops[0] == nil)
        #expect(f.selection.lastBackdrops[1] === rightImage)
        #expect(f.capture.calls == ["freeze", "crop"])
        #expect(f.capture.lastCroppedImage?.cgImage === rightImage)
        #expect(f.capture.lastCroppedScreenFrame == rightScreen.frame)
        #expect(f.thumbnails.added.first?.screen == rightScreen)

        let fallback = makeFixture()
        fallback.capture.frozenImages = [nil, CapturedImage(cgImage: rightImage, pointScale: 2)]
        fallback.selection.result = .rect(CGRect(x: 10, y: 20, width: 100, height: 80), on: screen)
        await fallback.flow.start(.interactive, layout: [screen, rightScreen], mouseLocation: mouseOnScreen)
        #expect(fallback.capture.calls == ["freeze", "rect"])
        #expect(fallback.thumbnails.added.first?.screen == screen)
    }

    @Test func `In-flight interactive capture blocks re-entrant interactive and fullscreen calls until selection ends`() async {
        let resumeFreeze = Box<CheckedContinuation<Void, Never>?>(nil)
        let freezeEntered = Box(false)
        let endMenuCount = Box(0)
        let f = makeFixture(endMenuTracking: { endMenuCount.value += 1 })
        f.selection.result = .cancelled

        var first: Task<Void, Never>!
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            f.capture.onFreeze = {
                if !freezeEntered.value {
                    freezeEntered.value = true
                    await withCheckedContinuation { continuation in
                        resumeFreeze.value = continuation
                        entered.resume()
                    }
                }
            }
            first = Task {
                await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
            }
        }
        #expect(resumeFreeze.value != nil)

        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        await f.flow.start(.fullScreen, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.capture.calls == ["freeze"])
        #expect(endMenuCount.value == 0)

        resumeFreeze.value?.resume()
        resumeFreeze.value = nil
        await first.value

        #expect(endMenuCount.value == 1)
        #expect(f.selection.runCount == 1)

        // Guard resets after the first session completes.
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.selection.runCount == 2)
    }

    @Test func `Failed capture shows a message and no thumbnail`() async {
        let f = makeFixture()
        f.selection.result = .rect(CGRect(x: 0, y: 0, width: 10, height: 10), on: screen)
        f.capture.result = nil
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.capture.calls == ["freeze", "crop"])
        #expect(f.alerts.value == ["No picture"])
        #expect(f.thumbnails.added.isEmpty)
    }

    @Test func `A freeze that times out shows a message, and the next capture works`() async {
        let endMenuCount = Box(0)
        let f = makeFixture(endMenuTracking: { endMenuCount.value += 1 })
        f.capture.freezeError = CaptureTimedOut()
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.alerts.value == ["No picture"])
        #expect(endMenuCount.value == 1)
        #expect(f.selection.runCount == 0)

        f.capture.freezeError = nil
        f.selection.result = .rect(CGRect(x: 0, y: 0, width: 10, height: 10), on: screen)
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.thumbnails.added.count == 1)
        #expect(f.alerts.value == ["No picture"])
    }

    @Test func `A live capture that times out shows the capture message, not the save message`() async {
        let f = makeFixture()
        f.capture.saveError = CaptureTimedOut()
        await f.flow.start(.fullScreen, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.alerts.value == ["No picture"])
    }

    @Test func `Failed save alerts with the reason and shows no thumbnail`() async {
        let f = makeFixture()
        f.selection.result = .rect(CGRect(x: 0, y: 0, width: 10, height: 10), on: screen)
        f.capture.saveError = diskFull
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.alerts.value == ["The disk is full."])
        #expect(f.thumbnails.added.isEmpty)
    }

    @Test func `Full screen captures screen under mouse and flashes without freezing or ending menus`() async {
        let endedMenu = Box(false)
        let f = makeFixture(endMenuTracking: { endedMenu.value = true })
        await f.flow.start(.fullScreen, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.capture.calls == ["fullscreen"])
        #expect(f.flashed.value == [screen])
        #expect(f.thumbnails.added.count == 1)
        #expect(f.thumbnails.added.first?.screen == screen)
        #expect(f.selection.runCount == 0)
        #expect(!endedMenu.value)
    }

    @Test func `Full screen falls back to first screen when mouse is nowhere`() async {
        let f = makeFixture()
        await f.flow.start(.fullScreen, layout: [screen], mouseLocation: CGPoint(x: -100000, y: -100000))
        #expect(f.capture.calls == ["fullscreen"])
        #expect(f.thumbnails.added.first?.screen == screen)
    }

    @Test func `Full screen with no screens captures nothing`() async {
        let f = makeFixture()
        await f.flow.start(.fullScreen, layout: [], mouseLocation: .zero)
        #expect(f.capture.calls.isEmpty)
        #expect(f.flashed.value.isEmpty)
        #expect(f.thumbnails.added.isEmpty)
    }

    @Test func `Full screen failed capture neither flashes nor shows thumbnail`() async {
        let f = makeFixture()
        f.capture.result = nil
        await f.flow.start(.fullScreen, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.flashed.value.isEmpty)
        #expect(f.thumbnails.added.isEmpty)
    }

    @Test func `Full screen failed save alerts without flash or thumbnail`() async {
        let f = makeFixture()
        f.capture.saveError = diskFull
        await f.flow.start(.fullScreen, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.alerts.value == ["The disk is full."])
        #expect(f.flashed.value.isEmpty)
        #expect(f.thumbnails.added.isEmpty)
    }

    @Test func `A failed full screen capture closes the menu before its message`() async {
        for saveError in [nil, CaptureTimedOut(), diskFull] as [Error?] {
            let alertsAtMenuEnd = Box<[Int]>([])
            let alerts = Box<Box<[String]>?>(nil)
            let f = makeFixture(endMenuTracking: { alertsAtMenuEnd.value.append(alerts.value?.value.count ?? -1) })
            alerts.value = f.alerts
            f.capture.result = nil
            f.capture.saveError = saveError
            await f.flow.start(.fullScreen, layout: [screen], mouseLocation: mouseOnScreen)
            #expect(alertsAtMenuEnd.value == [0])
            #expect(f.alerts.value.count == 1)
        }
    }

    @Test func `Interactive freeze excludes press-time windows and live fallback refreshes them`() async {
        let f = makeFixture(extraExcludedWindowIDs: { [999] })
        f.capture.frozenImages = [nil]
        f.thumbnails.activeWindowIDs = [101, 202]
        f.selection.result = .rect(CGRect(x: 1, y: 2, width: 300, height: 200), on: screen)
        f.selection.onRun = { [thumbnails = f.thumbnails] in
            thumbnails.activeWindowIDs = [202]
        }
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.capture.lastFreezeExcludedWindowIDs == [101, 202, 999])
        #expect(f.capture.lastExcludedWindowIDs == [202, 999])
    }

    @Test func `Full screen excludes active thumbnail and extra windows`() async {
        let f = makeFixture(extraExcludedWindowIDs: { [999] })
        f.thumbnails.activeWindowIDs = [303, 404]
        await f.flow.start(.fullScreen, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.capture.lastExcludedWindowIDs == [303, 404, 999])
    }

    @Test func `A capture from a menu row leaves the menu out, and a capture from a shortcut keeps it`() async {
        let f = makeFixture()
        f.capture.frozenImages = [nil]
        f.selection.result = .rect(CGRect(x: 1, y: 2, width: 300, height: 200), on: screen)
        for menu in [[77], []] as [Set<CGWindowID>] {
            await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen, menuWindowIDs: menu)
            #expect(f.capture.lastFreezeExcludedWindowIDs == menu)
            #expect(f.capture.lastExcludedWindowIDs == menu)
            await f.flow.start(.fullScreen, layout: [screen], mouseLocation: mouseOnScreen, menuWindowIDs: menu)
            #expect(f.capture.lastExcludedWindowIDs == menu)
        }
    }

    @Test func `onCaptured override bypasses thumbnails for interactive and full screen`() async {
        let interactive = makeFixture()
        interactive.selection.result = .rect(CGRect(x: 1, y: 2, width: 30, height: 40), on: screen)
        let interactiveReceived = Box<[URL]>([])
        await interactive.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen) { result in
            interactiveReceived.value.append(result.fileURL)
        }
        #expect(interactiveReceived.value.count == 1)
        #expect(interactive.thumbnails.added.isEmpty)

        let fullScreen = makeFixture()
        let fullScreenReceived = Box<[URL]>([])
        await fullScreen.flow.start(.fullScreen, layout: [screen], mouseLocation: mouseOnScreen) { result in
            fullScreenReceived.value.append(result.fileURL)
        }
        #expect(fullScreenReceived.value.count == 1)
        #expect(fullScreen.flashed.value == [screen])
        #expect(fullScreen.thumbnails.added.isEmpty)
    }

    @Test func `Empty interactive layout skips freeze, endMenuTracking, and selection`() async {
        let endedMenu = Box(false)
        let f = makeFixture(endMenuTracking: { endedMenu.value = true })
        await f.flow.start(.interactive, layout: [], mouseLocation: .zero)
        #expect(f.capture.calls.isEmpty)
        #expect(!endedMenu.value)
        #expect(f.selection.runCount == 0)
        #expect(f.thumbnails.added.isEmpty)
    }

    @Test func `Failed rect or window capture after freeze schedules memory reclaim`() async {
        let rectFailed = makeFixture()
        rectFailed.selection.result = .rect(CGRect(x: 1, y: 2, width: 30, height: 40), on: screen)
        rectFailed.capture.result = nil
        await rectFailed.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(rectFailed.reclaims.value == 1)

        let windowFailed = makeFixture()
        windowFailed.selection.result = .window(42, on: screen)
        windowFailed.capture.result = nil
        await windowFailed.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(windowFailed.reclaims.value == 1)

        let noFreeze = makeFixture()
        noFreeze.capture.frozenImages = [nil]
        noFreeze.selection.result = .rect(CGRect(x: 1, y: 2, width: 30, height: 40), on: screen)
        noFreeze.capture.result = nil
        await noFreeze.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(noFreeze.reclaims.value == 0)
    }

    private final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }
}
