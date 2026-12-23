import Cocoa

enum UnsavedEditsAnswer {
    case save, discard, cancel
}

final class EditorWindow: NSWindow, NSWindowDelegate {
    /// Smaller images are centered in a window of this width, so the toolbar
    /// (tools 12-196, colors 206-298, Undo 312-346, trash 374-408, Done 428-500)
    /// keeps a clear space before Done, and between Undo and the trash button.
    static let minimumContentWidth: CGFloat = 512
    /// Minimum width when Attach to Meeting is visible beside Done.
    static let minimumContentWidthWithAttach: CGFloat = 660
    private static let toolbarHeight: CGFloat = 44
    static let deleteMaxX: CGFloat = 408
    private static let toolbarGap: CGFloat = 20
    private static let buttonGap: CGFloat = 8
    private static let doneWidth: CGFloat = 72
    private static let trailingMargin: CGFloat = 12

    private static func minimumWidth(canAttach: Bool, attachWidth: CGFloat) -> CGFloat {
        guard canAttach else { return minimumContentWidth }
        let needed = deleteMaxX + toolbarGap + attachWidth + buttonGap + doneWidth + trailingMargin
        return max(minimumContentWidthWithAttach, needed)
    }

    static func centeredOrigin(for size: NSSize, in visibleFrame: CGRect) -> NSPoint {
        let x = (visibleFrame.midX - size.width / 2).rounded()
        let centeredY = (visibleFrame.midY - size.height / 2).rounded()
        let y = min(max(centeredY, visibleFrame.minY), visibleFrame.maxY - size.height)
        return NSPoint(x: x, y: y)
    }

    var onClose: (() -> Void)?
    var canAttachToMeeting: Bool {
        didSet { updateAttachButtonLayout() }
    }
    let drawingView: DrawingView
    private(set) var attachButton: NSButton
    private let cropOverlay: CropOverlayView
    private let liveText: any EditorLiveText
    private let screens: Screens
    private let activation: OrdinaryWindowActivation
    private let sourcePointScale: CGSize
    private let toolControl: NSSegmentedControl
    private let colorButtons: [AnnotationColor: ColorSwatchButton]
    private let undoButton: NSButton
    private let doneButton: NSButton
    private let toolbarView: NSView
    private let imageDisplaySize: NSSize
    private let fileURL: URL
    private let store: ImageStoring
    private let onAttachToMeeting: (@MainActor (NSImage, CGRect) throws -> Bool)?
    private let showSaveFailure: @MainActor (NSWindow, Error) -> Void
    private let showAttachFailure: @MainActor (NSWindow, Error) -> Void
    private let showDeleteFailure: @MainActor (NSWindow, Error) -> Void
    private let askAboutEdits: @MainActor (NSWindow, @escaping @MainActor (UnsavedEditsAnswer) -> Void) -> Void
    private let showSavedConfirmation: @MainActor (NSRect, CGRect?) -> Void
    private var didClose = false
    private var isAskingAboutEdits = false

    static let openScaleKey = "screenshot.editorOpenScale"

    var activeTool: EditorTool = .draw {
        didSet {
            if activeTool == .text && !liveText.isSupported {
                activeTool = oldValue
                return
            }
            toolControl.selectedSegment = activeTool.rawValue
            drawingView.tool = activeTool
            cropOverlay.isEditing = activeTool == .crop
            let liveTextActive = activeTool == .text
            liveText.setEnabled(liveTextActive)
            if liveTextActive {
                makeFirstResponder(liveText.overlayView)
            } else if let responderView = firstResponder as? NSView,
                      responderView.isDescendant(of: liveText.overlayView) {
                makeFirstResponder(nil)
            }
            let swatchAlpha: CGFloat = activeTool.usesColor ? 1.0 : 0.4
            for button in colorButtons.values {
                button.alphaValue = swatchAlpha
            }
        }
    }

    var selectedColor: AnnotationColor = .red {
        didSet {
            drawingView.color = selectedColor
            for (color, button) in colorButtons {
                button.isSelected = color == selectedColor
            }
        }
    }

    var canUndo: Bool { drawingView.canUndo }

    /// The crop box in image-view coordinates; nil when there is none.
    var cropRect: CGRect? {
        get { cropOverlay.cropRect }
        set { cropOverlay.cropRect = newValue }
    }

    /// Where the picture that Attach to Meeting sends is on screen.
    private var pictureScreenFrame: NSRect {
        convertToScreen(drawingView.convert(cropRect ?? drawingView.bounds, to: nil))
    }

    init(image: NSImage, fileURL: URL, store: ImageStoring, screens: Screens = SystemScreens(),
         liveText: any EditorLiveText,
         activation: OrdinaryWindowActivation = .shared,
         canAttachToMeeting: Bool = false,
         onAttachToMeeting: (@MainActor (NSImage, CGRect) throws -> Bool)? = nil,
         showSaveFailure: @escaping @MainActor (NSWindow, Error) -> Void = EditorWindow.showSaveFailureSheet,
         showAttachFailure: @escaping @MainActor (NSWindow, Error) -> Void = EditorWindow.showAttachFailureSheet,
         showDeleteFailure: @escaping @MainActor (NSWindow, Error) -> Void = EditorWindow.showDeleteFailureSheet,
         askAboutEdits: @escaping @MainActor (NSWindow, @escaping @MainActor (UnsavedEditsAnswer) -> Void) -> Void = EditorWindow.showUnsavedEditsSheet,
         showSavedConfirmation: @escaping @MainActor (NSRect, CGRect?) -> Void = { SavedConfirmationBadge.show(centeredIn: $0, visibleFrame: $1) }) {
        let drawingView = DrawingView(image: image)
        self.drawingView = drawingView
        let pixelSize = drawingView.imagePixelSize
        let scaleX = image.size.width > 0 && pixelSize.width > 0 ? pixelSize.width / image.size.width : 1
        let scaleY = image.size.height > 0 && pixelSize.height > 0 ? pixelSize.height / image.size.height : 1
        self.sourcePointScale = CGSize(width: scaleX > 0 ? scaleX : 1, height: scaleY > 0 ? scaleY : 1)
        self.liveText = liveText
        self.screens = screens
        self.activation = activation
        self.canAttachToMeeting = canAttachToMeeting
        self.fileURL = fileURL
        self.store = store
        self.onAttachToMeeting = onAttachToMeeting
        self.showSaveFailure = showSaveFailure
        self.showAttachFailure = showAttachFailure
        self.showDeleteFailure = showDeleteFailure
        self.askAboutEdits = askAboutEdits
        self.showSavedConfirmation = showSavedConfirmation

        // Size to fit image, capped at 80% of screen (uncapped without screens)
        var w = image.size.width
        var h = image.size.height
        if let visible = screens.mainOrPrimary?.visibleFrame, image.size.width > 0, image.size.height > 0 {
            let maxW = visible.width * 0.8
            let maxH = visible.height * 0.8
            let aspect = image.size.width / image.size.height
            w = min(image.size.width, maxW)
            h = w / aspect
            if h > maxH {
                h = maxH
                w = h * aspect
            }
        }

        let attachButton = NSButton(title: "Attach to Meeting", target: nil, action: nil)
        attachButton.bezelStyle = .rounded
        attachButton.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: nil)
        attachButton.imagePosition = .imageLeading
        attachButton.toolTip = "Attach to Meeting"
        attachButton.setAccessibilityLabel("Attach to Meeting")
        attachButton.isHidden = !canAttachToMeeting
        let attachWidth = max(140, ceil(attachButton.fittingSize.width))
        self.attachButton = attachButton

        let toolbarHeight = Self.toolbarHeight
        let minWidth = Self.minimumWidth(canAttach: canAttachToMeeting, attachWidth: attachWidth)
        let contentWidth = max(w, minWidth)
        imageDisplaySize = NSSize(width: w, height: h)
        let imageFrame = NSRect(x: (contentWidth - w) / 2, y: toolbarHeight, width: w, height: h)
        cropOverlay = CropOverlayView(frame: imageFrame, imagePixelSize: drawingView.imagePixelSize)
        let contentRect = NSRect(x: 0, y: 0, width: contentWidth, height: h + toolbarHeight)

        let tools = EditorTool.allCases
        let toolControl = NSSegmentedControl(
            images: tools.map { NSImage(systemSymbolName: $0.symbolName, accessibilityDescription: $0.label) ?? NSImage() },
            trackingMode: .selectOne,
            target: nil,
            action: nil
        )
        toolControl.segmentStyle = .automatic
        for (index, tool) in tools.enumerated() {
            toolControl.setWidth(29, forSegment: index)
            toolControl.setToolTip(tool.label, forSegment: index)
        }
        if !liveText.isSupported {
            toolControl.setEnabled(false, forSegment: EditorTool.text.rawValue)
            toolControl.setToolTip("Live Text Unavailable", forSegment: EditorTool.text.rawValue)
        }
        toolControl.selectedSegment = EditorTool.draw.rawValue
        toolControl.frame = NSRect(x: 12, y: 8, width: 184, height: 28)
        self.toolControl = toolControl

        var colorButtons: [AnnotationColor: ColorSwatchButton] = [:]
        for (index, color) in AnnotationColor.allCases.enumerated() {
            let button = ColorSwatchButton(color: color)
            button.frame = NSRect(x: 206 + CGFloat(index) * 24, y: 12, width: 20, height: 20)
            button.isSelected = color == .red
            colorButtons[color] = button
        }
        self.colorButtons = colorButtons

        let undoButton = NSButton(frame: NSRect(x: 312, y: 8, width: 34, height: 28))
        undoButton.bezelStyle = .rounded
        undoButton.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: "Undo")
        undoButton.toolTip = "Undo"
        undoButton.isEnabled = false
        self.undoButton = undoButton

        let doneButton = NSButton(title: "Done", target: nil, action: nil)
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"
        self.doneButton = doneButton

        attachButton.frame.size = NSSize(width: attachWidth, height: 28)
        toolbarView = NSView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: toolbarHeight))

        super.init(contentRect: contentRect, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = "Edit Screenshot"
        isReleasedWhenClosed = false
        delegate = self

        drawingView.onAnnotationsChanged = { [weak self] in
            guard let self else { return }
            self.undoButton.isEnabled = self.drawingView.canUndo
        }

        let container = NSView(frame: NSRect(origin: .zero, size: contentRect.size))
        container.wantsLayer = true
        configureToolbar()
        positionTrailingButtons(inWidth: contentWidth)
        container.addSubview(toolbarView)

        drawingView.frame = imageFrame
        container.addSubview(drawingView)
        // Above the drawing view; it passes clicks through while Crop is off.
        container.addSubview(cropOverlay)
        // Above both overlays; hidden and disabled unless Select Text is active.
        liveText.overlayView.frame = imageFrame
        container.addSubview(liveText.overlayView)

        contentView = container
        liveText.attach(to: drawingView, image: image)
        if let visible = screens.mainOrPrimary?.visibleFrame {
            setFrameOrigin(Self.centeredOrigin(for: frame.size, in: visible))
        } else {
            center()
        }
    }

    private func configureToolbar() {
        toolControl.target = self
        toolControl.action = #selector(toolChanged(_:))
        toolbarView.addSubview(toolControl)

        for color in AnnotationColor.allCases {
            if let button = colorButtons[color] {
                button.target = self
                button.action = #selector(colorTapped(_:))
                toolbarView.addSubview(button)
            }
        }

        undoButton.target = self
        undoButton.action = #selector(undo(_:))
        toolbarView.addSubview(undoButton)

        let deleteButton = NSButton(frame: NSRect(x: Self.deleteMaxX - 34, y: 8, width: 34, height: 28))
        deleteButton.bezelStyle = .rounded
        deleteButton.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "Move to Trash")
        deleteButton.toolTip = "Move to Trash"
        deleteButton.target = self
        deleteButton.action = #selector(deleteTapped)
        toolbarView.addSubview(deleteButton)

        attachButton.target = self
        attachButton.action = #selector(attachToMeetingTapped)
        toolbarView.addSubview(attachButton)

        doneButton.target = self
        doneButton.action = #selector(doneTapped)
        toolbarView.addSubview(doneButton)
    }

    private func positionTrailingButtons(inWidth contentWidth: CGFloat) {
        let doneX = contentWidth - Self.trailingMargin - Self.doneWidth
        doneButton.frame = NSRect(x: doneX, y: 8, width: Self.doneWidth, height: 28)
        let attachWidth = attachButton.frame.width
        attachButton.frame = NSRect(x: doneX - Self.buttonGap - attachWidth, y: 8, width: attachWidth, height: 28)
    }

    private func updateAttachButtonLayout() {
        attachButton.isHidden = !canAttachToMeeting
        let minWidth = Self.minimumWidth(canAttach: canAttachToMeeting, attachWidth: attachButton.frame.width)
        let targetWidth = max(imageDisplaySize.width, minWidth)
        let targetHeight = imageDisplaySize.height + Self.toolbarHeight
        if let container = contentView, container.frame.width != targetWidth {
            setContentSize(NSSize(width: targetWidth, height: targetHeight))
            toolbarView.frame = NSRect(x: 0, y: 0, width: targetWidth, height: Self.toolbarHeight)
            let imageFrame = NSRect(x: (targetWidth - imageDisplaySize.width) / 2, y: Self.toolbarHeight,
                                    width: imageDisplaySize.width, height: imageDisplaySize.height)
            drawingView.frame = imageFrame
            cropOverlay.frame = imageFrame
            liveText.overlayView.frame = imageFrame
        }
        positionTrailingButtons(inWidth: contentView?.frame.width ?? targetWidth)
    }

    @objc private func toolChanged(_ sender: NSSegmentedControl) {
        if let tool = EditorTool(rawValue: sender.selectedSegment) {
            activeTool = tool
        }
    }

    @objc private func colorTapped(_ sender: ColorSwatchButton) {
        selectedColor = sender.swatchColor
    }

    /// Reached by both the toolbar Undo button and Cmd+Z via `StatusMenu.applicationMenu()`.
    @objc func undo(_ sender: Any?) {
        drawingView.undo()
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(undo(_:)) {
            return drawingView.canUndo
        }
        return super.validateMenuItem(menuItem)
    }

    /// `EditorWindow` places and clamps itself against the injected `Screens` seam rather than ambient `NSScreen`.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    private func screen(for rect: NSRect) -> ScreenGeometry? {
        if let index = ScreenCoordinates.bestScreenIndex(for: rect, screenFrames: screens.all.map(\.frame)) {
            return screens.all[index]
        }
        return ScreenGeometry.under(CGPoint(x: rect.midX, y: rect.midY), in: screens.all)
    }

    private func compositedImage() throws -> NSImage {
        let composited = try drawingView.compositeImage(croppedTo: cropRect)
        guard sourcePointScale.width != 1 || sourcePointScale.height != 1,
              let cgImage = composited.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return composited
        }
        let pointSize = NSSize(
            width: CGFloat(cgImage.width) / sourcePointScale.width,
            height: CGFloat(cgImage.height) / sourcePointScale.height
        )
        return NSImage(cgImage: cgImage, size: pointSize)
    }

    func present(from sourceFrame: NSRect? = nil, reducedMotion: Bool = Motion.isReduced) {
        didClose = false
        if let sourceFrame, let targetScreen = screen(for: sourceFrame) {
            setFrameOrigin(Self.centeredOrigin(for: frame.size, in: targetScreen.visibleFrame))
        }
        let targetFrame = frame

        if reducedMotion {
            alphaValue = 0
            activation.open(self)
            makeKeyAndOrderFront(nil)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = ScreenshotMotion.editorOpenReducedDuration
                ctx.timingFunction = Motion.easeOut
                animator().alphaValue = 1
            }
            return
        }

        let startOrigin = ScreenshotMotion.editorOpenStartOrigin(from: sourceFrame, to: targetFrame)
        let startFrame = NSRect(origin: startOrigin, size: targetFrame.size)
        setFrame(startFrame, display: false)
        alphaValue = 0
        activation.open(self)
        makeKeyAndOrderFront(nil)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = ScreenshotMotion.editorOpenDuration
            ctx.timingFunction = ScreenshotMotion.springCurve
            animator().setFrame(targetFrame, display: true)
            animator().alphaValue = 1
        }

        if let container = contentView, let layer = container.layer {
            layer.springScale(
                from: 0.92,
                size: container.bounds.size,
                stiffness: 360,
                damping: 28,
                maxDuration: ScreenshotMotion.editorOpenDuration,
                key: Self.openScaleKey
            )
        }
    }

    /// Shows the reason and returns nil when the edits are not saved.
    private func saveEdits() -> NSImage? {
        do {
            let composite = try compositedImage()
            try store.saveAnnotated(image: composite, to: fileURL)
            return composite
        } catch {
            Log.capture.error("Edited screenshot not saved: \(ErrorTag(error))")
            showSaveFailure(self, error)
            return nil
        }
    }

    @objc func doneTapped() {
        guard saveEdits() != nil else { return }
        let anchorFrame = frame
        let visibleFrame = screen(for: anchorFrame)?.visibleFrame ?? screen?.visibleFrame
        close()
        showSavedConfirmation(anchorFrame, visibleFrame)
    }

    @objc func attachToMeetingTapped() {
        guard canAttachToMeeting, let onAttachToMeeting else { return }
        var edited: NSImage?
        if hasUnsavedEdits {
            edited = saveEdits()
            if edited == nil { return }
        }
        do {
            guard try onAttachToMeeting(edited ?? compositedImage(), pictureScreenFrame) else { return }
        } catch {
            Log.meeting.error("Edited screenshot not attached to meeting: \(ErrorTag(error))")
            showAttachFailure(self, error)
            return
        }
        close()
    }

    static func showSaveFailureSheet(on window: NSWindow, error: Error) {
        let alert = NSAlert()
        alert.messageText = "Edits Not Saved"
        alert.informativeText = error is NoImageData ? error.localizedDescription
            : "\(error.localizedDescription) The edited screenshot is on the clipboard."
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    static func showAttachFailureSheet(on window: NSWindow, error: Error) {
        let alert = NSAlert()
        alert.messageText = "Could Not Attach Screenshot"
        alert.informativeText = MeetingTypedNotesSession.imageProblemMessage(error)
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    static func showDeleteFailureSheet(on window: NSWindow, error: Error) {
        let alert = NSAlert()
        alert.messageText = "Screenshot Not Deleted"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    static func unsavedEditsAlert(count: Int, quitting: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = count == 1 ? "Save the Edits to This Screenshot?" : "Save the Edits to \(count) Screenshots?"
        alert.informativeText = "If you discard the edits, the \(count == 1 ? "screenshot stays" : "screenshots stay") as captured."
        alert.addButton(withTitle: quitting ? "Save and Quit" : "Save")
        alert.addButton(withTitle: quitting ? "Discard and Quit" : "Discard").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert
    }

    private static func answer(for response: NSApplication.ModalResponse) -> UnsavedEditsAnswer {
        switch response {
        case .alertFirstButtonReturn: .save
        case .alertSecondButtonReturn: .discard
        default: .cancel
        }
    }

    static func showUnsavedEditsSheet(on window: NSWindow, answered: @escaping @MainActor (UnsavedEditsAnswer) -> Void) {
        unsavedEditsAlert(count: 1, quitting: false).beginSheetModal(for: window) { answered(answer(for: $0)) }
    }

    static func askAboutEditsBeforeQuit(count: Int) -> UnsavedEditsAnswer {
        NSApp.activate()
        return answer(for: unsavedEditsAlert(count: count, quitting: true).runModal())
    }

    /// Asks one time for all `editors`. False keeps the app open.
    static func mayQuit(with editors: [EditorWindow],
                        ask: (Int) -> UnsavedEditsAnswer = EditorWindow.askAboutEditsBeforeQuit) -> Bool {
        let edited = editors.filter(\.hasUnsavedEdits)
        guard !edited.isEmpty else { return true }
        switch ask(edited.count) {
        case .discard:
            return true
        case .cancel:
            edited.forEach { $0.bringForward() }
            return false
        case .save:
            guard let failed = edited.first(where: { $0.saveEdits() == nil }) else { return true }
            failed.bringForward()
            return false
        }
    }

    private func bringForward() {
        activation.open(self)
        makeKeyAndOrderFront(nil)
    }

    var hasUnsavedEdits: Bool { drawingView.canUndo || cropRect != nil }

    @objc func deleteTapped() {
        do {
            try store.delete(at: fileURL)
        } catch {
            Log.capture.error("Screenshot not moved to the Trash: \(ErrorTag(error))")
            showDeleteFailure(self, error)
            return
        }
        close()
    }

    override func cancelOperation(_ sender: Any?) {
        requestClose()
    }

    private func requestClose() {
        guard hasUnsavedEdits else {
            close()
            return
        }
        guard !isAskingAboutEdits else { return }
        isAskingAboutEdits = true
        askAboutEdits(self) { [weak self] answer in
            guard let self else { return }
            isAskingAboutEdits = false
            switch answer {
            case .save: doneTapped()
            case .discard: close()
            case .cancel: break
            }
        }
    }

    override func close() {
        super.close()
        finishClose()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard hasUnsavedEdits else { return true }
        requestClose()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        finishClose()
    }

    /// Runs once whether the window closes from Done, Attach to Meeting, Delete,
    /// Escape, the title-bar close button, or a programmatic `close()`.
    private func finishClose() {
        guard !didClose else { return }
        didClose = true
        liveText.stop()
        activation.close(self)
        onClose?()
    }
}

private final class ColorSwatchButton: NSButton {
    let swatchColor: AnnotationColor

    var isSelected = false {
        didSet { needsDisplay = true }
    }

    init(color: AnnotationColor) {
        self.swatchColor = color
        super.init(frame: .zero)
        isBordered = false
        title = ""
        toolTip = color.label
        setAccessibilityLabel(color.label)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let dotRect = bounds.insetBy(dx: 4, dy: 4)
        let dotPath = NSBezierPath(ovalIn: dotRect)
        swatchColor.nsColor.setFill()
        dotPath.fill()

        NSColor.labelColor.withAlphaComponent(0.25).setStroke()
        dotPath.lineWidth = 0.75
        dotPath.stroke()

        if isSelected {
            let ringRect = bounds.insetBy(dx: 1.25, dy: 1.25)
            let ringPath = NSBezierPath(ovalIn: ringRect)
            NSColor.labelColor.withAlphaComponent(0.85).setStroke()
            ringPath.lineWidth = 1.5
            ringPath.stroke()
        }
    }
}

#if DEBUG
extension EditorWindow {
    func addPreviewStroke(_ path: NSBezierPath, color: AnnotationColor = .red) {
        drawingView.addPreviewStroke(path, color: color)
    }

    func addPreviewAnnotation(_ annotation: Annotation) {
        drawingView.addPreviewAnnotation(annotation)
    }
}
#endif
