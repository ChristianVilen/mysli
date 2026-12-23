import XCTest
@testable import Mysli

@MainActor
final class EditorWindowTests: XCTestCase {
    private var store: FakeImageStore!
    private var liveText: FakeEditorLiveText!
    private var fileURL: URL!
    private var editor: EditorWindow!
    private var closeCount = 0
    private var shownSaveFailures: [String] = []
    private var savedConfirmationFrames: [NSRect] = []
    private var shownDeleteFailures: [String] = []
    private var editQuestions: [@MainActor (UnsavedEditsAnswer) -> Void] = []

    /// 1000x800 visible: the 80% cap (800x640) stays above the editor's
    /// minimum content width, so the cap test and the minimum-width test
    /// don't mask each other.
    private let screens = FakeScreens(
        all: [ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1000, height: 828),
                             visibleFrame: CGRect(x: 0, y: 0, width: 1000, height: 800))],
        mainIndex: 0
    )

    override func setUp() {
        super.setUp()
        store = FakeImageStore()
        liveText = FakeEditorLiveText()
        fileURL = URL(fileURLWithPath: "/tmp/mysli-test/shot.png")
        closeCount = 0
        shownSaveFailures = []
        savedConfirmationFrames = []
        shownDeleteFailures = []
        editQuestions = []
        editor = EditorWindow(image: bitmapImage(side: 20), fileURL: fileURL, store: store, screens: screens,
                              liveText: liveText,
                              activation: .fake(),
                              showSaveFailure: { [unowned self] _, error in
                                  self.shownSaveFailures.append(error.localizedDescription)
                              },
                              showDeleteFailure: { [unowned self] _, error in
                                  self.shownDeleteFailures.append(error.localizedDescription)
                              },
                              askAboutEdits: { [unowned self] _, answered in self.editQuestions.append(answered) },
                              showSavedConfirmation: { [unowned self] frame, _ in
                                  self.savedConfirmationFrames.append(frame)
                              })
        editor.onClose = { [unowned self] in self.closeCount += 1 }
    }

    override func tearDown() {
        editor?.close()
        editor = nil
        super.tearDown()
    }

    private func bitmapImage(side: Int) -> NSImage {
        NSImage(cgImage: MockScreenCapture.makeImage(width: side, height: side), size: NSSize(width: side, height: side))
    }

    func testDoneSavesAnnotatedImageToItsOwnURL() {
        let expectedFrame = editor.frame
        editor.doneTapped()

        XCTAssertEqual(store.annotatedCalls.count, 1)
        XCTAssertEqual(store.annotatedCalls[0].url, fileURL)
        XCTAssertTrue(store.deletedURLs.isEmpty)
        XCTAssertEqual(closeCount, 1)
        XCTAssertEqual(savedConfirmationFrames, [expectedFrame])
    }

    func testDoneKeepsTheEditorOpenAndShowsTheReasonWhenTheSaveFails() {
        store.annotatedSaveError = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "The disk is full."])

        editor.doneTapped()

        XCTAssertEqual(closeCount, 0)
        XCTAssertEqual(shownSaveFailures, ["The disk is full."])
        XCTAssertTrue(savedConfirmationFrames.isEmpty)
    }

    func testDeleteRemovesItsOwnFile() {
        editor.deleteTapped()

        XCTAssertEqual(store.deletedURLs, [fileURL])
        XCTAssertTrue(store.annotatedCalls.isEmpty)
        XCTAssertTrue(savedConfirmationFrames.isEmpty)
        XCTAssertEqual(closeCount, 1)
    }

    func testFailedDeleteKeepsTheEditorOpenAndShowsTheReason() {
        store.deleteError = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "The volume has no Trash."])

        editor.deleteTapped()

        XCTAssertEqual(closeCount, 0)
        XCTAssertEqual(shownDeleteFailures, ["The volume has no Trash."])
    }

    // MARK: - Closing with edits

    private func drawAnArrow(in editor: EditorWindow) {
        editor.activeTool = .arrow
        editor.drawingView.beginDrag(at: CGPoint(x: 2, y: 2))
        editor.drawingView.drag(to: CGPoint(x: 18, y: 18))
        editor.drawingView.endDrag()
    }

    func testEscapeWithoutEditsClosesAtOnce() {
        editor.activeTool = .text

        editor.cancelOperation(nil)

        XCTAssertTrue(editQuestions.isEmpty)
        XCTAssertEqual(closeCount, 1)
    }

    func testEscapeAndTheCloseButtonAskOnceWhenThereAreEdits() {
        editor.cropRect = CGRect(x: 0, y: 0, width: 10, height: 10)

        editor.cancelOperation(nil)
        XCTAssertFalse(editor.windowShouldClose(editor))

        XCTAssertEqual(editQuestions.count, 1)
        XCTAssertEqual(closeCount, 0)
    }

    func testCancelKeepsTheEditsAndTheNextCloseAsksAgain() {
        drawAnArrow(in: editor)
        editor.cancelOperation(nil)

        editQuestions[0](.cancel)
        XCTAssertEqual(closeCount, 0)
        XCTAssertTrue(editor.canUndo)

        editor.cancelOperation(nil)
        XCTAssertEqual(editQuestions.count, 2)
    }

    func testDiscardClosesWithoutSaving() {
        drawAnArrow(in: editor)
        editor.cancelOperation(nil)

        editQuestions[0](.discard)

        XCTAssertEqual(closeCount, 1)
        XCTAssertTrue(store.annotatedCalls.isEmpty)
    }

    func testSaveSavesAndClosesLikeDone() {
        drawAnArrow(in: editor)
        editor.cancelOperation(nil)

        editQuestions[0](.save)

        XCTAssertEqual(store.annotatedCalls.map(\.url), [fileURL])
        XCTAssertEqual(closeCount, 1)
        XCTAssertEqual(savedConfirmationFrames.count, 1)
    }

    func testQuitAsksOneTimeForAllEditorsWithEdits() {
        let second = EditorWindow(image: bitmapImage(side: 20), fileURL: fileURL, store: store, screens: screens,
                                  liveText: FakeEditorLiveText(), activation: .fake())
        defer { second.close() }
        var askedCounts: [Int] = []

        XCTAssertTrue(EditorWindow.mayQuit(with: [editor, second], ask: { askedCounts.append($0); return .cancel }))
        XCTAssertEqual(askedCounts, [])

        drawAnArrow(in: editor)
        XCTAssertFalse(EditorWindow.mayQuit(with: [editor, second], ask: { askedCounts.append($0); return .cancel }))
        XCTAssertTrue(editor.isVisible)
        XCTAssertFalse(second.isVisible)

        drawAnArrow(in: second)
        XCTAssertTrue(EditorWindow.mayQuit(with: [editor, second], ask: { askedCounts.append($0); return .discard }))
        XCTAssertTrue(store.annotatedCalls.isEmpty)

        XCTAssertTrue(EditorWindow.mayQuit(with: [editor, second], ask: { askedCounts.append($0); return .save }))
        XCTAssertEqual(store.annotatedCalls.count, 2)
        XCTAssertEqual(askedCounts, [1, 2, 2])
    }

    func testQuitStopsWhenAnEditCannotBeSaved() {
        drawAnArrow(in: editor)
        store.annotatedSaveError = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "The disk is full."])

        XCTAssertFalse(EditorWindow.mayQuit(with: [editor], ask: { _ in .save }))
        XCTAssertEqual(shownSaveFailures, ["The disk is full."])
        XCTAssertEqual(closeCount, 0)
    }

    func testWindowSizeIsCappedByInjectedScreenVisibleFrame() {
        // 80% cap of a 1000x800 visible frame is 800x640. A square 1000x1000
        // image caps first to w=800, then height wins: h=640, w=640 —
        // content is 640 wide, 640 + 44 toolbar tall.
        let capped = EditorWindow(image: NSImage(size: NSSize(width: 1000, height: 1000)),
                                  fileURL: fileURL, store: store, screens: screens, liveText: FakeEditorLiveText(),
                                  activation: .fake())
        defer { capped.close() }

        XCTAssertEqual(capped.contentView?.frame.size, NSSize(width: 640, height: 684))
    }

    func testNarrowImageStillGetsTheMinimumToolbarWidth() {
        let narrow = EditorWindow(image: NSImage(size: NSSize(width: 100, height: 100)),
                                  fileURL: fileURL, store: store, screens: screens, liveText: FakeEditorLiveText(),
                                  activation: .fake())
        defer { narrow.close() }

        XCTAssertEqual(narrow.contentView?.frame.size, NSSize(width: EditorWindow.minimumContentWidth, height: 144))
    }

    func testDoneSavesTheCroppedImage() {
        // 200x100 px shown at 200x100 pt (well under the cap), so view points
        // equal pixels: a 100x50 pt box must save a 100x50 px image.
        let cg = MockScreenCapture.makeImage(width: 200, height: 100)
        let image = NSImage(cgImage: cg, size: NSSize(width: 200, height: 100))
        let cropping = EditorWindow(image: image, fileURL: fileURL, store: store, screens: screens, liveText: FakeEditorLiveText(),
                                    activation: .fake(),
                                    showSavedConfirmation: { _, _ in })
        defer { cropping.close() }

        cropping.cropRect = CGRect(x: 0, y: 0, width: 100, height: 50)
        cropping.doneTapped()

        let saved = store.annotatedCalls[0].image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        XCTAssertEqual(saved?.width, 100)
        XCTAssertEqual(saved?.height, 50)
    }

    func testUndoMenuActionRemovesAnnotationsAndUpdatesValidation() {
        let undoItem = NSMenuItem(title: "Undo", action: #selector(EditorWindow.undo(_:)), keyEquivalent: "z")
        XCTAssertFalse(editor.validateMenuItem(undoItem))

        editor.activeTool = .arrow
        editor.selectedColor = .blue
        editor.drawingView.beginDrag(at: CGPoint(x: 2, y: 2))
        editor.drawingView.drag(to: CGPoint(x: 18, y: 18))
        editor.drawingView.endDrag()

        XCTAssertTrue(editor.validateMenuItem(undoItem))
        XCTAssertEqual(editor.drawingView.annotations.count, 1)

        editor.undo(nil)

        XCTAssertFalse(editor.validateMenuItem(undoItem))
        XCTAssertTrue(editor.drawingView.annotations.isEmpty)
    }

    func testDoneBakesSelectedToolColorIntoSavedImage() throws {
        let context = CGContext(data: nil, width: 100, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 100, height: 80))
        let image = NSImage(cgImage: context.makeImage()!, size: NSSize(width: 100, height: 80))

        let annotating = EditorWindow(image: image, fileURL: fileURL, store: store, screens: screens, liveText: FakeEditorLiveText(),
                                      activation: .fake(),
                                      showSavedConfirmation: { _, _ in })
        defer { annotating.close() }

        annotating.activeTool = .rectangle
        annotating.selectedColor = .blue
        annotating.drawingView.beginDrag(at: CGPoint(x: 10, y: 10))
        annotating.drawingView.drag(to: CGPoint(x: 50, y: 50))
        annotating.drawingView.endDrag()
        annotating.doneTapped()

        let saved = try XCTUnwrap(store.annotatedCalls[0].image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let rep = NSBitmapImageRep(cgImage: saved)
        // Top edge of rectangle: view (30, 50) -> top-down pixel (30, 30)
        let pixel = try XCTUnwrap(rep.colorAt(x: 30, y: 30)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(pixel.blueComponent, 0.8)
        XCTAssertLessThan(pixel.redComponent, 0.25)
    }

    func testLiveTextAttachesOnOpenAndEnablesOnlyInSelectTextTool() {
        XCTAssertTrue(liveText.attachedContentView === editor.drawingView)
        XCTAssertEqual(liveText.overlayView.frame, editor.drawingView.frame)
        XCTAssertTrue(liveText.overlayView.superview === editor.contentView)
        XCTAssertFalse(liveText.isEnabled)

        editor.activeTool = .text
        XCTAssertTrue(liveText.isEnabled)
        XCTAssertTrue(editor.firstResponder === liveText.overlayView)

        for tool in [EditorTool.draw, .arrow, .rectangle, .blur, .crop] {
            editor.activeTool = .text
            XCTAssertTrue(liveText.isEnabled)

            editor.activeTool = tool
            XCTAssertFalse(liveText.isEnabled, "Live Text must pause while \(tool) is active")
            XCTAssertFalse(editor.firstResponder === liveText.overlayView)
        }
    }

    func testClosingEditorStopsLiveText() {
        editor.activeTool = .text
        XCTAssertEqual(liveText.stopCount, 0)

        editor.close()

        XCTAssertEqual(liveText.stopCount, 1)
        XCTAssertFalse(liveText.isEnabled)
    }

    func testUnsupportedLiveTextStaysDisabledWhenTextToolIsSelected() {
        let unsupported = FakeEditorLiveText(isSupported: false)
        let window = EditorWindow(image: NSImage(size: NSSize(width: 100, height: 100)),
                                  fileURL: fileURL, store: store, screens: screens, liveText: unsupported,
                                  activation: .fake())
        defer { window.close() }

        window.activeTool = .text

        XCTAssertEqual(window.activeTool, .draw)
        XCTAssertFalse(unsupported.isEnabled)
        XCTAssertFalse(window.firstResponder === unsupported.overlayView)
    }

    func testAttachToMeetingButtonVisibilityAndLayoutFollowState() {
        XCTAssertTrue(editor.attachButton.isHidden)
        XCTAssertEqual(editor.contentView?.frame.width, EditorWindow.minimumContentWidth)

        editor.canAttachToMeeting = true
        XCTAssertFalse(editor.attachButton.isHidden)
        XCTAssertGreaterThanOrEqual(editor.contentView?.frame.width ?? 0, EditorWindow.minimumContentWidthWithAttach)
        XCTAssertGreaterThan(editor.attachButton.frame.minX, EditorWindow.deleteMaxX, "Attach to Meeting must stay clear of Delete")

        editor.canAttachToMeeting = false
        XCTAssertTrue(editor.attachButton.isHidden)
        XCTAssertEqual(editor.contentView?.frame.width, EditorWindow.minimumContentWidth)
    }

    func testAttachToMeetingGivesTheFrameOfThePictureOrOfItsCropBox() throws {
        var frames: [CGRect] = []
        let window = EditorWindow(image: bitmapImage(side: 20), fileURL: fileURL, store: store, screens: screens,
                                  liveText: FakeEditorLiveText(), activation: .fake(), canAttachToMeeting: true,
                                  onAttachToMeeting: { _, frame in frames.append(frame); return false })
        defer { window.close() }

        window.attachToMeetingTapped()
        let whole = try XCTUnwrap(frames.first)
        XCTAssertEqual(whole.size, CGSize(width: 20, height: 20))
        XCTAssertTrue(window.frame.contains(whole))

        window.cropRect = CGRect(x: 4, y: 6, width: 10, height: 8)
        window.attachToMeetingTapped()
        XCTAssertEqual(frames.last, CGRect(x: whole.minX + 4, y: whole.minY + 6, width: 10, height: 8))
    }

    func testAttachToMeetingSavesEditedCompositeToStoredFileBeforeAttaching() throws {
        let context = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        let image = NSImage(cgImage: context.makeImage()!, size: NSSize(width: 200, height: 100))

        var attached: NSImage?
        var savedCountAtAttach = 0
        var closed = 0
        let window = EditorWindow(image: image, fileURL: fileURL, store: store, screens: screens,
                                  liveText: FakeEditorLiveText(), activation: .fake(), canAttachToMeeting: true,
                                  onAttachToMeeting: { [unowned self] img, _ in
                                      savedCountAtAttach = self.store.annotatedCalls.count
                                      attached = img
                                      return true
                                  })
        window.onClose = { closed += 1 }
        defer { window.close() }

        window.activeTool = .rectangle
        window.selectedColor = .blue
        window.drawingView.beginDrag(at: CGPoint(x: 10, y: 10))
        window.drawingView.drag(to: CGPoint(x: 50, y: 50))
        window.drawingView.endDrag()
        window.cropRect = CGRect(x: 0, y: 0, width: 100, height: 60)

        window.attachToMeetingTapped()

        let cg = try XCTUnwrap(attached?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(cg.width, 100)
        XCTAssertEqual(cg.height, 60)
        let rep = NSBitmapImageRep(cgImage: cg)
        // Top edge of rectangle at view y=50 inside bottom 60pt crop -> top-down pixel (30, 10)
        let pixel = try XCTUnwrap(rep.colorAt(x: 30, y: 10)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(pixel.blueComponent, 0.8)
        XCTAssertLessThan(pixel.redComponent, 0.25)
        XCTAssertEqual(savedCountAtAttach, 1)
        XCTAssertEqual(store.annotatedCalls.count, 1)
        XCTAssertEqual(store.annotatedCalls[0].url, fileURL)
        let savedCG = try XCTUnwrap(store.annotatedCalls[0].image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(savedCG.width, 100)
        XCTAssertEqual(savedCG.height, 60)
        XCTAssertEqual(closed, 1)
    }

    func testAttachToMeetingWithoutEditsDoesNotRewriteStoredFile() {
        var attachedCount = 0
        var closed = 0
        let window = EditorWindow(
            image: bitmapImage(side: 100),
            fileURL: fileURL,
            store: store,
            screens: screens,
            liveText: FakeEditorLiveText(),
            activation: .fake(),
            canAttachToMeeting: true,
            onAttachToMeeting: { _, _ in attachedCount += 1; return true }
        )
        window.onClose = { closed += 1 }
        defer { window.close() }

        window.attachToMeetingTapped()

        XCTAssertEqual(attachedCount, 1)
        XCTAssertTrue(store.annotatedCalls.isEmpty)
        XCTAssertEqual(closed, 1)
    }

    func testAttachToMeetingSaveFailureKeepsEditorOpenWithoutAttaching() {
        store.annotatedSaveError = NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: "Read-only volume."])
        var shownSaveErrors: [String] = []
        var attachCalled = false
        var closed = 0
        let cg = MockScreenCapture.makeImage(width: 80, height: 80)
        let window = EditorWindow(
            image: NSImage(cgImage: cg, size: NSSize(width: 80, height: 80)),
            fileURL: fileURL,
            store: store,
            screens: screens,
            liveText: FakeEditorLiveText(),
            activation: .fake(),
            canAttachToMeeting: true,
            onAttachToMeeting: { _, _ in attachCalled = true; return true },
            showSaveFailure: { _, error in shownSaveErrors.append(error.localizedDescription) }
        )
        window.onClose = { closed += 1 }
        defer { window.close() }

        window.cropRect = CGRect(x: 0, y: 0, width: 40, height: 40)
        window.attachToMeetingTapped()

        XCTAssertEqual(shownSaveErrors, ["Read-only volume."])
        XCTAssertFalse(attachCalled)
        XCTAssertEqual(closed, 0)
    }

    func testAttachToMeetingFailureKeepsEditorOpenAndShowsReason() {
        var shownFailures: [String] = []
        var closed = 0
        let window = EditorWindow(
            image: bitmapImage(side: 100),
            fileURL: fileURL,
            store: store,
            screens: screens,
            liveText: FakeEditorLiveText(),
            activation: .fake(),
            canAttachToMeeting: true,
            onAttachToMeeting: { _, _ in throw MeetingStepError("Disk full") },
            showAttachFailure: { _, error in shownFailures.append(error.localizedDescription) }
        )
        window.onClose = { closed += 1 }
        defer { window.close() }

        window.attachToMeetingTapped()

        XCTAssertEqual(shownFailures, ["Disk full"])
        XCTAssertEqual(closed, 0)
    }

    func testFloatingPanelsStayVisibleWhenAppDeactivates() {
        let base = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 80, height: 40))
        defer { base.close() }
        XCTAssertFalse(base.hidesOnDeactivate)

        let thumb = ThumbnailPanel(
            image: NSImage(size: NSSize(width: 80, height: 60)),
            frame: NSRect(x: 0, y: 0, width: 80, height: 60),
            imageSize: NSSize(width: 80, height: 60)
        )
        defer { thumb.close() }
        XCTAssertFalse(thumb.hidesOnDeactivate)
    }

    func testPresentOpensOrdinaryWindowActivationAndCloseRestoresAccessoryOnce() {
        var policies: [NSApplication.ActivationPolicy] = []
        var activations = 0
        let activation = OrdinaryWindowActivation.fake(
            setPolicy: { policies.append($0) },
            activateApp: { activations += 1 }
        )
        var closes = 0
        let trackedLiveText = FakeEditorLiveText()
        let window = EditorWindow(
            image: NSImage(size: NSSize(width: 100, height: 100)),
            fileURL: fileURL,
            store: store,
            screens: screens,
            liveText: trackedLiveText,
            activation: activation
        )
        window.onClose = { closes += 1 }
        XCTAssertFalse((window as AnyObject) is NSPanel)

        window.present(from: nil, reducedMotion: true)
        XCTAssertEqual(policies, [.regular])
        XCTAssertEqual(activations, 1)

        window.close()
        window.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        window.close()

        XCTAssertEqual(policies, [.regular, .accessory])
        XCTAssertEqual(closes, 1)
        XCTAssertEqual(trackedLiveText.stopCount, 1)
    }

    func testPresentPositionsWindowOnScreenContainingSourceThumbnail() {
        let primary = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 25, width: 1440, height: 875)
        )
        let secondary = ScreenGeometry(
            frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 1440, y: 25, width: 1920, height: 1055)
        )
        let dualScreens = FakeScreens(all: [primary, secondary], mainIndex: 0)
        let window = EditorWindow(
            image: NSImage(size: NSSize(width: 200, height: 150)),
            fileURL: fileURL,
            store: store,
            screens: dualScreens,
            liveText: FakeEditorLiveText(),
            activation: .fake()
        )
        defer { window.close() }

        let secondaryThumb = NSRect(x: 3144, y: 41, width: 200, height: 120)
        window.present(from: secondaryThumb, reducedMotion: true)

        XCTAssertEqual(window.frame.origin, EditorWindow.centeredOrigin(for: window.frame.size, in: secondary.visibleFrame))
        XCTAssertTrue(secondary.visibleFrame.contains(window.frame))
    }

    #if DEBUG
    /// Writes one PNG per editor state, in light and dark, when MYSLI_EDITOR_SNAPSHOTS names a folder:
    ///
    ///     TEST_RUNNER_MYSLI_EDITOR_SNAPSHOTS="$HOME/editor-snapshots" xcodebuild -project Mysli.xcodeproj \
    ///         -scheme Mysli test -only-testing:MysliTests/EditorWindowTests/testWritesAPictureOfEachEditorState
    func testWritesAPictureOfEachEditorState() throws {
        let folder = try pictureFolder("MYSLI_EDITOR_SNAPSHOTS",
                                       skipMessage: "Set MYSLI_EDITOR_SNAPSHOTS to a folder to write pictures of the screenshot editor.")
        func snap(_ window: NSWindow, _ name: String) throws {
            try writePictures(of: try XCTUnwrap(window.contentView), named: name, in: folder)
        }

        let sample = CapturePreview.sampleImage()
        let annotated = EditorWindow(image: sample, fileURL: fileURL, store: store, screens: screens, liveText: FakeEditorLiveText())
        defer { annotated.close() }
        annotated.addPreviewStroke(NSBezierPath(ovalIn: NSRect(x: 305, y: 79, width: 149, height: 82)))
        annotated.addPreviewAnnotation(.arrow(from: CGPoint(x: 240, y: 200), to: CGPoint(x: 310, y: 155), color: .blue))
        annotated.addPreviewAnnotation(.rectangle(CGRect(x: 154, y: 76, width: 144, height: 88), color: .yellow))
        annotated.addPreviewAnnotation(.blur(CGRect(x: 62, y: 155, width: 74, height: 85)))
        try snap(annotated, "01-annotated")

        annotated.activeTool = .crop
        annotated.cropRect = CGRect(x: 88, y: 56, width: 340, height: 184)
        try snap(annotated, "02-crop")
        annotated.cropRect = CGRect(x: 88, y: 0, width: 340, height: 184)
        try snap(annotated, "02b-crop-at-bottom")

        let small = NSImage(size: NSSize(width: 260, height: 160), flipped: false) { rect in
            sample.draw(in: rect)
            return true
        }
        let narrow = EditorWindow(image: small, fileURL: fileURL, store: store, screens: screens, liveText: FakeEditorLiveText())
        defer { narrow.close() }
        try snap(narrow, "03-narrow-image")
    }
    #endif
}

@MainActor
private final class FakeEditorLiveText: EditorLiveText {
    let isSupported: Bool
    let overlayView: NSView = {
        let view = FirstResponderView()
        view.isHidden = true
        return view
    }()

    private(set) var attachedContentView: NSView?
    private(set) var isEnabled = false
    private(set) var stopCount = 0

    init(isSupported: Bool = true) {
        self.isSupported = isSupported
    }

    func attach(to contentView: NSView, image: NSImage) {
        attachedContentView = contentView
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        overlayView.isHidden = !enabled
    }

    func stop() {
        stopCount += 1
        isEnabled = false
        overlayView.isHidden = true
    }
}

private final class FirstResponderView: NSView {
    override var acceptsFirstResponder: Bool { true }
}
