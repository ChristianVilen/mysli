import Cocoa
import os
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
    func captureScreenImages(rects: [CGRect], excludingWindowIDs: Set<CGWindowID>) async -> [CapturedImage?]
    func captureWindowImage(windowID: CGWindowID) async -> CapturedImage?
}

extension ScreenCapturing {
    func captureScreenImage(rect: CGRect, excludingWindowIDs: Set<CGWindowID>) async -> CapturedImage? {
        await captureScreenImages(rects: [rect], excludingWindowIDs: excludingWindowIDs).first ?? nil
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

    /// Each rect is in CG global coordinates (top-left origin).
    func captureScreenImages(rects: [CGRect], excludingWindowIDs: Set<CGWindowID>) async -> [CapturedImage?] {
        guard !rects.isEmpty else { return [] }
        guard let content = await shareableContent() else {
            return Array(repeating: nil, count: rects.count)
        }
        let excludedWindows = content.windows.filter { excludingWindowIDs.contains($0.windowID) }
        if rects.count == 1 {
            return [await captureScreenImage(rect: rects[0], in: content, excludedWindows: excludedWindows)]
        }
        let requests = rects.map { captureRequest(for: $0, in: content, excludedWindows: excludedWindows) }
        return await withTaskGroup(of: (Int, CapturedImage?).self) { group in
            for (index, request) in requests.enumerated() {
                guard let request else { continue }
                group.addTask {
                    let image = await self.capture(
                        filter: request.filter,
                        sourceRect: request.sourceRect,
                        pointSize: request.sourceRect.size,
                        label: "Screen capture"
                    )
                    return (index, image)
                }
            }
            var images = Array<CapturedImage?>(repeating: nil, count: rects.count)
            for await (index, image) in group {
                images[index] = image
            }
            return images
        }
    }

    private func captureScreenImage(rect: CGRect, in content: SCShareableContent, excludedWindows: [SCWindow]) async -> CapturedImage? {
        guard let request = captureRequest(for: rect, in: content, excludedWindows: excludedWindows) else { return nil }
        return await capture(filter: request.filter,
                             sourceRect: request.sourceRect,
                             pointSize: request.sourceRect.size,
                             label: "Screen capture")
    }

    private func captureRequest(
        for rect: CGRect,
        in content: SCShareableContent,
        excludedWindows: [SCWindow]
    ) -> (filter: SCContentFilter, sourceRect: CGRect)? {
        guard let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) })
                ?? ScreenCoordinates.bestScreenIndex(for: rect, screenFrames: content.displays.map(\.frame))
                    .map({ content.displays[$0] })
                ?? content.displays.first else {
            Log.capture.error("No display found for capture rect")
            return nil
        }

        guard let sourceRect = Self.clampedSourceRect(for: rect, in: display.frame) else {
            Log.capture.error("Capture rect is outside display bounds")
            return nil
        }
        return (SCContentFilter(display: display, excludingWindows: excludedWindows), sourceRect)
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
            Log.capture.error("Shareable content lookup failed: \(ErrorTag(error))")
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
            Log.capture.error("\(label, privacy: .public) failed: \(ErrorTag(error))")
            return nil
        }
    }
}

// MARK: - CaptureResult

struct CaptureResult {
    let image: NSImage
    let fileURL: URL
}

/// macOS did not answer a capture request within the time limit.
struct CaptureTimedOut: Error {}

// MARK: - CaptureManager

class CaptureManager {
    let screenCapture: ScreenCapturing
    let store: ImageStoring
    private let waitForTimeLimit: @Sendable () async -> Void

    init(screenCapture: ScreenCapturing = SystemScreenCapture(),
         store: ImageStoring = ImageStore(),
         waitForTimeLimit: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(8)) }) {
        self.screenCapture = screenCapture
        self.store = store
        self.waitForTimeLimit = waitForTimeLimit
    }

    /// Throws `CaptureTimedOut` when the time limit passes first. `request` then
    /// keeps waiting, because ScreenCaptureKit does not stop for a cancellation,
    /// and its late answer is dropped.
    private func answer<T>(to request: @escaping () async -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let waiting = OSAllocatedUnfairLock<CheckedContinuation<T, Error>?>(uncheckedState: continuation)
            func finish(_ result: Result<T, Error>) {
                let first = waiting.withLockUnchecked { waiting in
                    defer { waiting = nil }
                    return waiting
                }
                first?.resume(with: result)
            }
            let limit = Task { [waitForTimeLimit] in
                await waitForTimeLimit()
                guard !Task.isCancelled else { return }
                Log.capture.error("macOS did not answer a capture request in time")
                finish(.failure(CaptureTimedOut()))
            }
            Task {
                finish(.success(await request()))
                limit.cancel()
            }
        }
    }

    func captureFullScreen(screenFrame: CGRect, primaryHeight: CGFloat, excludingWindowIDs: Set<CGWindowID>) async throws -> CaptureResult? {
        let cgRect = ScreenCoordinates.flipVertical(screenFrame, primaryScreenHeight: primaryHeight)

        guard let captured = try await answer(to: { [screenCapture] in
            await screenCapture.captureScreenImage(rect: cgRect, excludingWindowIDs: excludingWindowIDs)
        }) else {
            Log.capture.error("Full screen capture returned nil")
            return nil
        }

        return try store.store(cgImage: captured.cgImage, pointScale: captured.pointScale)
    }

    func captureWindow(windowID: CGWindowID) async throws -> CaptureResult? {
        guard let captured = try await answer(to: { [screenCapture] in
            await screenCapture.captureWindowImage(windowID: windowID)
        }) else {
            Log.capture.error("Window capture returned nil")
            return nil
        }
        return try store.store(cgImage: captured.cgImage, pointScale: captured.pointScale)
    }

    func freeze(screenFrames: [CGRect], primaryHeight: CGFloat, excludingWindowIDs: Set<CGWindowID>) async throws -> [CapturedImage?] {
        let cgRects = screenFrames.map { ScreenCoordinates.flipVertical($0, primaryScreenHeight: primaryHeight) }
        return try await answer(to: { [screenCapture] in
            await screenCapture.captureScreenImages(rects: cgRects, excludingWindowIDs: excludingWindowIDs)
        })
    }

    @concurrent
    func capture(rect: CGRect, from frozen: CapturedImage, screenFrame: CGRect) async throws -> CaptureResult? {
        let imageSize = CGSize(width: frozen.cgImage.width, height: frozen.cgImage.height)
        guard let cropRect = ScreenCoordinates.clampedPixelRect(
            for: rect,
            in: screenFrame.size,
            imagePixelSize: imageSize
        ), let cropped = frozen.cgImage.cropping(to: cropRect) else {
            Log.capture.error("Frozen screen crop returned nil")
            return nil
        }
        return try store.store(cgImage: Self.detachCrop(cropped), pointScale: frozen.pointScale)
    }

    /// Copies a cropped sub-image into its own bitmap so the full-display
    /// frozen buffer can be freed as soon as the capture session ends.
    private static func detachCrop(_ cropped: CGImage) -> CGImage {
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let candidateSpaces: [CGColorSpace] = [
            cropped.colorSpace,
            CGColorSpace(name: CGColorSpace.displayP3),
            CGColorSpaceCreateDeviceRGB(),
        ].compactMap { $0 }

        for space in candidateSpaces {
            if let context = CGContext(
                data: nil,
                width: cropped.width,
                height: cropped.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: bitmapInfo
            ) {
                context.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
                if let image = context.makeImage() { return image }
            }
        }
        return cropped
    }

    func capture(rect: CGRect, screenFrame: CGRect, primaryHeight: CGFloat, excludingWindowIDs: Set<CGWindowID>) async throws -> CaptureResult? {
        let cgRect = ScreenCoordinates.cgRect(forSelection: rect, inScreenFrame: screenFrame, primaryHeight: primaryHeight)

        guard let captured = try await answer(to: { [screenCapture] in
            await screenCapture.captureScreenImage(rect: cgRect, excludingWindowIDs: excludingWindowIDs)
        }) else {
            Log.capture.error("Screen capture returned nil")
            return nil
        }

        return try store.store(cgImage: captured.cgImage, pointScale: captured.pointScale)
    }
}
