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
        let key = Self.cacheKey(for: file, size: size, scale: effectiveScale)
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

    private static func cacheKey(for file: LauncherFileMetadata, size: CGSize, scale: CGFloat) -> String {
        let pxW = Int((size.width * scale).rounded())
        let pxH = Int((size.height * scale).rounded())
        let mtime = file.modifiedAt.map { Int64($0.timeIntervalSince1970) } ?? -1
        return "\(file.path)|\(pxW)x\(pxH)|\(file.size)|\(mtime)"
    }

    static func systemIsDatalessOnDisk(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        if (st.st_flags & LauncherFileCrawler.sfDatalessFlag) != 0 {
            return true
        }
        // Follow symlinks with stat(2) (metadata-only, does not materialize data) so a symlink
        // pointing to an SF_DATALESS iCloud placeholder cannot trigger a silent download.
        if (st.st_mode & S_IFMT) == S_IFLNK {
            var target = stat()
            if stat(url.path, &target) == 0 {
                return (target.st_flags & LauncherFileCrawler.sfDatalessFlag) != 0
            }
        }
        return false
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
    @MainActor var isKeyWindow: Bool { get }
    @MainActor var onDidResignKey: (() -> Void)? { get set }
    @MainActor var onWillClose: ((_ wasKey: Bool) -> Void)? { get set }
    @MainActor func togglePreview(for file: LauncherFileMetadata)
    @MainActor func updatePreviewIfVisible(for file: LauncherFileMetadata?)
    @MainActor func attachPreviewPanelControl(_ panel: QLPreviewPanel)
    @MainActor func detachPreviewPanelControl(_ panel: QLPreviewPanel)
    @MainActor func close()
}

@MainActor
final class SystemQuickLookPresenter: NSObject, LauncherQuickLookPresenting, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private let isDatalessOnDisk: @Sendable (URL) -> Bool
    private var currentURL: URL?
    private weak var controlledPanel: QLPreviewPanel?
    private var checkTask: Task<Void, Never>?
    private var requestGeneration: UInt64 = 0

    var onDidResignKey: (() -> Void)?
    var onWillClose: ((_ wasKey: Bool) -> Void)?

    init(isDatalessOnDisk: @escaping @Sendable (URL) -> Bool = { SystemFileThumbnailLoader.systemIsDatalessOnDisk($0) }) {
        self.isDatalessOnDisk = isDatalessOnDisk
        super.init()
    }

    isolated deinit {
        checkTask?.cancel()
        if let panel = controlledPanel {
            if panel.dataSource === self { panel.dataSource = nil }
            if panel.delegate === self { panel.delegate = nil }
        } else if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() {
            if panel.dataSource === self { panel.dataSource = nil }
            if panel.delegate === self { panel.delegate = nil }
        }
    }

    var isVisible: Bool {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared() else {
            return false
        }
        return panel.isVisible
    }

    var isKeyWindow: Bool {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared() else {
            return false
        }
        return panel.isVisible && panel.isKeyWindow
    }

    func togglePreview(for file: LauncherFileMetadata) {
        cancelPendingCheck()
        // Never open Quick Look on iCloud dataless placeholders, which would trigger a silent download.
        if file.isDataless {
            close()
            return
        }

        if isVisible && currentURL == file.url {
            close()
            return
        }

        let generation = nextGeneration()
        let url = file.url
        let check = isDatalessOnDisk
        checkTask = Task { @MainActor [weak self] in
            let dataless = await Self.checkDatalessOffMainThread(url: url, check: check)
            guard let self, !Task.isCancelled, self.requestGeneration == generation else { return }
            self.checkTask = nil
            guard !dataless else {
                self.close()
                return
            }
            self.presentOrReload(url: url)
        }
    }

    func updatePreviewIfVisible(for file: LauncherFileMetadata?) {
        cancelPendingCheck()
        guard isVisible else { return }
        guard let file, !file.isDataless else {
            close()
            return
        }
        guard currentURL != file.url else { return }

        let generation = nextGeneration()
        let url = file.url
        let check = isDatalessOnDisk
        checkTask = Task { @MainActor [weak self] in
            let dataless = await Self.checkDatalessOffMainThread(url: url, check: check)
            guard let self, !Task.isCancelled, self.requestGeneration == generation, self.isVisible else { return }
            self.checkTask = nil
            guard !dataless else {
                self.close()
                return
            }
            self.currentURL = url
            guard let panel = QLPreviewPanel.shared() else { return }
            panel.updateController()
            panel.reloadData()
        }
    }

    func attachPreviewPanelControl(_ panel: QLPreviewPanel) {
        controlledPanel = panel
        panel.dataSource = self
        panel.delegate = self
    }

    func detachPreviewPanelControl(_ panel: QLPreviewPanel) {
        if panel.dataSource === self { panel.dataSource = nil }
        if panel.delegate === self { panel.delegate = nil }
        if controlledPanel === panel { controlledPanel = nil }
    }

    func close() {
        cancelPendingCheck()
        currentURL = nil
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared() else {
            return
        }
        if panel.isVisible {
            panel.orderOut(nil)
        }
        if panel.dataSource === self { panel.dataSource = nil }
        if panel.delegate === self { panel.delegate = nil }
        if controlledPanel === panel { controlledPanel = nil }
    }

    private func presentOrReload(url: URL) {
        currentURL = url
        guard let panel = QLPreviewPanel.shared() else { return }
        // `LauncherPanel` owns the responder-chain QLPreviewPanelController contract; calling
        // `updateController()` binds dataSource/delegate via `beginPreviewPanelControl(_:)`.
        panel.updateController()
        panel.reloadData()
        if !panel.isVisible {
            panel.orderFront(nil)
        }
    }

    private func cancelPendingCheck() {
        checkTask?.cancel()
        checkTask = nil
        requestGeneration &+= 1
    }

    private func nextGeneration() -> UInt64 {
        requestGeneration &+= 1
        return requestGeneration
    }

    @concurrent
    private nonisolated static func checkDatalessOffMainThread(url: URL, check: @Sendable (URL) -> Bool) async -> Bool {
        check(url)
    }

    // MARK: - QLPreviewPanelDataSource

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { currentURL == nil ? 0 : 1 }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated {
            guard index == 0, let url = currentURL else { return nil }
            return url as NSURL
        }
    }

    // MARK: - NSWindowDelegate (via QLPreviewPanelDelegate)

    nonisolated func windowDidResignKey(_ notification: Notification) {
        MainActor.assumeIsolated {
            onDidResignKey?()
        }
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            let panel = notification.object as? QLPreviewPanel
            let wasKey = panel?.isKeyWindow ?? false
            cancelPendingCheck()
            currentURL = nil
            if let panel {
                detachPreviewPanelControl(panel)
            }
            onWillClose?(wasKey)
        }
    }
}
