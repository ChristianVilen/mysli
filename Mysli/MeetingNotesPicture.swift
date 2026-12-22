import Cocoa

/// Stands in for a notes view that leaves the panel, because the meeting viewer can take the real one in the same turn.
final class MeetingNotesPicture: NSView {
    private let image: CGImage

    init?(of view: NSView) {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
        guard let image = bitmap.cgImage else { return nil }
        self.image = image
        super.init(frame: view.frame)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() { layer?.contents = image }
}
