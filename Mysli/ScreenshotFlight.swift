import Cocoa

extension FlightPath {
    private static let maxPictureSide: CGFloat = 200

    /// The way of a small picture of a screenshot to the Notes button. Nil when no flight may run.
    static func resolve(
        imageSize: CGSize,
        from source: CGRect?,
        to button: CGRect?,
        in screens: [ScreenGeometry],
        reduceMotion: Bool,
        hidesMeetingText: Bool
    ) -> FlightPath? {
        guard !reduceMotion, !hidesMeetingText, let source else { return nil }

        let scale = min(1, source.width / imageSize.width, source.height / imageSize.height,
                        maxPictureSide / max(imageSize.width, imageSize.height))
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let start = CGRect(x: source.midX - size.width / 2, y: source.midY - size.height / 2,
                           width: size.width, height: size.height)
        return resolve(from: start, to: button, in: screens)
    }
}

/// Lets a small copy of an attached screenshot fly into the Notes button of the meeting controls. The number on the
/// button changes when the picture arrives, or at once when no flight runs.
@MainActor
final class ScreenshotFlights {
    static let limit = 3

    private let controls: MeetingControlsPanel
    private let recorder: MeetingRecorder
    private let save: @MainActor (NSImage) throws -> Bool
    private let screens: Screens
    private let reduceMotion: () -> Bool
    private let run: FlightPanel.Runner
    /// The oldest is first.
    private var flights: [FlightPanel] = []

    /// `save` puts the picture into the notes, and returns false when no meeting takes it.
    init(controls: MeetingControlsPanel, recorder: MeetingRecorder,
         save: @escaping @MainActor (NSImage) throws -> Bool,
         screens: Screens = SystemScreens(),
         reduceMotion: @escaping () -> Bool = { Motion.isReduced },
         run: @escaping FlightPanel.Runner = { flight, completion in flight.animate(completion: completion) }) {
        self.controls = controls
        self.recorder = recorder
        self.save = save
        self.screens = screens
        self.reduceMotion = reduceMotion
        self.run = run
        controls.onControlsReloaded = { [weak self] in self?.endFlightsThatMayNotShow() }
    }

    /// Saves `image`, and then shows the attachment. `sourceFrame` is where the user saw the picture, in screen
    /// coordinates. Returns false when no meeting took it.
    func attach(_ image: NSImage, from sourceFrame: CGRect?) throws -> Bool {
        controls.expectAttachment()
        do {
            guard try save(image) else {
                controls.attachmentFailed()
                return false
            }
        } catch {
            controls.attachmentFailed()
            throw error
        }
        if let path = FlightPath.resolve(
            imageSize: image.size, from: sourceFrame, to: controls.notesButtonScreenFrame, in: screens.all,
            reduceMotion: reduceMotion(), hidesMeetingText: recorder.hidesMeetingText
        ) {
            fly(image, along: path)
        } else {
            controls.attachmentLanded()
        }
        return true
    }

    private func fly(_ image: NSImage, along path: FlightPath) {
        if flights.count >= Self.limit { finish(flights[0]) }
        let flight = FlightPanel(screenshot: image, along: path)
        flights.append(flight)
        flight.orderFrontRegardless()
        run(flight) { [weak self, weak flight] in
            if let flight { self?.finish(flight) }
        }
    }

    private func endFlightsThatMayNotShow() {
        guard recorder.hidesMeetingText || controls.notesButtonScreenFrame == nil else { return }
        for flight in flights { finish(flight) }
    }

    private func finish(_ flight: FlightPanel) {
        guard let index = flights.firstIndex(where: { $0 === flight }) else { return }
        flights.remove(at: index)
        flight.removePicture()
        controls.attachmentLanded()
    }
}

extension FlightPanel {
    convenience init(screenshot: NSImage, along path: FlightPath) {
        let cornerRadius: CGFloat = 6
        let pixels = CALayer()
        pixels.contents = ThumbnailPanel.downscaled(screenshot, to: path.start.size)
        pixels.cornerRadius = cornerRadius
        let picture = NSView()
        // Before `wantsLayer`, so that AppKit does not replace the contents of the layer.
        picture.layer = pixels
        picture.wantsLayer = true
        // AppKit writes this value over `masksToBounds` of the layer.
        picture.clipsToBounds = true
        self.init(carrying: picture, along: path, cornerRadius: cornerRadius,
                  level: NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1))
    }
}
