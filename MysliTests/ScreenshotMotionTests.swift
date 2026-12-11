import XCTest
@testable import Mysli

@MainActor
final class ScreenshotMotionTests: XCTestCase {
    private let screen = ScreenGeometry(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 25, width: 1440, height: 875)
    )

    private func makeResult(name: String) -> CaptureResult {
        let cg = MockScreenCapture.makeImage(width: 8, height: 6)
        let image = NSImage(cgImage: cg, size: NSSize(width: 8, height: 6))
        return CaptureResult(image: image, fileURL: URL(fileURLWithPath: "/tmp/mysli-test/\(name)"))
    }

    // MARK: - Pure geometry

    func testFlyInStartFrameOffsetsInwardAndClampsToVisibleFrame() {
        let target = NSRect(x: 1224, y: 41, width: 200, height: 120)
        let start = ScreenshotMotion.flyInStartFrame(for: target, in: screen.visibleFrame)

        XCTAssertLessThan(start.origin.x, target.origin.x)
        XCTAssertGreaterThan(start.origin.y, target.origin.y)
        XCTAssertEqual(start.size, target.size)
        XCTAssertTrue(screen.visibleFrame.contains(start))

        let tiny = CGRect(x: 0, y: 0, width: 210, height: 130)
        let clamped = ScreenshotMotion.flyInStartFrame(for: NSRect(x: 5, y: 5, width: 200, height: 120), in: tiny)
        XCTAssertTrue(tiny.contains(clamped))
    }

    func testCombineMergeFrameCentersBetweenAdjacentPanelsAndClamps() {
        let lower = NSRect(x: 1224, y: 41, width: 200, height: 100)
        let upper = NSRect(x: 1224, y: 177, width: 200, height: 100)
        let merged = ScreenshotMotion.combineMergeFrame(for: lower, upper: upper, lower: lower, in: screen.visibleFrame)

        XCTAssertEqual(merged.origin.x, lower.origin.x)
        XCTAssertEqual(merged.size, lower.size)
        XCTAssertEqual(merged.midY, (upper.midY + lower.midY) / 2, accuracy: 1)

        let tallCombined = NSRect(x: 1224, y: 41, width: 200, height: 300)
        let clamped = ScreenshotMotion.combineMergeFrame(for: tallCombined, upper: upper, lower: lower, in: screen.visibleFrame)
        XCTAssertTrue(screen.visibleFrame.contains(clamped))
    }

    func testEditorOpenStartOriginShiftsTowardSourceAndCapsDistance() {
        let target = NSRect(x: 300, y: 200, width: 600, height: 400)
        let cornerThumb = NSRect(x: 1224, y: 41, width: 200, height: 120)

        let shifted = ScreenshotMotion.editorOpenStartOrigin(from: cornerThumb, to: target)
        XCTAssertGreaterThan(shifted.x, target.origin.x)
        XCTAssertLessThan(shifted.y, target.origin.y)
        XCTAssertLessThanOrEqual(hypot(shifted.x - target.origin.x, shifted.y - target.origin.y), 49)

        let fallback = ScreenshotMotion.editorOpenStartOrigin(from: nil, to: target)
        XCTAssertEqual(fallback.x, target.origin.x)
        XCTAssertLessThan(fallback.y, target.origin.y)
    }

    // MARK: - Shutter flash

    func testShutterFlashEdgeScaleRespectsReduceMotion() {
        let full = ShutterFlashContentView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        full.animateShutter(reducedMotion: false, duration: ScreenshotMotion.shutterDuration)
        XCTAssertNotNil(full.edgeLayer.animation(forKey: ShutterFlashContentView.edgeScaleKey))

        let reduced = ShutterFlashContentView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        reduced.animateShutter(reducedMotion: true, duration: ScreenshotMotion.shutterReducedDuration)
        XCTAssertNil(reduced.edgeLayer.animation(forKey: ShutterFlashContentView.edgeScaleKey))
    }

    // MARK: - Thumbnail fly-in & Combine sheen

    func testThumbnailEntranceAndCombineSheenInNormalMotion() {
        let store = FakeImageStore()
        let stack = ThumbnailStackManager(store: store, reduceMotion: { false })
        defer { stack.closeAll() }

        let first = makeResult(name: "first.png")
        let second = makeResult(name: "second.png")
        stack.add(image: first.image, result: first, screen: screen, duration: 0)
        XCTAssertNotNil(stack.entries[0].panel.contentView?.layer?.animation(forKey: ThumbnailPanel.entranceScaleKey))

        stack.add(image: second.image, result: second, screen: screen, duration: 0)
        store.combinedResultToReturn = makeResult(name: "combined.png")
        stack.combine(upperIndex: 0, lowerIndex: 1)

        XCTAssertEqual(stack.entries.count, 1)
        XCTAssertTrue(stack.entries[0].panel.hasActiveSheen)
        XCTAssertNotNil(stack.entries[0].panel.contentView?.layer?.animation(forKey: ThumbnailPanel.combineScaleKey))

        stack.closeAll()
        XCTAssertTrue(stack.activeWindowIDs.isEmpty)
    }

    func testThumbnailEntranceAndCombineSheenInReducedMotion() {
        let store = FakeImageStore()
        let stack = ThumbnailStackManager(store: store, reduceMotion: { true })
        defer { stack.closeAll() }

        let first = makeResult(name: "first.png")
        let second = makeResult(name: "second.png")
        stack.add(image: first.image, result: first, screen: screen, duration: 0)
        XCTAssertNil(stack.entries[0].panel.contentView?.layer?.animation(forKey: ThumbnailPanel.entranceScaleKey))

        stack.add(image: second.image, result: second, screen: screen, duration: 0)
        store.combinedResultToReturn = makeResult(name: "combined.png")
        stack.combine(upperIndex: 0, lowerIndex: 1)

        XCTAssertFalse(stack.entries[0].panel.hasActiveSheen)
        XCTAssertNil(stack.entries[0].panel.contentView?.layer?.animation(forKey: ThumbnailPanel.combineScaleKey))
    }

    // MARK: - EditorWindow open transition

    func testEditorPresentRespectsReduceMotion() {
        let store = FakeImageStore()
        let screens = FakeScreens(all: [screen], mainIndex: 0)
        let image = makeResult(name: "ed.png").image
        let url = URL(fileURLWithPath: "/tmp/mysli-test/ed.png")
        let thumbFrame = NSRect(x: 1224, y: 41, width: 200, height: 120)

        let full = EditorWindow(image: image, fileURL: url, store: store, screens: screens,
                                liveText: InertLiveText(), showSavedConfirmation: { _, _ in })
        defer { full.close() }
        full.present(from: thumbFrame, reducedMotion: false)
        XCTAssertNotNil(full.contentView?.layer?.animation(forKey: EditorWindow.openScaleKey))

        let reduced = EditorWindow(image: image, fileURL: url, store: store, screens: screens,
                                   liveText: InertLiveText(), showSavedConfirmation: { _, _ in })
        defer { reduced.close() }
        let centeredOrigin = reduced.frame.origin
        reduced.present(from: thumbFrame, reducedMotion: true)
        XCTAssertNil(reduced.contentView?.layer?.animation(forKey: EditorWindow.openScaleKey))
        XCTAssertEqual(reduced.frame.origin, centeredOrigin)
    }

    // MARK: - SavedConfirmationBadge

    func testSavedBadgePlacementAndMotionAndGlassMaterial() {
        let anchor = NSRect(x: 400, y: 200, width: 500, height: 400)
        let centered = SavedConfirmationBadge.frame(for: NSSize(width: 160, height: 38), anchoredTo: anchor, in: screen.visibleFrame)
        XCTAssertEqual(centered.midX, anchor.midX, accuracy: 1)
        XCTAssertEqual(centered.midY, anchor.midY, accuracy: 1)

        let secondaryVisible = CGRect(x: 1440, y: 0, width: 1920, height: 1055)
        let secondaryAnchor = NSRect(x: 1900, y: 300, width: 500, height: 400)
        let onSecondary = SavedConfirmationBadge.frame(for: NSSize(width: 160, height: 38),
                                                       anchoredTo: secondaryAnchor,
                                                       in: secondaryVisible)
        XCTAssertTrue(secondaryVisible.contains(onSecondary))
        XCTAssertEqual(onSecondary.midX, secondaryAnchor.midX, accuracy: 1)

        let clamped = SavedConfirmationBadge.frame(for: NSSize(width: 160, height: 38),
                                                   anchoredTo: NSRect(x: -500, y: -500, width: 100, height: 100),
                                                   in: screen.visibleFrame)
        XCTAssertTrue(screen.visibleFrame.contains(clamped))

        let glassBadge = SavedConfirmationBadge(anchorFrame: anchor, visibleFrame: screen.visibleFrame,
                                                reduceMotion: { false }, reduceTransparency: { false })
        defer { glassBadge.dismissImmediately() }
        XCTAssertTrue(glassBadge.contentView is NSGlassEffectView)
        glassBadge.present()
        XCTAssertNotNil(glassBadge.contentView?.layer?.animation(forKey: SavedConfirmationBadge.enterScaleKey))

        let solidReduced = SavedConfirmationBadge(anchorFrame: anchor, visibleFrame: screen.visibleFrame,
                                                  reduceMotion: { true }, reduceTransparency: { true })
        defer { solidReduced.dismissImmediately() }
        XCTAssertFalse(solidReduced.contentView is NSGlassEffectView)
        solidReduced.present()
        XCTAssertNil(solidReduced.contentView?.layer?.animation(forKey: SavedConfirmationBadge.enterScaleKey))
    }
}

@MainActor
private final class InertLiveText: EditorLiveText {
    let isSupported = false
    let overlayView = NSView()
    func attach(to contentView: NSView, image: NSImage) {}
    func setEnabled(_ enabled: Bool) {}
    func stop() {}
}
