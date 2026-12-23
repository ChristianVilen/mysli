import Cocoa

/// Lets a copy of the pill fly into the status icon after a meeting, while the panel itself is already gone.
@MainActor
final class SavedPillFlight {
    private let run: FlightPanel.Runner
    private var flight: FlightPanel?

    init(run: @escaping FlightPanel.Runner) {
        self.run = run
    }

    func start(_ pill: NSView, along path: FlightPath) {
        end()
        let next = FlightPanel(carrying: pill, along: path, cornerRadius: MeetingControlsPanel.Layout.cornerRadius,
                               level: NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1))
        flight = next
        next.orderFrontRegardless()
        run(next) { [weak self, weak next] in
            if let next, self?.flight === next { self?.end() }
        }
    }

    func end() {
        flight?.removePicture()
        flight = nil
    }
}
