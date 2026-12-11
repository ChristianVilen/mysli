import Cocoa

// Test seams for CaptureFlow's collaborators; the concrete classes
// already match the signatures, so conformances are empty.

@MainActor
protocol SelectionRunning {
    func run(on layout: [ScreenGeometry], mouseLocation: CGPoint) async -> SelectionResult
}

/// Each method returns nil when the capture itself fails, and throws when
/// the screenshot could not be saved.
protocol CaptureProviding {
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

/// Owns the capture pipeline from hotkey to thumbnail: selection (or screen
/// pick for fullscreen), the overlay-settle delay, capture, flash, and
/// handing the result to the thumbnail stack. Works on the screen layout
/// snapshotted at press time; real NSScreens appear only in the adapters.
@MainActor
final class CaptureFlow {
    enum Mode { case interactive, fullScreen }

    private let selection: SelectionRunning
    private let capture: CaptureProviding
    private let thumbnails: ThumbnailPresenting
    private let thumbnailDuration: () -> TimeInterval
    private let flash: (ScreenGeometry) -> Void
    private let alertSaveFailure: @MainActor (Error) -> Void
    private let settleDelay: TimeInterval

    init(selection: SelectionRunning,
         capture: CaptureProviding,
         thumbnails: ThumbnailPresenting,
         thumbnailDuration: @escaping () -> TimeInterval,
         flash: @escaping (ScreenGeometry) -> Void = { FlashView.flash(on: $0) },
         alertSaveFailure: @escaping @MainActor (Error) -> Void = CaptureFlow.showSaveFailureAlert,
         settleDelay: TimeInterval = 0.05) {
        self.selection = selection
        self.capture = capture
        self.thumbnails = thumbnails
        self.thumbnailDuration = thumbnailDuration
        self.flash = flash
        self.alertSaveFailure = alertSaveFailure
        self.settleDelay = settleDelay
    }

    func start(_ mode: Mode, layout: [ScreenGeometry], mouseLocation: CGPoint,
               onCaptured: ((CaptureResult) -> Void)? = nil) async {
        guard let primaryHeight = layout.first?.frame.height else { return }

        switch mode {
        case .interactive:
            switch await selection.run(on: layout, mouseLocation: mouseLocation) {
            case .rect(let rect, let screen):
                await settleAndShow(screen: screen, onCaptured: onCaptured) {
                    try await self.capture.capture(
                        rect: rect,
                        screenFrame: screen.frame,
                        primaryHeight: primaryHeight,
                        excludingWindowIDs: self.thumbnails.activeWindowIDs
                    )
                }
            case .window(let windowID, let screen):
                await settleAndShow(screen: screen, onCaptured: onCaptured) {
                    try await self.capture.captureWindow(windowID: windowID)
                }
            case .cancelled:
                break
            }

        case .fullScreen:
            guard let screen = ScreenGeometry.under(mouseLocation, in: layout) ?? layout.first else { return }
            guard let result = await savedCapture({
                try await self.capture.captureFullScreen(
                    screenFrame: screen.frame,
                    primaryHeight: primaryHeight,
                    excludingWindowIDs: self.thumbnails.activeWindowIDs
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

    private func settleAndShow(screen: ScreenGeometry,
                               onCaptured: ((CaptureResult) -> Void)? = nil,
                               _ produce: () async throws -> CaptureResult?) async {
        // The overlay has just closed; give it a moment to disappear before capturing
        if settleDelay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(settleDelay * 1_000_000_000))
        }
        guard let result = await savedCapture(produce) else { return }
        if let onCaptured {
            onCaptured(result)
        } else {
            show(result: result, screen: screen)
        }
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
