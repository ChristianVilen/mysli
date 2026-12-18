import Cocoa
import ScreenCaptureKit
import UniformTypeIdentifiers

// MARK: - Protocols

struct CapturedImage {
    let cgImage: CGImage
    let pointScale: CGFloat

    init(cgImage: CGImage, pointScale: CGFloat = 1) {
        self.cgImage = cgImage
        self.pointScale = pointScale
    }
}

protocol ScreenCapturing {
    func captureScreen(rect: CGRect, excludingWindowIDs: Set<CGWindowID>) async -> CGImage?
    func captureWindow(windowID: CGWindowID) async -> CGImage?
    func captureScreenImage(rect: CGRect, excludingWindowIDs: Set<CGWindowID>) async -> CapturedImage?
    func captureWindowImage(windowID: CGWindowID) async -> CapturedImage?
}

extension ScreenCapturing {
    func captureScreenImage(rect: CGRect, excludingWindowIDs: Set<CGWindowID>) async -> CapturedImage? {
        await captureScreen(rect: rect, excludingWindowIDs: excludingWindowIDs).map { CapturedImage(cgImage: $0) }
    }

    func captureWindowImage(windowID: CGWindowID) async -> CapturedImage? {
        await captureWindow(windowID: windowID).map { CapturedImage(cgImage: $0) }
    }
}

class SystemScreenCapture: ScreenCapturing {
    /// Converts a global CG capture rect into display-local points, clamped to
    /// the display's bounds so ScreenCaptureKit never rejects an edge overhang.
    static func clampedSourceRect(for rect: CGRect, in displayFrame: CGRect) -> CGRect? {
        let local = CGRect(
            x: rect.origin.x - displayFrame.origin.x,
            y: rect.origin.y - displayFrame.origin.y,
            width: rect.width,
            height: rect.height
        )
        let displayBounds = CGRect(origin: .zero, size: displayFrame.size)
        let clamped = local.intersection(displayBounds)
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else { return nil }
        return clamped
    }

    static func pixelDimension(points: CGFloat, scale: CGFloat) -> Int {
        max(1, Int((points * scale).rounded()))
    }

    /// `rect` is in CG global coordinates (top-left origin), same contract as
    /// the old CGWindowListCreateImage-based implementation.
    func captureScreen(rect: CGRect, excludingWindowIDs: Set<CGWindowID>) async -> CGImage? {
        await captureScreenImage(rect: rect, excludingWindowIDs: excludingWindowIDs)?.cgImage
    }

    func captureScreenImage(rect: CGRect, excludingWindowIDs: Set<CGWindowID>) async -> CapturedImage? {
        guard let content = await shareableContent() else { return nil }
        let bestOverlapDisplay = ScreenCoordinates.bestScreenIndex(
            for: rect,
            screenFrames: content.displays.map(\.frame)
        ).map { content.displays[$0] }
        guard let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) })
                ?? bestOverlapDisplay
                ?? content.displays.first else {
            Log.capture.error("No display found for capture rect")
            return nil
        }

        guard let sourceRect = Self.clampedSourceRect(for: rect, in: display.frame) else {
            Log.capture.error("Capture rect is outside display bounds")
            return nil
        }
        let excludedWindows = content.windows.filter { excludingWindowIDs.contains($0.windowID) }
        return await capture(filter: SCContentFilter(display: display, excludingWindows: excludedWindows),
                             sourceRect: sourceRect,
                             pointSize: sourceRect.size,
                             label: "Screen capture")
    }

    func captureWindow(windowID: CGWindowID) async -> CGImage? {
        await captureWindowImage(windowID: windowID)?.cgImage
    }

    func captureWindowImage(windowID: CGWindowID) async -> CapturedImage? {
        guard let content = await shareableContent() else { return nil }
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
            Log.capture.error("Window \(windowID) not found for capture")
            return nil
        }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        return await capture(filter: filter,
                             sourceRect: nil,
                             pointSize: filter.contentRect.size,
                             label: "Window capture")
    }

    private func shareableContent() async -> SCShareableContent? {
        do {
            return try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            Log.capture.error("Shareable content lookup failed (code \((error as NSError).code)): \(error.localizedDescription)")
            return nil
        }
    }

    /// Shared capture policy: cursor-free, best resolution, pixel size derived
    /// from the filter's point-to-pixel scale.
    private func capture(filter: SCContentFilter, sourceRect: CGRect?, pointSize: CGSize, label: String) async -> CapturedImage? {
        let scale = max(1, CGFloat(filter.pointPixelScale))
        let config = SCStreamConfiguration()
        if let sourceRect {
            config.sourceRect = sourceRect
        }
        config.width = Self.pixelDimension(points: pointSize.width, scale: scale)
        config.height = Self.pixelDimension(points: pointSize.height, scale: scale)
        config.showsCursor = false
        config.captureResolution = .best

        do {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            return CapturedImage(cgImage: image, pointScale: scale)
        } catch {
            Log.capture.error("\(label, privacy: .public) failed (code \((error as NSError).code)): \(error.localizedDescription)")
            return nil
        }
    }
}

// MARK: - CaptureResult

struct CaptureResult {
    let image: NSImage
    let fileURL: URL
}

// MARK: - CaptureManager

class CaptureManager {
    let screenCapture: ScreenCapturing
    let store: ImageStoring

    init(screenCapture: ScreenCapturing = SystemScreenCapture(),
         store: ImageStoring = ImageStore()) {
        self.screenCapture = screenCapture
        self.store = store
    }

    func captureFullScreen(screenFrame: CGRect, primaryHeight: CGFloat, excludingWindowIDs: Set<CGWindowID>) async throws -> CaptureResult? {
        let cgRect = ScreenCoordinates.flipVertical(screenFrame, primaryScreenHeight: primaryHeight)

        guard let captured = await screenCapture.captureScreenImage(rect: cgRect, excludingWindowIDs: excludingWindowIDs) else {
            Log.capture.error("Full screen capture returned nil")
            return nil
        }

        return try store.store(cgImage: captured.cgImage, pointScale: captured.pointScale)
    }

    func captureWindow(windowID: CGWindowID) async throws -> CaptureResult? {
        guard let captured = await screenCapture.captureWindowImage(windowID: windowID) else {
            Log.capture.error("Window capture returned nil")
            return nil
        }
        return try store.store(cgImage: captured.cgImage, pointScale: captured.pointScale)
    }

    func capture(rect: CGRect, screenFrame: CGRect, primaryHeight: CGFloat, excludingWindowIDs: Set<CGWindowID>) async throws -> CaptureResult? {
        let cgRect = ScreenCoordinates.cgRect(forSelection: rect, inScreenFrame: screenFrame, primaryHeight: primaryHeight)

        guard let captured = await screenCapture.captureScreenImage(rect: cgRect, excludingWindowIDs: excludingWindowIDs) else {
            Log.capture.error("Screen capture returned nil")
            return nil
        }

        return try store.store(cgImage: captured.cgImage, pointScale: captured.pointScale)
    }
}
