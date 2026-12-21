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
    var backdrop: CGImage? {
        didSet { updateBackdropLayer() }
    }

    private(set) var mode: Mode = .selection
    private var origin: NSPoint = .zero
    private(set) var selectionRect: NSRect = .zero
    private var isDragging = false
    private var windows: [WindowInfo] = []
    private(set) var highlightedWindow: WindowInfo?
    private var trackingArea: NSTrackingArea?

    // GPU-composited sublayers so the frozen full-display backdrop uploads once
    // and dragging only updates lightweight vector paths at display refresh rate.
    let backdropLayer = CALayer()
    let dimLayer = CAShapeLayer()
    let selectionBorderLayer = CAShapeLayer()
    let windowHighlightLayer = CAShapeLayer()
    let sizeLabelLayer = CATextLayer()

    private static let sizeLabelTextAttributes: [NSAttributedString.Key: Any] =
        SizeLabel.attributes.filter { $0.key != .backgroundColor }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayers()
    }

    private func setupLayers() {
        let rootLayer = CALayer()
        rootLayer.backgroundColor = NSColor.clear.cgColor

        backdropLayer.contentsGravity = .resize

        dimLayer.fillColor = NSColor.black.withAlphaComponent(0.3).cgColor
        dimLayer.fillRule = .evenOdd

        selectionBorderLayer.fillColor = nil
        selectionBorderLayer.strokeColor = NSColor.white.withAlphaComponent(0.8).cgColor
        selectionBorderLayer.lineWidth = 1.5

        windowHighlightLayer.lineWidth = 2

        sizeLabelLayer.backgroundColor = (SizeLabel.attributes[.backgroundColor] as? NSColor)?.cgColor
        sizeLabelLayer.alignmentMode = .center
        sizeLabelLayer.isHidden = true

        rootLayer.addSublayer(backdropLayer)
        rootLayer.addSublayer(dimLayer)
        rootLayer.addSublayer(selectionBorderLayer)
        rootLayer.addSublayer(windowHighlightLayer)
        rootLayer.addSublayer(sizeLabelLayer)

        // Assign the hosting layer before opting into layer hosting.
        layer = rootLayer
        wantsLayer = true
        updateAppearanceColors()
        updateBackdropLayer()
        updateLayerLayout()
    }

    override func layout() {
        super.layout()
        updateLayerLayout()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayerLayout()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            windowHighlightLayer.fillColor = NSColor.systemBlue.withAlphaComponent(0.2).cgColor
            windowHighlightLayer.strokeColor = NSColor.systemBlue.withAlphaComponent(0.5).cgColor
        }
    }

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
            highlightedWindow = windows.first { $0.frame.contains(pointerLocation()) }
            setupTrackingArea()
        } else {
            highlightedWindow = nil
            self.windows = []
            removeTrackingArea()
        }
        window?.invalidateCursorRects(for: self)
        updateSelectionAndHighlightLayers()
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
        updateSelectionAndHighlightLayers()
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
        updateSelectionAndHighlightLayers()
    }

    private func clamp(_ point: NSPoint) -> NSPoint {
        NSPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX),
            y: min(max(point.y, bounds.minY), bounds.maxY)
        )
    }

    // MARK: - Layer Rendering

    private func updateBackdropLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        backdropLayer.contents = backdrop
        backdropLayer.isHidden = mode == .windowCapture || backdrop == nil
    }

    private func updateLayerLayout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        layer?.contentsScale = scale
        dimLayer.contentsScale = scale
        selectionBorderLayer.contentsScale = scale
        windowHighlightLayer.contentsScale = scale
        sizeLabelLayer.contentsScale = scale

        backdropLayer.frame = bounds
        dimLayer.frame = bounds
        selectionBorderLayer.frame = bounds
        windowHighlightLayer.frame = bounds

        updateSelectionAndHighlightLayers()
    }

    private func updateSelectionAndHighlightLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        backdropLayer.isHidden = mode == .windowCapture || backdrop == nil

        if mode == .windowCapture {
            // Window mode hit-tests and captures live windows, so hide the frozen
            // backdrop while keeping it stored in case the user toggles back.
            dimLayer.path = CGPath(rect: bounds, transform: nil)
            selectionBorderLayer.isHidden = true
            sizeLabelLayer.isHidden = true

            if let win = highlightedWindow,
               let screenOrigin = window?.screen?.frame.origin ?? window?.frame.origin {
                let viewRect = CGRect(
                    x: win.frame.origin.x - screenOrigin.x,
                    y: win.frame.origin.y - screenOrigin.y,
                    width: win.frame.width,
                    height: win.frame.height
                )
                windowHighlightLayer.path = CGPath(rect: viewRect, transform: nil)
                windowHighlightLayer.isHidden = false
            } else {
                windowHighlightLayer.isHidden = true
            }
            return
        }

        windowHighlightLayer.isHidden = true

        let hasSelection = isDragging && selectionRect.width > 0 && selectionRect.height > 0
        let dimPath = CGMutablePath()
        dimPath.addRect(bounds)
        if hasSelection {
            dimPath.addRect(selectionRect)
        }
        dimLayer.path = dimPath

        guard hasSelection else {
            selectionBorderLayer.isHidden = true
            sizeLabelLayer.isHidden = true
            return
        }

        selectionBorderLayer.path = CGPath(rect: selectionRect, transform: nil)
        selectionBorderLayer.isHidden = false

        let text = "\(Int(selectionRect.width)) × \(Int(selectionRect.height))"
        let attributed = NSAttributedString(string: text, attributes: Self.sizeLabelTextAttributes)
        let size = attributed.size()
        let labelWidth = ceil(size.width) + 8
        let labelHeight = ceil(size.height)
        let gap: CGFloat = 6
        var originY = selectionRect.minY - labelHeight - gap
        if originY < bounds.minY {
            originY = selectionRect.minY + gap
        }
        originY = min(max(originY, bounds.minY), max(bounds.minY, bounds.maxY - labelHeight))
        let maxOriginX = max(bounds.minX, bounds.maxX - labelWidth)
        let originX = min(max((selectionRect.midX - labelWidth / 2).rounded(), bounds.minX), maxOriginX)

        sizeLabelLayer.string = attributed
        sizeLabelLayer.frame = CGRect(
            x: originX,
            y: originY.rounded(),
            width: labelWidth,
            height: labelHeight
        )
        sizeLabelLayer.isHidden = false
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
        updateSelectionAndHighlightLayers()
    }
}
#endif
