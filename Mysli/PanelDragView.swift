import Cocoa

/// Moves something by dragging and reports the offset from where the drag began, in screen
/// points. Mysli is never the active app, so the first click must count.
class PanelDragView: NSView {
    var onBegan: (() -> Void)?
    var onMoved: ((CGSize) -> Void)?
    var onEnded: (() -> Void)?
    /// The pointer in screen coordinates. Not the event's window location: the window moves
    /// during the drag, so converting that through its current frame makes the drag jitter.
    var mouseLocation: () -> CGPoint = { NSEvent.mouseLocation }
    private var start: CGPoint?

    /// A press on such a view, or on a view inside it, keeps its own meaning. A press anywhere else
    /// in this view, labels included, drags.
    func keepsItsOwnPress(_ view: NSView) -> Bool {
        view is NSButton
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        var view: NSView? = hit
        while let current = view, current !== self {
            if keepsItsOwnPress(current) { return hit }
            view = current.superview
        }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        start = mouseLocation()
        onBegan?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let point = mouseLocation()
        onMoved?(CGSize(width: point.x - start.x, height: point.y - start.y))
    }

    override func mouseUp(with event: NSEvent) {
        guard start != nil else { return }
        start = nil
        onEnded?()
    }
}
