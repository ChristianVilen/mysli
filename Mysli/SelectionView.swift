import Cocoa

class SelectionView: NSView {
    enum Mode { case selection, windowCapture }

    var onSelection: ((CGRect) -> Void)?
    var onWindowSelection: ((WindowInfo) -> Void)?
    var onCancel: (() -> Void)?
    var onToggleMode: (() -> Void)?
    var onPointerMoved: (() -> Void)?
    var windowListProvider: WindowListProvider = CGWindowListProvider()
    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }

    private(set) var mode: Mode = .selection
    private var origin: NSPoint = .zero
    private(set) var selectionRect: NSRect = .zero
    private var isDragging = false
    private var windows: [WindowInfo] = []
    private(set) var highlightedWindow: WindowInfo?
    private var trackingArea: NSTrackingArea?

    /// Keeps mode, cursor stack, and window highlights in sync across every
    /// screen's overlay in a multi-display selection session.
    static func synchronize(_ views: [SelectionView], windowListProvider: WindowListProvider) {
        struct WeakView { weak var value: SelectionView? }
        let peers = views.map { WeakView(value: $0) }

        for view in views {
            view.onToggleMode = { [weak view] in
                guard let view else { return }
                let nextMode: Mode = view.mode == .selection ? .windowCapture : .selection
                let windows = nextMode == .windowCapture ? windowListProvider.windowsOnScreen() : []
                NSCursor.pop()
                (nextMode == .windowCapture ? Self.cameraCursor : .crosshair).push()
                for peer in peers {
                    peer.value?.applyMode(nextMode, windows: windows)
                }
            }
            view.onPointerMoved = {
                for peer in peers {
                    peer.value?.refreshWindowHighlight()
                }
            }
        }
    }

    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: mode == .selection ? .crosshair : Self.cameraCursor)
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onCancel?()
        } else if event.keyCode == 49 { // Space
            if let onToggleMode {
                onToggleMode()
            } else {
                toggleMode()
            }
        }
    }

    private func toggleMode() {
        let nextMode: Mode = mode == .selection ? .windowCapture : .selection
        let nextWindows = nextMode == .windowCapture ? windowListProvider.windowsOnScreen() : []
        NSCursor.pop()
        (nextMode == .windowCapture ? Self.cameraCursor : .crosshair).push()
        applyMode(nextMode, windows: nextWindows)
    }

    func applyMode(_ newMode: Mode, windows: [WindowInfo]) {
        mode = newMode
        if newMode == .windowCapture {
            isDragging = false
            selectionRect = .zero
            self.windows = windows
            refreshWindowHighlight()
            setupTrackingArea()
        } else {
            highlightedWindow = nil
            self.windows = []
            removeTrackingArea()
        }
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    // MARK: - Tracking Area

    private func setupTrackingArea() {
        removeTrackingArea()
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    private func removeTrackingArea() {
        if let area = trackingArea { removeTrackingArea(area); trackingArea = nil }
    }

    // MARK: - Mouse (selection mode)

    override func mouseDown(with event: NSEvent) {
        guard mode == .selection else { return }
        origin = clamp(convert(event.locationInWindow, from: nil))
        selectionRect = .zero
        isDragging = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard mode == .selection, isDragging else { return }
        let current = clamp(convert(event.locationInWindow, from: nil))
        selectionRect = NSRect(
            x: min(origin.x, current.x),
            y: min(origin.y, current.y),
            width: abs(current.x - origin.x),
            height: abs(current.y - origin.y)
        )
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if mode == .windowCapture {
            // The pointer may not have moved since the mode switch, or since
            // the last mouseMoved, so look again.
            refreshWindowHighlight()
            if let win = highlightedWindow {
                onWindowSelection?(win)
            } else {
                // Clicking empty space in window mode ends the session, the
                // same way Esc does.
                onCancel?()
            }
            return
        }
        isDragging = false
        guard selectionRect.width > 1, selectionRect.height > 1 else {
            onCancel?()
            return
        }
        onSelection?(selectionRect)
    }

    // MARK: - Mouse (window mode)

    override func mouseMoved(with event: NSEvent) {
        guard mode == .windowCapture else { return }
        if let onPointerMoved {
            onPointerMoved()
        } else {
            refreshWindowHighlight()
        }
    }

    func refreshWindowHighlight() {
        guard mode == .windowCapture else { return }
        let screenPoint = pointerLocation()
        highlightedWindow = windows.first { $0.frame.contains(screenPoint) }
        needsDisplay = true
    }

    private func clamp(_ point: NSPoint) -> NSPoint {
        NSPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX),
            y: min(max(point.y, bounds.minY), bounds.maxY)
        )
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.3).setFill()
        bounds.fill()

        if mode == .windowCapture {
            drawWindowHighlight()
            return
        }

        guard isDragging, selectionRect.width > 0 else { return }

        NSColor.clear.setFill()
        selectionRect.fill(using: .copy)

        NSColor.white.withAlphaComponent(0.8).setStroke()
        let path = NSBezierPath(rect: selectionRect)
        path.lineWidth = 1.5
        path.stroke()

        let text = "\(Int(selectionRect.width)) × \(Int(selectionRect.height))"
        let size = (text as NSString).size(withAttributes: SizeLabel.attributes)
        let labelOrigin = NSPoint(
            x: selectionRect.midX - size.width / 2,
            y: selectionRect.minY - size.height - 6
        )
        (text as NSString).draw(at: labelOrigin, withAttributes: SizeLabel.attributes)
    }

    private func drawWindowHighlight() {
        guard let win = highlightedWindow,
              let screenOrigin = window?.screen?.frame.origin ?? window?.frame.origin else { return }
        // Convert NS screen coords to view coords
        let viewRect = NSRect(
            x: win.frame.origin.x - screenOrigin.x,
            y: win.frame.origin.y - screenOrigin.y,
            width: win.frame.width,
            height: win.frame.height
        )
        NSColor.systemBlue.withAlphaComponent(0.2).setFill()
        viewRect.fill()
        NSColor.systemBlue.withAlphaComponent(0.5).setStroke()
        let path = NSBezierPath(rect: viewRect)
        path.lineWidth = 2
        path.stroke()
    }

    // MARK: - Camera Cursor

    private static let cameraCursor: NSCursor = {
        if let img = NSImage(systemSymbolName: "camera.fill", accessibilityDescription: "Window capture") {
            let config = NSImage.SymbolConfiguration(pointSize: 24, weight: .regular)
            let configured = img.withSymbolConfiguration(config) ?? img
            return NSCursor(image: configured, hotSpot: NSPoint(x: 12, y: 12))
        }
        return .crosshair
    }()
}

#if DEBUG
extension SelectionView {
    func showPreviewSelection(_ rect: NSRect) {
        selectionRect = rect
        isDragging = true
    }
}
#endif
