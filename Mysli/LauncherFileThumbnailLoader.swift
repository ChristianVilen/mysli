import Cocoa
import Darwin
import os
import QuickLookThumbnailing
import QuickLookUI

// MARK: - Thumbnail Loading

enum LauncherFileThumbnailResult: Equatable {
    case thumbnail(NSImage)
    case placeholder
    case unavailable
}

protocol LauncherFileThumbnailLoading: AnyObject {
    @MainActor
    func loadThumbnail(
        for file: LauncherFileMetadata,
        size: CGSize,
        scale: CGFloat,
        completion: @escaping @MainActor (LauncherFileThumbnailResult) -> Void
    ) -> AnyObject?

    @MainActor
    func cancel(_ token: AnyObject)

    @MainActor
    func clearCache()
}

final class SystemFileThumbnailLoader: LauncherFileThumbnailLoading {
    typealias DatalessCheck = @Sendable (URL) -> Bool
    typealias Generator = @Sendable (
        _ url: URL,
        _ size: CGSize,
        _ scale: CGFloat,
        _ onComplete: @escaping @Sendable (CGImage?) -> Void
    ) -> AnyObject?
    typealias Canceller = @Sendable (AnyObject) -> Void

    private final class RequestToken: @unchecked Sendable {
        struct State {
            var isCancelled = false
            var task: Task<Void, Never>?
            var underlyingRequest: AnyObject?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func attachTask(_ task: Task<Void, Never>) {
            let shouldCancel = state.withLock { current -> Bool in
                if current.isCancelled { return true }
                current.task = task
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        func attachUnderlyingRequest(_ request: AnyObject?, cancel: Canceller) -> Bool {
            let shouldCancel = state.withLock { current -> Bool in
                if current.isCancelled { return true }
                current.underlyingRequest = request
                return false
            }
            if shouldCancel, let request {
                cancel(request)
                return false
            }
            return true
        }

        var isCancelled: Bool {
            state.withLock { $0.isCancelled }
        }

        func cancel(using canceller: Canceller) {
            let (task, underlying) = state.withLock { current -> (Task<Void, Never>?, AnyObject?) in
                guard !current.isCancelled else { return (nil, nil) }
                current.isCancelled = true
                let t = current.task
                let u = current.underlyingRequest
                current.task = nil
                current.underlyingRequest = nil
                return (t, u)
            }
            task?.cancel()
            if let underlying {
                canceller(underlying)
            }
        }
    }

    private let cache = NSCache<NSString, NSImage>()
    private let isDatalessOnDisk: DatalessCheck
    private let generateThumbnail: Generator
    private let cancelThumbnail: Canceller

    init(
        countLimit: Int = 80,
        isDatalessOnDisk: @escaping DatalessCheck = { SystemFileThumbnailLoader.systemIsDatalessOnDisk($0) },
        generateThumbnail: @escaping Generator = { SystemFileThumbnailLoader.systemGenerateThumbnail(url: $0, size: $1, scale: $2, onComplete: $3) },
        cancelThumbnail: @escaping Canceller = { SystemFileThumbnailLoader.systemCancelThumbnail($0) }
    ) {
        self.isDatalessOnDisk = isDatalessOnDisk
        self.generateThumbnail = generateThumbnail
        self.cancelThumbnail = cancelThumbnail
        self.cache.countLimit = countLimit
    }

    @MainActor
    func loadThumbnail(
        for file: LauncherFileMetadata,
        size: CGSize,
        scale: CGFloat,
        completion: @escaping @MainActor (LauncherFileThumbnailResult) -> Void
    ) -> AnyObject? {
        // Never touch QLThumbnailGenerator for iCloud dataless placeholders.
        if file.isDataless {
            completion(.placeholder)
            return nil
        }

        let effectiveScale = max(scale, 1)
        let key = Self.cacheKey(path: file.path, size: size, scale: effectiveScale)
        if let cached = cache.object(forKey: key as NSString) {
            completion(.thumbnail(cached))
            return nil
        }

        let token = RequestToken()
        let fileURL = file.url
        let datalessCheck = isDatalessOnDisk
        let generator = generateThumbnail
        let canceller = cancelThumbnail

        let task = Task { [weak self] in
            let dataless = await Self.checkDatalessOffMainThread(url: fileURL, check: datalessCheck)
            guard !Task.isCancelled, !token.isCancelled else { return }

            if dataless {
                await MainActor.run {
                    guard !token.isCancelled else { return }
                    completion(.placeholder)
                }
                return
            }

            let underlying = generator(fileURL, size, effectiveScale) { [weak self] cgImage in
                Task { @MainActor [weak self] in
                    guard !token.isCancelled else { return }
                    guard let cgImage else {
                        completion(.unavailable)
                        return
                    }
                    let image = NSImage(
                        cgImage: cgImage,
                        size: NSSize(
                            width: CGFloat(cgImage.width) / effectiveScale,
                            height: CGFloat(cgImage.height) / effectiveScale
                        )
                    )
                    self?.cache.setObject(image, forKey: key as NSString)
                    completion(.thumbnail(image))
                }
            }
            _ = token.attachUnderlyingRequest(underlying, cancel: canceller)
        }
        token.attachTask(task)
        return token
    }

    @MainActor
    func cancel(_ token: AnyObject) {
        guard let requestToken = token as? RequestToken else { return }
        requestToken.cancel(using: cancelThumbnail)
    }

    @MainActor
    func clearCache() {
        cache.removeAllObjects()
    }

    @concurrent
    private static func checkDatalessOffMainThread(url: URL, check: DatalessCheck) async -> Bool {
        check(url)
    }

    private static func cacheKey(path: String, size: CGSize, scale: CGFloat) -> String {
        let pxW = Int((size.width * scale).rounded())
        let pxH = Int((size.height * scale).rounded())
        return "\(path)|\(pxW)x\(pxH)"
    }

    static func systemIsDatalessOnDisk(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_flags & LauncherFileCrawler.sfDatalessFlag) != 0
    }

    private static func systemGenerateThumbnail(
        url: URL,
        size: CGSize,
        scale: CGFloat,
        onComplete: @escaping @Sendable (CGImage?) -> Void
    ) -> AnyObject? {
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: size,
            scale: scale,
            representationTypes: .all
        )
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
            onComplete(representation?.cgImage)
        }
        return request
    }

    private static func systemCancelThumbnail(_ request: AnyObject) {
        guard let qlRequest = request as? QLThumbnailGenerator.Request else { return }
        QLThumbnailGenerator.shared.cancel(qlRequest)
    }
}

// MARK: - Quick Look Presenter

protocol LauncherQuickLookPresenting: AnyObject {
    @MainActor var isVisible: Bool { get }
    @MainActor func togglePreview(for file: LauncherFileMetadata)
    @MainActor func updatePreviewIfVisible(for file: LauncherFileMetadata?)
    @MainActor func close()
}

final class SystemQuickLookPresenter: NSObject, LauncherQuickLookPresenting, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private let isDatalessOnDisk: (URL) -> Bool
    private var currentURL: URL?

    init(isDatalessOnDisk: @escaping (URL) -> Bool = { SystemFileThumbnailLoader.systemIsDatalessOnDisk($0) }) {
        self.isDatalessOnDisk = isDatalessOnDisk
        super.init()
    }

    @MainActor
    var isVisible: Bool {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared() else {
            return false
        }
        return panel.isVisible
    }

    @MainActor
    func togglePreview(for file: LauncherFileMetadata) {
        // Never open Quick Look on iCloud dataless placeholders, which would trigger a silent download.
        if isDataless(file) {
            close()
            return
        }

        if isVisible {
            if currentURL == file.url {
                close()
                return
            }
            currentURL = file.url
            guard let panel = QLPreviewPanel.shared() else { return }
            panel.dataSource = self
            panel.delegate = self
            panel.reloadData()
            return
        }

        currentURL = file.url
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.orderFront(nil)
    }

    @MainActor
    func updatePreviewIfVisible(for file: LauncherFileMetadata?) {
        guard isVisible else { return }
        guard let file, !isDataless(file) else {
            close()
            return
        }
        guard currentURL != file.url else { return }
        currentURL = file.url
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
    }

    @MainActor
    func close() {
        currentURL = nil
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared() else {
            return
        }
        if panel.dataSource === self {
            panel.dataSource = nil
        }
        if panel.delegate === self {
            panel.delegate = nil
        }
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }

    private func isDataless(_ file: LauncherFileMetadata) -> Bool {
        file.isDataless || isDatalessOnDisk(file.url)
    }

    // MARK: - QLPreviewPanelDataSource

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        currentURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard index == 0, let url = currentURL else { return nil }
        return url as NSURL
    }
}
