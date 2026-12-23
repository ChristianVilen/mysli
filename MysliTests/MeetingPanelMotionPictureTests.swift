import AppKit
import XCTest
@testable import Mysli

/// Far outside every real screen, so that nobody sees the panel.
private struct FarScreen: Screens {
    let all = [ScreenGeometry(frame: CGRect(x: 40_000, y: 40_000, width: 1440, height: 900),
                              visibleFrame: CGRect(x: 40_000, y: 40_000, width: 1440, height: 875))]
    let mainIndex: Int? = 0
}

/// One motion of the panel, stopped at any point. The fades and their timing are the animations that the motion itself
/// put on its layers, and Core Animation says what their values are.
@MainActor
private final class StoppedMotion {
    unowned let panel: MeetingControlsPanel
    private let start: CGRect
    private let end: CGRect
    private let duration: TimeInterval
    private let completion: () -> Void
    private var frameTiming: CAMediaTimingFunction?
    private var bodyFade: CABasicAnimation?
    private var pictureFade: CABasicAnimation?

    var view: MeetingPanelView { panel.contentView as! MeetingPanelView }

    init(_ panel: MeetingControlsPanel, _ duration: TimeInterval, _ changes: @escaping () -> Void, _ completion: @escaping () -> Void) {
        self.panel = panel
        self.duration = duration
        self.completion = completion
        start = panel.frame
        var timing: CAMediaTimingFunction?
        let now = CACurrentMediaTime()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            changes()
            timing = context.timingFunction
        }
        end = panel.frame
        frameTiming = timing
        bodyFade = fade(on: view.body.layer, startedAt: now)
        pictureFade = fade(on: view.picture?.layer, startedAt: now)
        show(0)
    }

    private func fade(on layer: CALayer?, startedAt now: CFTimeInterval) -> CABasicAnimation? {
        let key = layer?.animationKeys()?.first { ($0 as String).hasSuffix("opacity") }
        guard let layer, let key, let animation = layer.animation(forKey: key)?.copy() as? CABasicAnimation else { return nil }
        let delay = animation.beginTime == 0 ? 0 : animation.beginTime - now
        animation.beginTime = 1 + delay
        animation.toValue = layer.opacity
        layer.removeMotion()
        return animation
    }

    /// The value of an opacity animation that starts at the time 1.
    private func value(of animation: CABasicAnimation, at time: TimeInterval) -> CGFloat {
        let clock = CALayer()
        clock.speed = 0
        clock.timeOffset = 1 + time
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        clock.add(animation, forKey: "opacity")
        view.layer?.addSublayer(clock)
        CATransaction.flush()
        defer { clock.removeFromSuperlayer() }
        guard let shown = clock.presentation() else { XCTFail("Core Animation gives no value"); return 0 }
        return CGFloat(shown.opacity)
    }

    /// Puts the window and the opacities where they are at `progress`.
    func show(_ progress: Double) {
        let time = progress * duration
        let curve = CABasicAnimation(keyPath: "opacity")
        curve.fromValue = 0
        curve.toValue = 1
        curve.duration = duration
        curve.beginTime = 1
        curve.timingFunction = frameTiming
        let part = value(of: curve, at: time)
        func between(_ a: CGFloat, _ b: CGFloat) -> CGFloat { (a + (b - a) * part).rounded() }
        let right = between(start.maxX, end.maxX)
        let top = between(start.maxY, end.maxY)
        let left = between(start.minX, end.minX)
        let bottom = between(start.minY, end.minY)
        panel.setFrame(CGRect(x: left, y: bottom, width: right - left, height: top - bottom), display: false)
        if let bodyFade { view.body.alphaValue = value(of: bodyFade, at: time) }
        if let pictureFade { view.picture?.layer.opacity = Float(value(of: pictureFade, at: time)) }
        view.layoutSubtreeIfNeeded()
    }

    func finish() { completion() }
}

/// Pictures of points in the middle of each motion of the meeting panel, one sheet for each motion. They show what is
/// readable at the same time, and where the pill is. They do not show how smooth the motion is.
///
/// The sheets with "glass" in their name show only the places, the text, and the drawer colour. Real glass is not in a
/// picture of the layers, so its look, and how the drop joins the pill and lets go, need a look at the real app.
///
///     just snapshots panel-motion "$HOME/panel-motion-snapshots"
@MainActor
final class MeetingPanelMotionPictureTests: XCTestCase {
    private var panel: MeetingControlsPanel!
    private var recorder: MeetingRecorder!
    private var settings: Settings!
    private var motion: StoppedMotion?
    private var isSolid = true

    func testWritesPicturesOfEachMotion() async throws {
        let folder = try pictureFolder("MYSLI_PANEL_MOTION_SNAPSHOTS",
                                       skipMessage: "Set MYSLI_PANEL_MOTION_SNAPSHOTS to a folder to write pictures of the panel's motions.")
        try await startMeeting()
        defer {
            panel.close()
            recorder.shutDown()
        }
        let session = try MeetingTypedNotesSession(meeting: XCTUnwrap(recorder.activeMeeting))
        let notes = MeetingTypedNotesView(session: session, requestUpdate: {})
        for note in ["Ship on Friday", "Mira tells the team", "Ask legal about the flag"] {
            _ = session.appendPinnedMoment(label: note)
        }
        func click(_ label: String) throws { try button(label).performClick(nil) }

        for (style, solid) in [("", true), ("glass-", false)] {
            isSolid = solid
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                       object: NSWorkspace.shared)
            for (look, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                panel.appearance = NSAppearance(named: appearance)
                for (side, y) in [("below", CGFloat(40_800)), ("above", 40_100)] {
                    settings.meetingControlsTopRight = CGPoint(x: 40_700, y: y)
                    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
                    func write(_ name: String, turnsAt turn: Double? = nil, _ change: () throws -> Void, back: () throws -> Void = {}) throws {
                        try writeSheet(to: folder.appendingPathComponent("\(side)-\(name)-\(style)\(look).png"), turnsAt: turn, change, back: back)
                    }
                    try write("1-transcript-opens") { try click("Show live transcript") }
                    try write("2-notes-open-next-to-it") { panel.attachNotes(notes) }
                    try write("3-transcript-closes-notes-stay") { try click("Hide live transcript") }
                    try write("4-transcript-opens-next-to-notes") { try click("Show live transcript") }
                    try write("5-notes-close-transcript-stays") { try click("Write meeting notes") }
                    try write("6-notes-open-and-close-again-early", turnsAt: 0.25) { panel.attachNotes(notes) } back: { try click("Write meeting notes") }
                    try write("7-notes-open-and-close-again-late", turnsAt: 0.75) { panel.attachNotes(notes) } back: { try click("Write meeting notes") }
                    panel.attachNotes(notes)
                    motion?.finish()
                    try write("8-notes-go-to-another-window") { panel.detachNotes() }
                    try write("9-transcript-closes") { try click("Hide live transcript") }
                }
            }
        }
    }

    private func startMeeting() async throws {
        let root = try makeTemporaryDirectory()
        let live = FakeLiveTranscriber()
        settings = Settings(defaults: UserDefaults(suiteName: UUID().uuidString)!, loginItem: FakeLoginItem())
        recorder = MeetingRecorder(
            permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                            microphoneAccess: { .granted }, requestMicrophoneAccess: { true }),
            root: { root }, capture: FakeMeetingAudioCapture(), liveTranscriber: live, notifier: FakeNotifier(),
            sleepPreventer: FakeSleepPreventer(), alertStartFailure: { _, _ in .dismiss },
            hostNow: { HostTime(seconds: 1_030) }, closeSavedNoticeLater: { _ in })
        panel = MeetingControlsPanel(
            recorder: recorder, settings: settings, screens: FarScreen(), liveTranslator: FixedLiveTranslator.sample,
            announce: { _, _ in }, displayOptions: { [unowned self] in (false, isSolid) }, constrainFrame: { $0 },
            runMotion: { [unowned self] in motion = StoppedMotion(panel, $0, $1, $2) })
        panel.bindRecorder()
        await recorder.toggleRecording()
        live.send(.started)
        for (index, text) in ["Okay, I think everyone's here.", "Let's start with the release date for 2.4.",
                              "The plan is still to cut the branch on Thursday.", "Is QA comfortable with Thursday?",
                              "They asked for two more days for the sync tests."].enumerated() {
            let start = Double(index) * 5
            live.send(.result(LiveResult(track: .system, start: start, end: start + 2, text: text, isFinal: true, finalizedThrough: start + 2)))
        }
        await waitUntil { recorder.livePreview?.rows.count == 5 }
    }

    private func writeSheet(to url: URL, turnsAt turn: Double?, _ change: () throws -> Void, back: () throws -> Void) throws {
        let before = panel.frame
        let pill = try pillOnScreen()
        motion = nil
        try change()
        var motion = try XCTUnwrap(motion, url.lastPathComponent)
        var tiles: [(image: CGImage, frame: CGRect)] = []
        func shoot(_ points: [Double]) throws {
            for point in points {
                motion.show(point)
                tiles.append((try picture(), panel.frame))
                let place = try pillOnScreen()
                XCTAssertEqual(place.x, pill.x, accuracy: 0.5, "\(url.lastPathComponent) at \(point): the pill moved")
                XCTAssertEqual(place.y, pill.y, accuracy: 0.5, "\(url.lastPathComponent) at \(point): the pill moved")
                let body = motion.view.body
                let newText = body.content == .none ? 0 : body.alphaValue
                XCTAssertLessThan(min(newText, CGFloat(motion.view.picture?.layer.opacity ?? 0)), 0.02,
                                  "\(url.lastPathComponent) at \(point): two texts show")
            }
        }
        let points = [0, 1.0 / 6, 1.0 / 3, 0.5, 2.0 / 3, 5.0 / 6, 1]
        if let turn {
            try shoot([0, turn])
            try back()
            motion = try XCTUnwrap(self.motion)
        }
        try shoot(points)
        motion.finish()
        tiles.append((try picture(), panel.frame))
        let area = tiles.map(\.frame).reduce(before) { $0.union($1) }.insetBy(dx: -12, dy: -12)
        try write(tiles, area: area, to: url)
    }

    private func button(_ label: String) throws -> NSButton {
        func find(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.accessibilityLabel() == label { return button }
            return view.subviews.lazy.compactMap(find).first
        }
        return try XCTUnwrap(panel.contentView.flatMap(find), label)
    }

    /// The last button in the pill, which is at the right edge.
    private func pillOnScreen() throws -> CGPoint {
        let button = try button("Hide panel")
        return panel.convertToScreen(button.convert(button.bounds, to: nil)).origin
    }

    /// `cacheDisplay` leaves out layers that have no view, such as the picture of the old text, and it leaves out opacities.
    private func picture() throws -> CGImage {
        let view = try XCTUnwrap(panel.contentView)
        view.displayIfNeeded()
        CATransaction.flush()
        let context = try bitmap(view.bounds.size)
        view.layer?.render(in: context)
        return try XCTUnwrap(context.makeImage())
    }

    private func bitmap(_ size: CGSize) throws -> CGContext {
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: 2, y: 2)
        return context
    }

    /// Each tile shows the same area of the screen, so a part that does not move is at the same place in every tile.
    private func write(_ tiles: [(image: CGImage, frame: CGRect)], area: CGRect, to url: URL) throws {
        let columns = 4
        let rows = (tiles.count + columns - 1) / columns
        let context = try bitmap(CGSize(width: area.width * CGFloat(columns), height: area.height * CGFloat(rows)))
        panel.effectiveAppearance.performAsCurrentDrawingAppearance {
            context.setFillColor(pictureDesktop.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        }
        for (index, tile) in tiles.enumerated() {
            let left = CGFloat(index % columns) * area.width
            let bottom = CGFloat(rows - 1 - index / columns) * area.height
            context.draw(tile.image, in: tile.frame.offsetBy(dx: left - area.minX, dy: bottom - area.minY))
        }
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: url)
    }
}
