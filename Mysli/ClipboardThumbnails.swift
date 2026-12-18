import Cocoa
import ImageIO

/// Small, per-session thumbnails for the image rows in the clipboard panel.
/// Decodes at thumbnail size off the main thread, on demand, and keeps only
/// the small result: the item's own PNG bytes belong to the controller's
/// history, and nothing full-size is ever built or kept here.
///
/// Keyed by content hash, which is what makes a row's thumbnail stable
/// across reloads. Sized from the history's own item cap: a smaller cache
/// would evict rows the list still shows, and arrowing through a history
/// full of images would decode them all again.
@MainActor
final class ClipboardThumbnailCache {
    /// Runs `decode`, then hands its result to `finish` on the main actor.
    typealias DecodeRunner = @MainActor (_ decode: @escaping @Sendable () -> CGImage?,
                                         _ finish: @escaping @MainActor (CGImage?) -> Void) -> Void

    private let cache = NSCache<NSString, NSImage>()
    private let box: NSSize
    private let runDecode: DecodeRunner
    private let isListed: (String) -> Bool
    /// Content hashes with a decode under way.
    private var decoding: Set<String> = []
    /// Changes at each `removeAll()`, so a decode that started before it is dropped.
    private var session = 0

    /// Called with an item's content hash when its thumbnail is ready.
    var onThumbnailReady: ((String) -> Void)?

    /// `isListed` is asked when a decode ends: the thumbnail of an item that
    /// is no longer in the list is dropped.
    init(box: NSSize = ClipboardMetrics.thumbnailBox,
         countLimit: Int = ClipboardHistory.maxItems,
         runDecode: @escaping DecodeRunner = ClipboardThumbnailCache.decodeOffMainThread,
         isListed: @escaping (String) -> Bool) {
        self.box = box
        self.runDecode = runDecode
        self.isListed = isListed
        cache.countLimit = countLimit
    }

    /// The thumbnail for an image item, or nil for text. Nil for an image
    /// that is not decoded yet: this starts its decode, and
    /// `onThumbnailReady` follows when the decode ends.
    func thumbnail(for item: ClipboardItem) -> NSImage? {
        guard case .image(let png, _) = item.kind else { return nil }
        let hash = item.contentHash
        if let cached = cache.object(forKey: hash as NSString) { return cached }
        startDecode(png: png, hash: hash)
        return nil
    }

    /// Returns a cached thumbnail without starting a new decode. Used by
    /// `onThumbnailReady` listeners so an eviction under memory pressure
    /// can never re-trigger a decode loop.
    func cachedThumbnail(forHash hash: String) -> NSImage? {
        cache.object(forKey: hash as NSString)
    }

    /// Thumbnails are per-session: a screenshot deleted between two openings
    /// of the panel must not come back from here.
    func removeAll() {
        cache.removeAllObjects()
        decoding.removeAll()
        session += 1
    }

    private func startDecode(png: Data, hash: String) {
        guard decoding.insert(hash).inserted else { return }
        let startedIn = session
        // 2× the box keeps the thumbnail crisp on Retina.
        let maxPixelSize = Int(max(box.width, box.height) * 2)
        runDecode({ Self.decode(png: png, maxPixelSize: maxPixelSize) }) { [weak self] cgImage in
            guard let self, session == startedIn else { return }
            decoding.remove(hash)
            guard let cgImage, isListed(hash) else { return }
            cache.setObject(Self.image(cgImage, fitting: box), forKey: hash as NSString)
            onThumbnailReady?(hash)
        }
    }

    static func decodeOffMainThread(_ decode: @escaping @Sendable () -> CGImage?,
                                    _ finish: @escaping @MainActor (CGImage?) -> Void) {
        Task { finish(await run(decode)) }
    }

    @concurrent
    private nonisolated static func run(_ decode: @Sendable () -> CGImage?) async -> CGImage? {
        decode()
    }

    private nonisolated static func decode(png: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil) else { return nil }
        // ImageIO decodes straight to this size, so the full-resolution
        // bitmap is never created in the first place.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              cgImage.width > 0, cgImage.height > 0 else { return nil }
        return cgImage
    }

    private static func image(_ cgImage: CGImage, fitting box: NSSize) -> NSImage {
        let pixelWidth = CGFloat(cgImage.width)
        let pixelHeight = CGFloat(cgImage.height)
        let scale = min(box.width / pixelWidth, box.height / pixelHeight, 1)
        let displaySize = NSSize(
            width: max((pixelWidth * scale).rounded(), 1),
            height: max((pixelHeight * scale).rounded(), 1)
        )
        return NSImage(cgImage: cgImage, size: displaySize)
    }
}
