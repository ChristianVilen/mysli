import AppKit
import Foundation
import Testing
@testable import Mysli

@MainActor
final class FakeSelection: SelectionRunning {
    var result: SelectionResult = .cancelled
    var onRun: (() -> Void)?
    private(set) var runCount = 0

    func run(on layout: [ScreenGeometry], mouseLocation: CGPoint) async -> SelectionResult {
        runCount += 1
        onRun?()
        return result
    }
}

@MainActor
final class FakeCapture: CaptureProviding {
    var result: CaptureResult?
    /// Thrown in place of `result`, as when the screenshot could not be saved.
    var saveError: Error?
    private(set) var calls: [String] = []
    private(set) var lastExcludedWindowIDs: Set<CGWindowID>?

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
    private let diskFull = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "The disk is full."])

    private var mouseOnScreen: CGPoint {
        CGPoint(x: screen.frame.midX, y: screen.frame.midY)
    }

    private func makeFixture() -> (selection: FakeSelection, capture: FakeCapture, thumbnails: FakeThumbnails,
                                   flashed: Box<[ScreenGeometry]>, alerts: Box<[String]>, flow: CaptureFlow) {
        let selection = FakeSelection()
        let capture = FakeCapture()
        capture.result = CaptureResult(image: NSImage(), fileURL: URL(fileURLWithPath: "/tmp/mysli-test.png"))
        let thumbnails = FakeThumbnails()
        let flashed = Box<[ScreenGeometry]>([])
        let alerts = Box<[String]>([])
        let flow = CaptureFlow(
            selection: selection,
            capture: capture,
            thumbnails: thumbnails,
            thumbnailDuration: { 5.0 },
            flash: { flashed.value.append($0) },
            alertSaveFailure: { alerts.value.append($0.localizedDescription) },
            settleDelay: 0
        )
        return (selection, capture, thumbnails, flashed, alerts, flow)
    }

    @Test func `Rect selection captures rect and shows thumbnail on its screen`() async {
        let f = makeFixture()
        f.selection.result = .rect(CGRect(x: 1, y: 2, width: 300, height: 200), on: screen)
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.capture.calls == ["rect"])
        #expect(f.thumbnails.added.count == 1)
        #expect(f.thumbnails.added.first?.screen == screen)
        #expect(f.thumbnails.added.first?.duration == 5.0)
        #expect(f.flashed.value.isEmpty)
    }

    @Test func `Window selection captures that window`() async {
        let f = makeFixture()
        f.selection.result = .window(42, on: screen)
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.capture.calls == ["window:42"])
        #expect(f.thumbnails.added.count == 1)
        #expect(f.thumbnails.added.first?.screen == screen)
        #expect(f.flashed.value.isEmpty)
    }

    @Test func `Cancelled selection captures nothing`() async {
        let f = makeFixture()
        f.selection.result = .cancelled
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.selection.runCount == 1)
        #expect(f.capture.calls.isEmpty)
        #expect(f.thumbnails.added.isEmpty)
    }

    @Test func `Failed capture shows no thumbnail`() async {
        let f = makeFixture()
        f.selection.result = .rect(CGRect(x: 0, y: 0, width: 10, height: 10), on: screen)
        f.capture.result = nil
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.capture.calls == ["rect"])
        #expect(f.thumbnails.added.isEmpty)
    }

    @Test func `Failed save alerts with the reason and shows no thumbnail`() async {
        let f = makeFixture()
        f.selection.result = .window(42, on: screen)
        f.capture.saveError = diskFull
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.alerts.value == ["The disk is full."])
        #expect(f.thumbnails.added.isEmpty)
    }

    @Test func `Full screen captures screen under mouse and flashes`() async {
        let f = makeFixture()
        await f.flow.start(.fullScreen, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.capture.calls == ["fullscreen"])
        #expect(f.flashed.value == [screen])
        #expect(f.thumbnails.added.count == 1)
        #expect(f.thumbnails.added.first?.screen == screen)
        #expect(f.selection.runCount == 0)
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

    @Test func `Rect selection excludes active thumbnail windows at capture time`() async {
        let f = makeFixture()
        f.thumbnails.activeWindowIDs = [101, 202]
        f.selection.result = .rect(CGRect(x: 1, y: 2, width: 300, height: 200), on: screen)
        f.selection.onRun = { [thumbnails = f.thumbnails] in
            thumbnails.activeWindowIDs = [202]
        }
        await f.flow.start(.interactive, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.capture.lastExcludedWindowIDs == [202])
    }

    @Test func `Full screen excludes active thumbnail windows`() async {
        let f = makeFixture()
        f.thumbnails.activeWindowIDs = [303, 404]
        await f.flow.start(.fullScreen, layout: [screen], mouseLocation: mouseOnScreen)
        #expect(f.capture.lastExcludedWindowIDs == [303, 404])
    }

    private final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }
}
