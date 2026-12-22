import Cocoa

/// Stands in for a part of the panel that fades out, because the real view already has its new place, or another window.
final class MeetingPanelPicture: NSView {
    private(set) weak var source: NSView?
    private let image: CGImage

    init?(of view: NSView) {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
        guard let image = bitmap.cgImage else { return nil }
        self.image = image
        source = view
        super.init(frame: view.frame)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() { layer?.contents = image }
}

/// The solid background of the notes over the drawer, while the notes come or go and the drawer stays. It hides the
/// transcript in its new place until the notes there are gone.
final class MeetingPanelCover: NSView {
    init() {
        super.init(frame: .zero)
        // Without it, the view has no layer yet when its fade starts.
        wantsLayer = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ dirtyRect: NSRect) {
        MeetingControlsPanel.Colors.drawer.setFill()
        bounds.fill()
    }
}
