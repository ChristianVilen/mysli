import Cocoa

/// Result of one selection session: what the user picked, and the screen
/// the capture belongs on.
enum SelectionResult: Equatable {
    case rect(CGRect, on: ScreenGeometry)
    case window(CGWindowID, on: ScreenGeometry)
    case cancelled
}

/// Event emitted by the overlay layer while a session is active.
/// `screen` is the screen whose overlay emitted the event.
enum OverlayEvent {
    case rectSelected(CGRect, screen: ScreenGeometry)
    case windowSelected(WindowInfo, screen: ScreenGeometry)
    case cancelled
}

/// Internal seam: how a session puts selection overlays on screen.
/// The production adapter drives real OverlayWindows; tests drive a fake.
@MainActor
protocol OverlayPresenting {
    /// Returns false when no overlay could be made, for example because every
    /// screen in `layout` is gone. The caller must then end the session itself.
    func present(on layout: [ScreenGeometry], keyScreen: ScreenGeometry?, backdrops: [CGImage?], handler: @escaping (OverlayEvent) -> Void) -> Bool
    func dismissAll()
}

/// Owns the overlay + selection lifecycle: one overlay per screen, key-window
/// election on the cursor screen, mode toggling inside the views, teardown.
/// `run` resumes only after the overlays are gone.
@MainActor
final class SelectionSession {
    private let presenter: OverlayPresenting
    private var continuation: CheckedContinuation<SelectionResult, Never>?
    private var isActive = false

    init(presenter: OverlayPresenting = OverlayPresenter(windowListProvider: CGWindowListProvider())) {
        self.presenter = presenter
    }

    func run(on layout: [ScreenGeometry], mouseLocation: CGPoint, backdrops: [CGImage?] = []) async -> SelectionResult {
        guard !isActive, !layout.isEmpty else { return .cancelled }
        isActive = true
        defer { isActive = false }

        let keyScreen = ScreenGeometry.under(mouseLocation, in: layout)

        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            let made = presenter.present(on: layout, keyScreen: keyScreen, backdrops: backdrops) { [weak self] event in
                self?.handle(event, layout: layout)
            }
            if !made {
                // Same result as Esc.
                handle(.cancelled, layout: layout)
            }
        }
    }

    private func handle(_ event: OverlayEvent, layout: [ScreenGeometry]) {
        // Overlays can emit more than one event (e.g. Esc from a second
        // screen while the first is resolving); only the first one counts.
        guard let continuation else { return }
        self.continuation = nil
        presenter.dismissAll()
        continuation.resume(returning: result(for: event, layout: layout))
    }

    private func result(for event: OverlayEvent, layout: [ScreenGeometry]) -> SelectionResult {
        switch event {
        case .rectSelected(let rect, let screen):
            return .rect(rect, on: screen)
        case .windowSelected(let info, let overlayScreen):
            let owner = ScreenCoordinates.bestScreenIndex(for: info.frame, screenFrames: layout.map(\.frame))
                .map { layout[$0] }
            return .window(info.windowID, on: owner ?? overlayScreen)
        case .cancelled:
            return .cancelled
        }
    }
}

/// Production adapter for `OverlayPresenting`. Matches each layout entry back
/// to its live `NSScreen` by frame, skips screens that vanished since the
/// snapshot, activates the app, and manages the cursor stack.
@MainActor
final class OverlayPresenter: OverlayPresenting {
    private let windowListProvider: WindowListProvider
    private let makeOverlay: @MainActor (ScreenGeometry, CGImage?) -> OverlayWindow?
    private let activateApp: @MainActor () -> Void
    private let captureFrontmostAppRestore: @MainActor () -> (() -> Void)?
    private let orderFrontOverlay: @MainActor (OverlayWindow) -> Void
    private let makeKeyOverlay: @MainActor (OverlayWindow) -> Void
    private let closeOverlay: @MainActor (OverlayWindow) -> Void
    private var restoreFrontmostApp: (() -> Void)?
    private var isCursorPushed = false
    private(set) var overlayWindows: [OverlayWindow] = []

    init(windowListProvider: WindowListProvider,
         makeOverlay: @escaping @MainActor (ScreenGeometry, CGImage?) -> OverlayWindow? = OverlayPresenter.makeSystemOverlay,
         activateApp: @escaping @MainActor () -> Void = { NSApp.activate(ignoringOtherApps: true) },
         captureFrontmostAppRestore: @escaping @MainActor () -> (() -> Void)? = OverlayPresenter.captureSystemFrontmostAppRestore,
         orderFrontOverlay: @escaping @MainActor (OverlayWindow) -> Void = { $0.orderFront(nil) },
         makeKeyOverlay: @escaping @MainActor (OverlayWindow) -> Void = OverlayPresenter.makeSystemKeyOverlay,
         closeOverlay: @escaping @MainActor (OverlayWindow) -> Void = { $0.close() }) {
        self.windowListProvider = windowListProvider
        self.makeOverlay = makeOverlay
        self.activateApp = activateApp
        self.captureFrontmostAppRestore = captureFrontmostAppRestore
        self.orderFrontOverlay = orderFrontOverlay
        self.makeKeyOverlay = makeKeyOverlay
        self.closeOverlay = closeOverlay
    }

    private static func captureSystemFrontmostAppRestore() -> (() -> Void)? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        return { _ = app.activate() }
    }

    private static func makeSystemOverlay(for geometry: ScreenGeometry, backdrop: CGImage?) -> OverlayWindow? {
        guard let screen = NSScreen.screens.first(where: { $0.frame == geometry.frame }) else { return nil }
        return OverlayWindow(screen: screen, backdrop: backdrop)
    }

    private static func makeSystemKeyOverlay(_ overlay: OverlayWindow) {
        overlay.makeKeyAndOrderFront(nil)
        overlay.makeFirstResponder(overlay.selectionView)
    }

    func present(on layout: [ScreenGeometry], keyScreen: ScreenGeometry?, backdrops: [CGImage?], handler: @escaping (OverlayEvent) -> Void) -> Bool {
        var keyOverlay: OverlayWindow?

        for (index, geometry) in layout.enumerated() {
            let backdrop = backdrops.indices.contains(index) ? backdrops[index] : nil
            guard let overlay = makeOverlay(geometry, backdrop) else { continue }
            overlay.selectionView.windowListProvider = windowListProvider
            overlay.selectionView.onSelection = { rect in
                handler(.rectSelected(rect, screen: geometry))
            }
            overlay.selectionView.onWindowSelection = { info in
                handler(.windowSelected(info, screen: geometry))
            }
            overlay.selectionView.onCancel = {
                handler(.cancelled)
            }
            overlayWindows.append(overlay)
            if geometry == keyScreen {
                keyOverlay = overlay
            }
        }

        guard !overlayWindows.isEmpty else { return false }

        // Pushed once per session; dismissAll pops the matching once. The
        // cursor is app-global, so per-overlay pushes would leak stack
        // entries on multi-display layouts.
        NSCursor.crosshair.push()
        isCursorPushed = true

        SelectionView.synchronize(overlayWindows.map(\.selectionView), windowListProvider: windowListProvider)
        restoreFrontmostApp = captureFrontmostAppRestore()

        // Order every overlay onto screen before activating Mysli so background
        // Mysli windows never flash or sit raised over the captured app.
        for overlay in overlayWindows {
            orderFrontOverlay(overlay)
        }
        activateApp()

        if let target = keyOverlay ?? overlayWindows.first {
            makeKeyOverlay(target)
        }
        return true
    }

    func dismissAll() {
        if isCursorPushed {
            isCursorPushed = false
            NSCursor.pop()
        }
        // Restore the previously active app while the screen-saver overlay still
        // covers the screen, so background Mysli windows never flash over it.
        let restore = restoreFrontmostApp
        restoreFrontmostApp = nil
        restore?()
        for overlay in overlayWindows {
            overlay.selectionView.backdrop = nil
            closeOverlay(overlay)
        }
        overlayWindows.removeAll()
    }
}
