import Cocoa
import Metal
import XCTest
@testable import Mysli

#if DEBUG
/// Pictures of the screenshot flight and of the flight of the saved pill, stopped at points of their real animation.
/// Each part shows one whole flight window, with a ring where the flight ends. They do not show how smooth the motion is.
///
///     just snapshots flight "$HOME/flight-snapshots"
@MainActor
final class ScreenshotFlightPictureTests: XCTestCase {
    private let looks = [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)]

    private func folder() throws -> URL {
        try pictureFolder("MYSLI_FLIGHT_SNAPSHOTS",
                          skipMessage: "Set MYSLI_FLIGHT_SNAPSHOTS to a folder to write pictures of the flights.")
    }

    func testWritesPicturesOfAFlight() throws {
        let folder = try folder()
        let screen = ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                    visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875))
        let image = CapturePreview.sampleImage()
        let path = try XCTUnwrap(FlightPath.resolve(
            imageSize: image.size, from: CGRect(x: 1200, y: 100, width: 200, height: 124),
            to: CGRect(x: 1330, y: 500, width: 28, height: 28), in: [screen], reduceMotion: false, hidesMeetingText: false))

        for (look, name) in looks {
            func write(_ picture: String, _ points: [Double]) throws {
                try writeFlight(to: folder.appendingPathComponent("\(picture)-\(look).png"), at: points, look: name) {
                    FlightPanel(screenshot: image, along: path)
                }
            }
            try write("01-flight", points)
            try write("02-start-large", [0])
        }
    }

    /// The start of the flight must look like the panel that it replaces, so the last picture shows that panel.
    func testWritesPicturesOfTheSavedPill() async throws {
        let folder = try folder()
        let root = try makeTemporaryDirectory()
        // Far outside every real screen, so that nobody sees the panel.
        let screen = ScreenGeometry(frame: CGRect(x: 40_000, y: 40_000, width: 1440, height: 900),
                                    visibleFrame: CGRect(x: 40_000, y: 40_000, width: 1440, height: 875))
        let settings = Settings(defaults: UserDefaults(suiteName: UUID().uuidString)!, loginItem: FakeLoginItem())
        settings.meetingControlsTopRight = CGPoint(x: 40_700, y: 40_600)
        let recorder = MeetingRecorder(
            permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                            microphoneAccess: { .granted }, requestMicrophoneAccess: { true }),
            root: { root }, capture: FakeMeetingAudioCapture(), liveTranscriber: FakeLiveTranscriber(), notifier: FakeNotifier(),
            sleepPreventer: FakeSleepPreventer(), alertStartFailure: { _, _ in .dismiss },
            hostNow: { HostTime(seconds: 1_030) }, closeSavedNoticeLater: { _ in })
        let panel = MeetingControlsPanel(
            recorder: recorder, settings: settings, screens: FakeScreens(all: [screen], mainIndex: 0),
            liveTranslator: FixedLiveTranslator.sample, announce: { _, _ in }, displayOptions: { (true, false) },
            constrainFrame: { $0 })
        panel.bindRecorder()
        defer {
            panel.close()
            recorder.shutDown()
        }
        await recorder.toggleRecording()
        recorder.stopRecording()
        let view = try XCTUnwrap(panel.contentView as? MeetingPanelView)
        let path = try XCTUnwrap(FlightPath.resolve(
            from: panel.frame, to: CGRect(x: 40_760, y: 40_876, width: 22, height: 23), in: [screen]))

        for (look, name) in looks {
            panel.appearance = NSAppearance(named: name)
            // The glass gives its content the new look only after it was drawn, so this comes before the flights.
            try writePanel(view, look: name, to: folder.appendingPathComponent("05-saved-panel-large-\(look).png"))
            func write(_ picture: String, _ points: [Double]) throws {
                try writeFlight(to: folder.appendingPathComponent("\(picture)-\(look).png"), at: points, look: name) {
                    FlightPanel(carrying: view.makePillCopy(), along: path,
                                cornerRadius: MeetingControlsPanel.Layout.cornerRadius, level: .floating)
                }
            }
            try write("03-saved-pill", points)
            try write("04-saved-pill-start-large", [0])
        }
    }

    private func writePanel(_ view: NSView, look: NSAppearance.Name, to url: URL) throws {
        view.window?.displayIfNeeded()
        let layer = try XCTUnwrap(view.layer)
        let host = layer.superlayer
        let place = CALayer()
        place.frame.origin = CGPoint(x: 40, y: 40)
        place.addSublayer(layer)
        let sheet = desktop(look)
        sheet.frame.size = CGSize(width: view.frame.width + 80, height: view.frame.height + 80)
        sheet.addSublayer(place)
        try write(sheet, scale: 4, to: url)
        host?.addSublayer(layer)
    }

    private func desktop(_ look: NSAppearance.Name) -> CALayer {
        let layer = CALayer()
        NSAppearance(named: look)?.performAsCurrentDrawingAppearance { layer.backgroundColor = pictureDesktop.cgColor }
        return layer
    }

    private let points = [0, 0.25, 0.5, 0.75, 0.9]

    /// One point gives a large picture of the start of the flight, and more points give a row of windows.
    private func writeFlight(to url: URL, at points: [Double], look: NSAppearance.Name,
                             _ makeFlight: () -> FlightPanel) throws {
        let sheet = desktop(look)
        // Keeps the views, which own what their layers show.
        var flights: [FlightPanel] = []
        for progress in points {
            let flight = makeFlight()
            flights.append(flight)
            let window = try stoppedFlight(flight, at: progress)
            if points.count == 1 {
                // Shows some desktop below and beside the window, so that a cut shadow shows as a line.
                window.frame.origin = CGPoint(x: 20, y: 20)
                let top = flight.path.start.maxY - flight.frame.minY + 40
                sheet.frame.size = CGSize(width: window.frame.width + 40, height: top + 20)
            } else {
                window.frame.origin = CGPoint(x: sheet.frame.width, y: 0)
                sheet.frame.size = CGSize(width: window.frame.maxX, height: window.frame.height)
            }
            sheet.addSublayer(window)
        }
        try write(sheet, scale: points.count == 1 ? 4 : 2, to: url)
        for flight in flights { flight.close() }
    }

    /// The layers of a real flight panel, in a layer that cuts at the edge of the window as the window does.
    private func stoppedFlight(_ panel: FlightPanel, at progress: Double) throws -> CALayer {
        // AppKit connects the layers of the views only now.
        panel.displayIfNeeded()
        let picture = try XCTUnwrap(panel.contentView?.layer?.sublayers?.first)
        let window = CALayer()
        window.frame.size = panel.frame.size
        window.masksToBounds = true

        let ring = CALayer()
        ring.frame = panel.path.target.offsetBy(dx: -panel.frame.minX, dy: -panel.frame.minY)
        ring.cornerRadius = ring.frame.height / 2
        ring.borderWidth = 1
        ring.borderColor = NSColor.systemGray.cgColor
        window.addSublayer(ring)
        window.addSublayer(picture)

        panel.animate {}
        let key = try XCTUnwrap(picture.animationKeys()?.first)
        let animation = try XCTUnwrap(picture.animation(forKey: key)?.copy() as? CAAnimation)
        animation.beginTime = 1
        animation.isRemovedOnCompletion = false
        animation.fillMode = .both
        picture.add(animation, forKey: key)
        window.speed = 0
        window.timeOffset = 1 + progress * animation.duration
        return window
    }

    /// `CALayer.render(in:)` draws no animation, so this uses the renderer of Core Animation.
    private func write(_ layer: CALayer, scale: CGFloat, to url: URL) throws {
        let width = Int(layer.frame.width * scale), height = Int(layer.frame.height * scale)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        description.usage = [.renderTarget, .shaderRead]
        description.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: description))
        let colors = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))

        layer.anchorPoint = .zero
        layer.position = .zero
        layer.transform = CATransform3DMakeScale(scale, scale, 1)
        let renderer = CARenderer(mtlTexture: texture, options: [kCARendererColorSpace: colors, kCARendererMetalCommandQueue: queue])
        renderer.layer = layer
        renderer.bounds = CGRect(x: 0, y: 0, width: width, height: height)
        CATransaction.flush()
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
        let afterRender = try XCTUnwrap(queue.makeCommandBuffer())
        afterRender.commit()
        afterRender.waitUntilCompleted()

        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: colors,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        let pixels = try XCTUnwrap(context.data)
        // The renderer puts y = 0 in the first row of the texture, and a bitmap has its top there.
        for row in 0..<height {
            texture.getBytes(pixels + row * width * 4, bytesPerRow: width * 4,
                             from: MTLRegionMake2D(0, height - 1 - row, width, 1), mipmapLevel: 0)
        }
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }
}
#endif
