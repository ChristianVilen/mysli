import XCTest
@testable import Mysli

@MainActor
final class TilingSnapOutlineTests: XCTestCase {

    // MARK: - Placement across multi-display layouts

    func testPlacementResolvesSideBySideDisplaysIncludingNegativeX() {
        let left = ScreenGeometry(
            frame: CGRect(x: -1440, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: -1440, y: 25, width: 1440, height: 850)
        )
        let primary = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 25, width: 1920, height: 1030)
        )
        let right = ScreenGeometry(
            frame: CGRect(x: 1920, y: 0, width: 1680, height: 1050),
            visibleFrame: CGRect(x: 1920, y: 0, width: 1680, height: 1025)
        )
        let screens = [primary, left, right]

        let leftTarget = TilingLayoutEngine.halfFrame(.left, of: left.visibleFrame)
        let leftPlacement = TilingSnapOutlinePlacement.resolve(for: leftTarget, in: screens, inset: 4)
        XCTAssertEqual(leftPlacement, TilingSnapOutlinePlacement(frame: leftTarget.insetBy(dx: 4, dy: 4), screenIndex: 1))

        let rightTarget = TilingLayoutEngine.halfFrame(.right, of: right.visibleFrame)
        let rightPlacement = TilingSnapOutlinePlacement.resolve(for: rightTarget, in: screens, inset: 4)
        XCTAssertEqual(rightPlacement, TilingSnapOutlinePlacement(frame: rightTarget.insetBy(dx: 4, dy: 4), screenIndex: 2))
    }

    func testPlacementResolvesVerticallyStackedDisplaysWithPositiveAndNegativeY() {
        let primary = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 25, width: 1920, height: 1030)
        )
        let upper = ScreenGeometry(
            frame: CGRect(x: -320, y: 1080, width: 2560, height: 1440),
            visibleFrame: CGRect(x: -320, y: 1080, width: 2560, height: 1415)
        )
        let lower = ScreenGeometry(
            frame: CGRect(x: 240, y: -900, width: 1440, height: 900),
            visibleFrame: CGRect(x: 240, y: -875, width: 1440, height: 875)
        )
        let screens = [primary, upper, lower]

        let upperTarget = TilingLayoutEngine.halfFrame(.up, of: upper.visibleFrame)
        let upperPlacement = TilingSnapOutlinePlacement.resolve(for: upperTarget, in: screens, inset: 4)
        XCTAssertEqual(upperPlacement, TilingSnapOutlinePlacement(frame: upperTarget.insetBy(dx: 4, dy: 4).integral, screenIndex: 1))

        let lowerTarget = TilingLayoutEngine.halfFrame(.down, of: lower.visibleFrame)
        let lowerPlacement = TilingSnapOutlinePlacement.resolve(for: lowerTarget, in: screens, inset: 4)
        XCTAssertEqual(lowerPlacement, TilingSnapOutlinePlacement(frame: lowerTarget.insetBy(dx: 4, dy: 4).integral, screenIndex: 2))
    }

    func testPlacementClampsPartiallyOffScreenTargetAndRejectsDisjointOrEmptyTargets() {
        let primary = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 25, width: 1920, height: 1030)
        )

        let overhanging = CGRect(x: 1500, y: 100, width: 600, height: 400)
        let clamped = TilingSnapOutlinePlacement.resolve(for: overhanging, in: [primary], inset: 4)
        XCTAssertEqual(clamped, TilingSnapOutlinePlacement(frame: CGRect(x: 1504, y: 104, width: 412, height: 392), screenIndex: 0))

        XCTAssertNil(TilingSnapOutlinePlacement.resolve(for: CGRect(x: 3000, y: 0, width: 400, height: 400), in: [primary]))
        XCTAssertNil(TilingSnapOutlinePlacement.resolve(for: CGRect(x: 100, y: 100, width: 0, height: 400), in: [primary]))
        XCTAssertNil(TilingSnapOutlinePlacement.resolve(for: CGRect(x: 100, y: 100, width: 400, height: 400), in: []))

        let tiny = CGRect(x: 100, y: 100, width: 6, height: 6)
        let tinyPlacement = TilingSnapOutlinePlacement.resolve(for: tiny, in: [primary], inset: 4)
        XCTAssertEqual(tinyPlacement, TilingSnapOutlinePlacement(frame: tiny, screenIndex: 0))
    }

    // MARK: - Start of the glide

    func testGlideStartsAtTheOldFrameOnlyForARealMoveOnTheSameDisplay() throws {
        let primary = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 25, width: 1920, height: 1030)
        )
        let right = ScreenGeometry(
            frame: CGRect(x: 1920, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 1920, y: 25, width: 1440, height: 850)
        )
        let screens = [primary, right]
        let target = CGRect(x: 0, y: 25, width: 960, height: 1030)
        let placement = try XCTUnwrap(TilingSnapOutlinePlacement.resolve(for: target, in: screens, inset: 4))
        func start(from previous: CGRect?, outlineTarget: CGRect? = nil) -> TilingSnapOutlinePlacement.Start {
            placement.start(from: previous, visibleOutlineTarget: outlineTarget, in: screens, inset: 4)
        }

        let sameDisplay = CGRect(x: 700, y: 200, width: 600, height: 400)
        XCTAssertEqual(start(from: sameDisplay), .windowFrame(sameDisplay.insetBy(dx: 4, dy: 4)))

        // Mostly on the display of the target: the part on the other display is cut off.
        let straddling = CGRect(x: 1500, y: 200, width: 600, height: 400)
        XCTAssertEqual(start(from: straddling), .windowFrame(CGRect(x: 1504, y: 204, width: 412, height: 392)))

        let otherDisplay = CGRect(x: 2000, y: 200, width: 600, height: 400)
        XCTAssertEqual(start(from: otherDisplay), .target)
        XCTAssertEqual(start(from: otherDisplay, outlineTarget: otherDisplay), .target)
        XCTAssertEqual(start(from: target.offsetBy(dx: 1, dy: -1)), .target)
        XCTAssertEqual(start(from: nil), .target)

        XCTAssertEqual(start(from: sameDisplay, outlineTarget: sameDisplay.offsetBy(dx: 1, dy: -1)), .visibleOutline)
        let targetOfAnotherWindow = CGRect(x: 960, y: 25, width: 960, height: 1030)
        XCTAssertEqual(
            start(from: sameDisplay, outlineTarget: targetOfAnotherWindow),
            .windowFrame(sameDisplay.insetBy(dx: 4, dy: 4))
        )
    }

    // MARK: - Panel invariants, motion, transparency, and rapid repeats

    func testPanelNeverTakesFocusIgnoresMouseAndDoesNotConstrainAcrossStackedDisplays() {
        let panel = TilingSnapOutlinePanel(runFade: { _, _, _ in })

        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.styleMask.contains(.borderless))

        let lowerStackedFrame = CGRect(x: 240, y: -875, width: 1440, height: 437.5)
        XCTAssertEqual(panel.constrainFrameRect(lowerStackedFrame, to: nil), lowerStackedFrame)
    }

    func testFlashHonorsReduceMotionAndCompletesCleanly() {
        let upper = ScreenGeometry(
            frame: CGRect(x: -100, y: 900, width: 400, height: 300),
            visibleFrame: CGRect(x: -100, y: 900, width: 400, height: 280)
        )
        let target = TilingLayoutEngine.halfFrame(.up, of: upper.visibleFrame)

        var reduced = false
        var fadeDurations: [TimeInterval] = []
        var pendingCompletions: [@MainActor () -> Void] = []
        let panel = TilingSnapOutlinePanel(
            reduceMotion: { reduced },
            reduceTransparency: { false },
            runFade: { _, duration, completion in
                fadeDurations.append(duration)
                pendingCompletions.append(completion)
            }
        )

        panel.flash(targetFrame: target, from: nil, screens: [upper])
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(fadeDurations, [0.18])
        XCTAssertEqual(panel.frame, target.insetBy(dx: 4, dy: 4).integral)
        XCTAssertNotNil(panel.contentView?.layer?.animation(forKey: "motion.transform"))
        XCTAssertTrue(panel.contentView is NSGlassEffectView)

        pendingCompletions.removeFirst()()
        XCTAssertFalse(panel.isVisible)

        reduced = true
        panel.flash(targetFrame: target, from: nil, screens: [upper])
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(fadeDurations, [0.18, Motion.quick])
        XCTAssertNil(panel.contentView?.layer?.animation(forKey: "motion.transform"))

        pendingCompletions.removeFirst()()
        XCTAssertFalse(panel.isVisible)
    }

    func testRapidRepeatFlashIgnoresStaleCompletionFromSupersededFlash() {
        let screenA = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 25, width: 1920, height: 1030)
        )
        let screenB = ScreenGeometry(
            frame: CGRect(x: 1920, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 1920, y: 25, width: 1440, height: 875)
        )
        var completions: [@MainActor () -> Void] = []
        let panel = TilingSnapOutlinePanel(
            reduceMotion: { true },
            runFade: { _, _, completion in completions.append(completion) }
        )

        let firstTarget = TilingLayoutEngine.halfFrame(.left, of: screenA.visibleFrame)
        let secondTarget = TilingLayoutEngine.halfFrame(.left, of: screenB.visibleFrame)

        panel.flash(targetFrame: firstTarget, from: nil, screens: [screenA, screenB])
        panel.flash(targetFrame: secondTarget, from: nil, screens: [screenA, screenB])

        XCTAssertEqual(completions.count, 2)
        XCTAssertEqual(panel.frame, secondTarget.insetBy(dx: 4, dy: 4))

        // First flash's completion arrives late and must not hide the active second flash.
        completions[0]()
        XCTAssertTrue(panel.isVisible)

        completions[1]()
        XCTAssertFalse(panel.isVisible)
    }

    func testSecondFlashDuringAGlideContinuesFromWhatIsOnScreen() {
        let screen = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 25, width: 1920, height: 1030)
        )
        let original = CGRect(x: 700, y: 200, width: 600, height: 400)
        let leftHalf = TilingLayoutEngine.halfFrame(.left, of: screen.visibleFrame)
        let rightHalf = TilingLayoutEngine.halfFrame(.right, of: screen.visibleFrame)
        var glideTargets: [CGRect] = []
        var completions: [@MainActor () -> Void] = []
        let panel = TilingSnapOutlinePanel(
            reduceMotion: { false },
            runFade: { _, _, _ in },
            runGlide: { _, target, completion in
                glideTargets.append(target)
                completions.append(completion)
            }
        )

        panel.flash(targetFrame: leftHalf, from: original, screens: [screen])
        XCTAssertEqual(panel.frame, original.insetBy(dx: 4, dy: 4))

        // The fake runner does not move the panel, so put it where a real glide would be halfway. A run of the real
        // animation showed that `frame` and `alphaValue` hold the values on screen while the panel moves.
        let halfway = CGRect(x: 350, y: 110, width: 780, height: 710)
        panel.setFrame(halfway, display: false)
        panel.alphaValue = 0.5
        panel.flash(targetFrame: rightHalf, from: leftHalf, screens: [screen])

        XCTAssertEqual(panel.frame, halfway)
        XCTAssertEqual(panel.alphaValue, 0.5, accuracy: 0.01)
        XCTAssertEqual(glideTargets, [leftHalf.insetBy(dx: 4, dy: 4), rightHalf.insetBy(dx: 4, dy: 4)])
        guard completions.count == 2 else { return }

        completions[0]()
        XCTAssertTrue(panel.isVisible)
        completions[1]()
        XCTAssertFalse(panel.isVisible)
    }

    func testReduceMotionShowsTheOutlineAtTheTargetWithoutAGlide() {
        let screen = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 25, width: 1920, height: 1030)
        )
        let leftHalf = TilingLayoutEngine.halfFrame(.left, of: screen.visibleFrame)
        var fades = 0
        var glides = 0
        let panel = TilingSnapOutlinePanel(
            reduceMotion: { true },
            runFade: { _, _, _ in fades += 1 },
            runGlide: { _, _, _ in glides += 1 }
        )

        panel.flash(targetFrame: leftHalf, from: CGRect(x: 700, y: 200, width: 600, height: 400), screens: [screen])

        XCTAssertEqual(panel.frame, leftHalf.insetBy(dx: 4, dy: 4))
        XCTAssertEqual(fades, 1)
        XCTAssertEqual(glides, 0)
        panel.orderOut(nil)
    }

    func testReduceTransparencyUsesFallbackViewInsteadOfGlass() {
        let screen = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 25, width: 1920, height: 1030)
        )
        var reduceTransparency = true
        let panel = TilingSnapOutlinePanel(
            reduceMotion: { true },
            reduceTransparency: { reduceTransparency },
            runFade: { _, _, completion in completion() }
        )

        panel.flash(targetFrame: screen.visibleFrame, from: nil, screens: [screen])
        XCTAssertFalse(panel.contentView is NSGlassEffectView)

        reduceTransparency = false
        panel.flash(targetFrame: screen.visibleFrame, from: nil, screens: [screen])
        XCTAssertTrue(panel.contentView is NSGlassEffectView)
    }
}
