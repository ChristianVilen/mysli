import Cocoa

/// Bounded, off-main-thread icon cache for application bundles so `LauncherPanel` never calls
/// `NSWorkspace.shared.icon(forFile:)` synchronously on the main actor while rendering rows.
@MainActor
final class LauncherIconCache {
    typealias IconLoader = @Sendable (String) async -> CGImage?

    private let cache = NSCache<NSString, NSImage>()
    private let loader: IconLoader
    private var inFlight: Set<String> = []
    private var tasks: [String: Task<Void, Never>] = [:]
    var onIconReady: ((String) -> Void)?

    init(
        countLimit: Int = 256,
        loader: @escaping IconLoader = { await LauncherIconCache.loadOffMainThread($0) }
    ) {
        self.loader = loader
        cache.countLimit = countLimit
    }

    isolated deinit {
        cancelAll()
    }

    func icon(forPath path: String) -> NSImage? {
        if let cached = cache.object(forKey: path as NSString) {
            return cached
        }
        guard !inFlight.contains(path) else { return nil }
        inFlight.insert(path)
        let loader = self.loader
        tasks[path] = Task { [weak self] in
            let loaded = await loader(path)
            guard !Task.isCancelled else { return }
            self?.finishLoad(path: path, cgImage: loaded)
        }
        return nil
    }

    func prewarm(paths: [String]) {
        for path in paths.prefix(24) {
            _ = icon(forPath: path)
        }
    }

    func cancelAll() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        inFlight.removeAll()
    }

    private func finishLoad(path: String, cgImage: CGImage?) {
        inFlight.remove(path)
        tasks.removeValue(forKey: path)
        guard let cgImage else { return }
        let image = NSImage(
            cgImage: cgImage,
            size: NSSize(width: LauncherMetrics.iconSize, height: LauncherMetrics.iconSize)
        )
        cache.setObject(image, forKey: path as NSString)
        onIconReady?(path)
    }

    @concurrent
    nonisolated static func loadOffMainThread(_ path: String) async -> CGImage? {
        let icon = NSWorkspace.shared.icon(forFile: path)
        let pixelSide = LauncherMetrics.iconSize * 2
        var rect = NSRect(origin: .zero, size: NSSize(width: pixelSide, height: pixelSide))
        return icon.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }
}
