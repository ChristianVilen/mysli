import Cocoa

enum DisplayFrameTicks {
    /// Ticks in step with the fastest display, so that a panel moves on each frame on any display.
    /// Calls `tick` once for each frame until the returned closure runs.
    static func start(_ tick: @escaping @MainActor () -> Void) -> () -> Void {
        let fastest = NSScreen.screens.max { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond }
        guard let link = fastest?.displayLink(target: FrameTickTarget(tick), selector: #selector(FrameTickTarget.step))
        else { return {} }
        link.add(to: .main, forMode: .common)
        return { link.invalidate() }
    }
}

/// A display link calls a selector on its target, and keeps the target until it is invalidated.
private final class FrameTickTarget: NSObject {
    private let tick: @MainActor () -> Void

    init(_ tick: @escaping @MainActor () -> Void) {
        self.tick = tick
    }

    // The link runs on the main run loop.
    @objc func step(_ link: CADisplayLink) {
        MainActor.assumeIsolated { tick() }
    }
}
