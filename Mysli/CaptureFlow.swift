import Cocoa

// Test seams for CaptureFlow's collaborators; the concrete classes
// already match the signatures, so conformances are empty.

@MainActor
protocol SelectionRunning {
    func run(on layout: [ScreenGeometry], mouseLocation: CGPoint, backdrops: [CGImage?]) async -> SelectionResult
}

/// All methods throw `CaptureTimedOut` when macOS never answers. `capture*`
/// methods return nil when the capture itself fails, and throw when the
/// screenshot could not be saved. `freeze` never saves and returns nil per
/// screen on failure.
protocol CaptureProviding {
    func freeze(screenFrames: [CGRect], primaryHeight: CGFloat, excludingWindowIDs: Set<CGWindowID>) async throws -> [CapturedImage?]
    func capture(rect: CGRect, from frozen: CapturedImage, screenFrame: CGRect) async throws -> CaptureResult?
    func capture(rect: CGRect, screenFrame: CGRect, primaryHeight: CGFloat, excludingWindowIDs: Set<CGWindowID>) async throws -> CaptureResult?
    func captureWindow(windowID: CGWindowID) async throws -> CaptureResult?
    func captureFullScreen(screenFrame: CGRect, primaryHeight: CGFloat, excludingWindowIDs: Set<CGWindowID>) async throws -> CaptureResult?
}

@MainActor
protocol ThumbnailPresenting {
    var activeWindowIDs: Set<CGWindowID> { get }
    func add(image: NSImage, result: CaptureResult, screen: ScreenGeometry, duration: TimeInterval)
}

extension SelectionSession: SelectionRunning {}
extension CaptureManager: CaptureProviding {}
extension ThumbnailStackManager: ThumbnailPresenting {}

/// Runs the capture pipeline (interactive freeze/select/crop-or-live, or
/// fullscreen capture + flash) on the screen layout snapshotted at press time;
/// real NSScreens appear only in the adapters.
@MainActor
final class CaptureFlow {
    enum Mode { case interactive, fullScreen }

    private let selection: SelectionRunning
    private let capture: CaptureProviding
    private let thumbnails: ThumbnailPresenting
    private let thumbnailDuration: () -> TimeInterval
    private let flash: (ScreenGeometry) -> Void
    private let alertSaveFailure: @MainActor (Error) -> Void
    private let alertCaptureFailure: @MainActor () -> Void
    private let endMenuTracking: @MainActor () async -> Void
    private let extraExcludedWindowIDs: @MainActor () -> Set<CGWindowID>
    private let settleDelay: TimeInterval
    private let sleep: @MainActor (TimeInterval) async -> Void
    private let reclaimMemory: @MainActor () -> Void
    private var isInteractiveInFlight = false

    init(selection: SelectionRunning,
         capture: CaptureProviding,
         thumbnails: ThumbnailPresenting,
         thumbnailDuration: @escaping () -> TimeInterval,
         flash: @escaping (ScreenGeometry) -> Void = { FlashView.flash(on: $0) },
         alertSaveFailure: @escaping @MainActor (Error) -> Void = CaptureFlow.showSaveFailureAlert,
         alertCaptureFailure: @escaping @MainActor () -> Void = CaptureFlow.showCaptureFailureAlert,
         endMenuTracking: @escaping @MainActor () async -> Void = {},
         extraExcludedWindowIDs: @escaping @MainActor () -> Set<CGWindowID> = { [] },
         settleDelay: TimeInterval = 0.05,
         sleep: @escaping @MainActor (TimeInterval) async -> Void = {
             try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
         },
         reclaimMemory: @escaping @MainActor () -> Void = { MemoryReclaim.schedule() }) {
        self.selection = selection
        self.capture = capture
        self.thumbnails = thumbnails
        self.thumbnailDuration = thumbnailDuration
        self.flash = flash
        self.alertSaveFailure = alertSaveFailure
        self.alertCaptureFailure = alertCaptureFailure
        self.endMenuTracking = endMenuTracking
        self.extraExcludedWindowIDs = extraExcludedWindowIDs
        self.settleDelay = settleDelay
        self.sleep = sleep
        self.reclaimMemory = reclaimMemory
    }

    /// `menuWindowIDs` are the windows of Mysli's own menu, for a capture that a click on a menu row starts.
    func start(_ mode: Mode, layout: [ScreenGeometry], mouseLocation: CGPoint,
               menuWindowIDs: Set<CGWindowID> = [],
               onCaptured: ((CaptureResult) -> Void)? = nil) async {
        guard let primaryHeight = layout.first?.frame.height else {
            Log.capture.info("Capture press ignored: no screen")
            return
        }

        switch mode {
        case .interactive:
            guard !ignoresPressDuringCapture() else { return }
            isInteractiveInFlight = true
            var frozen: [CapturedImage?] = []
            let selectionResult: SelectionResult
            do {
                defer { isInteractiveInFlight = false }
                do {
                    frozen = try await capture.freeze(
                        screenFrames: layout.map(\.frame),
                        primaryHeight: primaryHeight,
                        excludingWindowIDs: excludedWindowIDs(and: menuWindowIDs)
                    )
                } catch {
                    Log.capture.error("Screenshot not started, the still image failed: \(ErrorTag(error))")
                    await endMenuTracking()
                    alertCaptureFailure()
                    return
                }
                // Freeze first so Mysli's own status menu is captured in the still,
                // then unwind menu tracking before overlays appear and activate.
                await endMenuTracking()
                selectionResult = await selection.run(
                    on: layout,
                    mouseLocation: mouseLocation,
                    backdrops: frozen.map { $0?.cgImage }
                )
            }

            let hadFrozen = frozen.contains { $0 != nil }
            switch selectionResult {
            case .rect(let rect, let screen):
                let frozenScreen = layout.firstIndex(of: screen)
                    .flatMap { frozen.indices.contains($0) ? frozen[$0] : nil }
                frozen.removeAll()
                let captured: Bool
                if let frozenScreen {
                    captured = await saveAndShow(screen: screen, onCaptured: onCaptured) {
                        try await self.capture.capture(rect: rect, from: frozenScreen, screenFrame: screen.frame)
                    }
                } else {
                    captured = await settleAndShow(screen: screen, onCaptured: onCaptured) {
                        try await self.capture.capture(
                            rect: rect,
                            screenFrame: screen.frame,
                            primaryHeight: primaryHeight,
                            excludingWindowIDs: self.excludedWindowIDs(and: menuWindowIDs)
                        )
                    }
                }
                if !captured && hadFrozen { reclaimMemory() }
            case .window(let windowID, let screen):
                frozen.removeAll()
                let captured = await settleAndShow(screen: screen, onCaptured: onCaptured) {
                    try await self.capture.captureWindow(windowID: windowID)
                }
                if !captured && hadFrozen { reclaimMemory() }
            case .cancelled:
                frozen.removeAll()
                if hadFrozen { reclaimMemory() }
            }

        case .fullScreen:
            guard !ignoresPressDuringCapture() else { return }
            guard let screen = ScreenGeometry.under(mouseLocation, in: layout) ?? layout.first else { return }
            guard let result = await savedCapture({
                try await self.capture.captureFullScreen(
                    screenFrame: screen.frame,
                    primaryHeight: primaryHeight,
                    excludingWindowIDs: self.excludedWindowIDs(and: menuWindowIDs)
                )
            }) else { return }
            flash(screen)
            if let onCaptured {
                onCaptured(result)
            } else {
                show(result: result, screen: screen)
            }
        }
    }

    private func ignoresPressDuringCapture() -> Bool {
        if isInteractiveInFlight {
            Log.capture.info("Capture press ignored: another capture is open")
        }
        return isInteractiveInFlight
    }

    private func excludedWindowIDs(and menuWindowIDs: Set<CGWindowID>) -> Set<CGWindowID> {
        thumbnails.activeWindowIDs.union(extraExcludedWindowIDs()).union(menuWindowIDs)
    }

    @discardableResult
    private func settleAndShow(screen: ScreenGeometry,
                               onCaptured: ((CaptureResult) -> Void)? = nil,
                               _ produce: () async throws -> CaptureResult?) async -> Bool {
        // The overlay has just closed; give it a moment to disappear before capturing
        if settleDelay > 0 {
            await sleep(settleDelay)
        }
        return await saveAndShow(screen: screen, onCaptured: onCaptured, produce)
    }

    @discardableResult
    private func saveAndShow(screen: ScreenGeometry,
                             onCaptured: ((CaptureResult) -> Void)? = nil,
                             _ produce: () async throws -> CaptureResult?) async -> Bool {
        guard let result = await savedCapture(produce) else { return false }
        if let onCaptured {
            onCaptured(result)
        } else {
            show(result: result, screen: screen)
        }
        return true
    }

    /// Nil when the capture failed or the screenshot could not be saved. Each
    /// has its own alert. A screenshot that is not saved has no file, so it
    /// gets no thumbnail.
    private func savedCapture(_ produce: () async throws -> CaptureResult?) async -> CaptureResult? {
        do {
            if let result = try await produce() { return result }
            await endMenuTracking()
            alertCaptureFailure()
        } catch is CaptureTimedOut {
            await endMenuTracking()
            alertCaptureFailure()
        } catch {
            Log.capture.error("Screenshot not saved: \(ErrorTag(error))")
            await endMenuTracking()
            alertSaveFailure(error)
        }
        return nil
    }

    private func show(result: CaptureResult, screen: ScreenGeometry) {
        thumbnails.add(image: result.image, result: result, screen: screen, duration: thumbnailDuration())
    }

    /// True while the alert below is open. It is app-modal, and a selection
    /// overlay at screen-saver level would cover it while the modal session
    /// keeps every event from the overlay, so a capture must not start then.
    private(set) static var isShowingSaveFailureAlert = false

    /// `ThumbnailStackManager` shows it for a failed combine too.
    static func showSaveFailureAlert(for error: Error) {
        let alert = NSAlert()
        alert.messageText = "Screenshot Not Saved"
        alert.informativeText = error is NoImageData ? error.localizedDescription
            : "\(error.localizedDescription) The screenshot is on the clipboard."
        alert.addButton(withTitle: "OK")
        runModalAlert(alert)
    }

    static func showCaptureFailureAlert() {
        let alert = NSAlert()
        alert.messageText = "Screenshot Not Taken"
        alert.informativeText = "macOS did not give \(Bundle.main.appName) a picture. The clipboard did not change. Try again."
        alert.addButton(withTitle: "OK")
        runModalAlert(alert)
    }

    /// `ThumbnailStackManager` shows it.
    static func showDeleteFailureAlert(for error: Error) {
        let alert = NSAlert()
        alert.messageText = "Screenshot Not Deleted"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        runModalAlert(alert)
    }

    /// Shows an app-modal alert while blocking new screenshot capture overlays from
    /// covering the modal session.
    static func runModalAlert(_ alert: NSAlert) {
        NSApp.activate()
        isShowingSaveFailureAlert = true
        defer { isShowingSaveFailureAlert = false }
        alert.runModal()
    }
}
