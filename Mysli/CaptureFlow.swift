import Cocoa

// Test seams for CaptureFlow's collaborators; the concrete classes
// already match the signatures, so conformances are empty.

@MainActor
protocol SelectionRunning {
    func run(on layout: [ScreenGeometry], mouseLocation: CGPoint, backdrops: [CGImage?]) async -> SelectionResult
}

/// `capture*` methods return nil when the capture itself fails, and throw when
/// the screenshot could not be saved. `freeze` never saves and returns nil per
/// screen on failure.
protocol CaptureProviding {
    func freeze(screenFrames: [CGRect], primaryHeight: CGFloat, excludingWindowIDs: Set<CGWindowID>) async -> [CapturedImage?]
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
        self.endMenuTracking = endMenuTracking
        self.extraExcludedWindowIDs = extraExcludedWindowIDs
        self.settleDelay = settleDelay
        self.sleep = sleep
        self.reclaimMemory = reclaimMemory
    }

    func start(_ mode: Mode, layout: [ScreenGeometry], mouseLocation: CGPoint,
               onCaptured: ((CaptureResult) -> Void)? = nil) async {
        guard let primaryHeight = layout.first?.frame.height else { return }

        switch mode {
        case .interactive:
            guard !isInteractiveInFlight else { return }
            isInteractiveInFlight = true
            var frozen: [CapturedImage?] = []
            let selectionResult: SelectionResult
            do {
                defer { isInteractiveInFlight = false }
                frozen = await capture.freeze(
                    screenFrames: layout.map(\.frame),
                    primaryHeight: primaryHeight,
                    excludingWindowIDs: excludedWindowIDs()
                )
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
                            excludingWindowIDs: self.excludedWindowIDs()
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
            guard !isInteractiveInFlight else { return }
            guard let screen = ScreenGeometry.under(mouseLocation, in: layout) ?? layout.first else { return }
            guard let result = await savedCapture({
                try await self.capture.captureFullScreen(
                    screenFrame: screen.frame,
                    primaryHeight: primaryHeight,
                    excludingWindowIDs: self.excludedWindowIDs()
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

    private func excludedWindowIDs() -> Set<CGWindowID> {
        thumbnails.activeWindowIDs.union(extraExcludedWindowIDs())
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

    /// Nil when the capture failed or the screenshot could not be saved.
    /// Only a failed save gets an alert. A screenshot that is not saved has
    /// no file, so it gets no thumbnail.
    private func savedCapture(_ produce: () async throws -> CaptureResult?) async -> CaptureResult? {
        do {
            return try await produce()
        } catch {
            Log.capture.error("Screenshot not saved (code \((error as NSError).code)): \(error.localizedDescription)")
            alertSaveFailure(error)
            return nil
        }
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

    /// Shows an app-modal alert while blocking new screenshot capture overlays from
    /// covering the modal session.
    static func runModalAlert(_ alert: NSAlert) {
        NSApp.activate()
        isShowingSaveFailureAlert = true
        defer { isShowingSaveFailureAlert = false }
        alert.runModal()
    }
}
