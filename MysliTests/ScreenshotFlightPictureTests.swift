import Cocoa
import Metal
import XCTest
@testable import Mysli

#if DEBUG
/// Pictures of a screenshot flight, stopped at points of its real animation. Each part shows one whole flight window,
/// with a ring where the Notes button is. They do not show how smooth the motion is.
///
///     just snapshots flight "$HOME/flight-snapshots"
@MainActor
final class ScreenshotFlightPictureTests: XCTestCase {
    private let screen = ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875))

    func testWritesPicturesOfAFlight() throws {
        let folder = try pictureFolder("MYSLI_FLIGHT_SNAPSHOTS",
                                       skipMessage: "Set MYSLI_FLIGHT_SNAPSHOTS to a folder to write pictures of a screenshot flight.")
        let image = CapturePreview.sampleImage()
        let path = try XCTUnwrap(FlightPath.resolve(
            imageSize: image.size, from: CGRect(x: 1200, y: 100, width: 200, height: 124),
            to: CGRect(x: 1330, y: 500, width: 28, height: 28), in: [screen], reduceMotion: false, hidesMeetingText: false))

        for (look, name) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            var desktop = pictureDesktop.cgColor
            NSAppearance(named: name)?.performAsCurrentDrawingAppearance { desktop = pictureDesktop.cgColor }

            let sheet = CALayer()
            sheet.backgroundColor = desktop
            for (index, progress) in [0, 0.25, 0.5, 0.75, 0.9].enumerated() {
                let window = try stoppedFlight(FlightPanel(screenshot: image, along: path), at: progress)
                window.frame.origin = CGPoint(x: CGFloat(index) * window.frame.width, y: 0)
                sheet.addSublayer(window)
                sheet.frame.size = CGSize(width: window.frame.maxX, height: window.frame.height)
            }
            try write(sheet, scale: 2, to: folder.appendingPathComponent("01-flight-\(look).png"))

            let start = CALayer()
            start.backgroundColor = desktop
            let window = try stoppedFlight(FlightPanel(screenshot: image, along: path), at: 0)
            // Shows some desktop below and beside the window, so that a cut shadow shows as a line.
            window.frame.origin = CGPoint(x: 20, y: 20)
            start.addSublayer(window)
            start.frame.size = CGSize(width: window.frame.width + 40, height: 230)
            try write(start, scale: 5, to: folder.appendingPathComponent("02-start-large-\(look).png"))
        }
    }

    /// The layers of a real flight panel, in a layer that cuts at the edge of the window as the window does.
    private func stoppedFlight(_ panel: FlightPanel, at progress: Double) throws -> CALayer {
        defer { panel.close() }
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
