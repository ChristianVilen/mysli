import Cocoa

// MARK: - Protocols

protocol FileManaging {
    var homeDirectoryForCurrentUser: URL { get }
    func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool, attributes: [FileAttributeKey: Any]?) throws
    func writeImageData(_ data: Data, to url: URL) throws
    /// Throws `CocoaError.fileWriteFileExists` when a file exists at `url`.
    func createImageFile(_ data: Data, at url: URL) throws
    func moveToTrash(_ url: URL) throws
}

protocol ClipboardManaging {
    /// Grows with every write to the pasteboard, by any app.
    var changeCount: Int { get }
    /// The PNG on the pasteboard now, from any app.
    var pngData: Data? { get }
    /// Returns the change count of this write.
    func copyImage(tiffData: Data?, pngData: Data) -> Int
    func clearClipboard()
}

// MARK: - Real Implementations

extension FileManager: FileManaging {
    /// Atomic, so a failed write of an edit leaves the original file whole.
    func writeImageData(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }

    /// The empty file takes the name in the same step that checks it, so two
    /// captures cannot take one name. The atomic write then replaces it, so
    /// a failed write leaves no empty or partial file. Foundation traps when
    /// `.withoutOverwriting` and `.atomic` are used together.
    func createImageFile(_ data: Data, at url: URL) throws {
        try Data().write(to: url, options: .withoutOverwriting)
        do {
            try writeImageData(data, to: url)
        } catch {
            try? removeItem(at: url)
            throw error
        }
    }

    func moveToTrash(_ url: URL) throws {
        try trashItem(at: url, resultingItemURL: nil)
    }
}

final class SystemClipboard: ClipboardManaging {
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int {
        onMainThread { pasteboard.changeCount }
    }

    var pngData: Data? {
        onMainThread { pasteboard.data(forType: .png) }
    }

    /// Writes `.png` and optional `.tiff` together through one `NSPasteboardItem`
    /// on the main thread, so `@MainActor` pasteboard polling never sees a
    /// cleared or half-written pasteboard from a background store.
    func copyImage(tiffData: Data?, pngData: Data) -> Int {
        onMainThread {
            let item = NSPasteboardItem()
            if let tiffData {
                item.setData(tiffData, forType: .tiff)
            }
            item.setData(pngData, forType: .png)
            let changeCount = pasteboard.clearContents()
            pasteboard.writeObjects([item])
            return changeCount
        }
    }

    func clearClipboard() {
        onMainThread {
            _ = pasteboard.clearContents()
        }
    }

    private func onMainThread<T>(_ work: () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync(execute: work)
    }
}

// MARK: - MemoryReclaim

enum MemoryReclaim {
    /// Ask libmalloc to return freed pages to the OS. Captures and combines
    /// churn through image-sized buffers (raster, TIFF, PNG); once freed the
    /// allocator keeps those pages as dirty cache, which Activity Monitor
    /// counts as app memory. Scheduled with a delay so it runs after the
    /// buffers are actually released (autorelease pools drained, panels
    /// deallocated).
    static func schedule(afterSeconds delay: TimeInterval = 1.0) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
            malloc_zone_pressure_relief(nil, 0)
        }
    }
}

// MARK: - ImageStore

/// Test seam for modules that persist or remove stored screenshots.
protocol ImageStoring {
    func store(cgImage: CGImage) throws -> CaptureResult
    func store(cgImage: CGImage, pointScale: CGFloat) throws -> CaptureResult
    func storeCombined(top: NSImage, bottom: NSImage) throws -> CaptureResult?
    func saveAnnotated(image: NSImage, to url: URL) throws
    /// Moves the file to the Trash. Throws when it is still there.
    func delete(at url: URL) throws
}

extension ImageStoring {
    func store(cgImage: CGImage, pointScale: CGFloat) throws -> CaptureResult {
        try store(cgImage: cgImage)
    }
}

/// Thrown by a save that has no PNG to write, so nothing reached the
/// clipboard either. After any other save error, the image is on the
/// clipboard but not on disk.
struct NoImageData: LocalizedError {
    var errorDescription: String? { "\(Bundle.main.appName) could not make a PNG of the image." }
}

/// Owns everything that happens to a produced image: disk writes, clipboard,
/// file naming, the Screenshots directory, and handing freed memory back to
/// the OS after each persistence moment. It also tracks content hashes per
/// saved file and reports them on deletion.
final class ImageStore: ImageStoring {
    let fileManager: FileManaging
    let clipboard: ClipboardManaging
    let clipboardTIFFMaxPixels: Int
    private let now: () -> Date
    /// Captures store from pool threads, at the same time as each other and
    /// as the main thread deletes. The lock makes the clipboard copy and the
    /// two properties below one step. The file write needs no lock, because
    /// `createImageFile` fails for a name that another capture took.
    private let lock = NSLock()
    /// The stored file whose image was last copied to the clipboard, and the
    /// pasteboard change count of that copy. While the count is the same,
    /// deleting the file clears the clipboard without reading it. After the
    /// count changed, see `clipboardHoldsImage`.
    private var lastCopy: (url: URL, changeCount: Int)?
    /// Content hashes (via the shared `ContentHash`) of every PNG
    /// this session copied to the clipboard for a given file URL — a set,
    /// not a single value, because `saveAnnotated` re-saving to an existing
    /// URL adds a hash rather than replacing one: the pre-annotation capture
    /// is almost always already its own clipboard-history row by the time
    /// annotating finishes, so deleting the file must report both hashes or
    /// the original row is orphaned. Session-scoped: an entry accumulates
    /// until its URL is deleted.
    private var contentHashes: [URL: Set<String>] = [:]
    /// Fires with a content hash of a deleted file's clipboard bytes, so a
    /// caller (AppDelegate) can drop the matching clipboard-history entry.
    /// Fires once per recorded hash — a file annotated after capture reports
    /// two. Not called when the deleted URL was never stored or re-saved
    /// here.
    ///
    /// Typed `@MainActor` so the rule is checked rather than commented: the
    /// consumer is main-actor state, and `delete(at:)` is only ever reached
    /// from the thumbnail stack and the editor, both on the main thread.
    /// `delete(at:)` states that assumption once, in `assumeIsolated`,
    /// instead of leaving each consumer to make it again.
    var onDeletedHash: (@MainActor (String) -> Void)?

    init(fileManager: FileManaging = FileManager.default,
         clipboard: ClipboardManaging = SystemClipboard(),
         clipboardTIFFMaxPixels: Int = PasteboardImage.defaultTIFFMaxPixels,
         now: @escaping () -> Date = { Date() }) {
        self.fileManager = fileManager
        self.clipboard = clipboard
        self.clipboardTIFFMaxPixels = clipboardTIFFMaxPixels
        self.now = now
    }

    /// Persist a freshly captured CGImage: build the NSImage, write to disk,
    /// copy to clipboard. Clipboard data is generated from the CGImage in an
    /// autorelease pool so the long-lived NSImage never caches an
    /// uncompressed TIFF rep.
    func store(cgImage: CGImage) throws -> CaptureResult {
        try store(cgImage: cgImage, pointScale: 1)
    }

    func store(cgImage: CGImage, pointScale: CGFloat) throws -> CaptureResult {
        try store(cgImage: cgImage, pointScale: pointScale, fileName: generateFileName(for: now()))
    }

    /// Stack two captures vertically, composited in a CGBitmapContext at the
    /// sources' pixel dimensions. Composing via NSImage.lockFocus would
    /// re-render at the screen's backing scale, doubling the pixel size on
    /// every combine (exponentially for repeated combines). Returns nil
    /// when the images cannot be composed. Throws when the combined image
    /// could not be saved.
    func storeCombined(top: NSImage, bottom: NSImage) throws -> CaptureResult? {
        guard let topCG = top.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let bottomCG = bottom.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }

        let width = max(topCG.width, bottomCG.width)
        let height = topCG.height + bottomCG.height

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: topCG.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        context.draw(bottomCG, in: CGRect(x: 0, y: 0, width: bottomCG.width, height: bottomCG.height))
        context.draw(topCG, in: CGRect(x: 0, y: bottomCG.height, width: topCG.width, height: topCG.height))

        guard let combined = context.makeImage() else { return nil }
        let scale = max(Self.pointScale(of: top, cgImage: topCG),
                        Self.pointScale(of: bottom, cgImage: bottomCG))
        return try store(cgImage: combined, pointScale: scale, fileName: generateCombinedFileName(for: now()))
    }

    func saveAnnotated(image: NSImage, to url: URL) throws {
        defer { MemoryReclaim.schedule() }
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw NoImageData()
        }
        let pointSize = image.size.width > 0 && image.size.height > 0
            ? image.size
            : NSSize(width: cgImage.width, height: cgImage.height)
        _ = try writeAndCopy(cgImage: cgImage, pointSize: pointSize) { png in
            try fileManager.writeImageData(png, to: url)
            return url
        }
    }

    func delete(at url: URL) throws {
        // The removal is under the lock too: a store that takes the freed
        // name records its own state only after the old state is cleared.
        let hashes = try lock.withLock {
            do {
                try fileManager.moveToTrash(url)
            } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
                // The user already deleted the file, for example in Finder.
            }
            let hashes = contentHashes.removeValue(forKey: url)
            if clipboardHoldsImage(of: url, hashes: hashes) {
                clipboard.clearClipboard()
            }
            if lastCopy?.url == url { lastCopy = nil }
            return hashes
        }
        if let hashes, let onDeletedHash {
            // See `onDeletedHash`: delete(at:) runs on the main thread, but
            // ImageStore isn't @MainActor, so the compiler can't see it.
            MainActor.assumeIsolated {
                hashes.forEach(onDeletedHash)
            }
        }
    }

    /// A newer copy from any app stays on the clipboard. Mysli itself also
    /// writes a stored image again with a new change count: a paste from
    /// clipboard history and the restore after a dictation paste. Both write
    /// the PNG bytes unchanged, so the content hash finds them. Keep it so in
    /// `SystemPasteboard.writeImage` and `DictationPasteboard`.
    private func clipboardHoldsImage(of url: URL, hashes: Set<String>?) -> Bool {
        if let lastCopy, lastCopy.url == url, clipboard.changeCount == lastCopy.changeCount { return true }
        guard let hashes, let png = clipboard.pngData else { return false }
        return hashes.contains(ContentHash.of(png))
    }

    func screenshotsDirectory() -> URL {
        fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Screenshots")
    }

    func generateFileName(for date: Date = Date()) -> String {
        "Screenshot_\(dateString(for: date)).png"
    }

    func generateCombinedFileName(for date: Date = Date()) -> String {
        "Screenshot_\(dateString(for: date))_combined.png"
    }

    // MARK: - Private

    private static let dateFormatterLock = NSLock()
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd'_at_'HH-mm-ss"
        return formatter
    }()

    static var fileNameFormatterLocale: Locale {
        dateFormatterLock.withLock { dateFormatter.locale }
    }

    static func dateString(for date: Date, timeZone: TimeZone = .current) -> String {
        dateFormatterLock.withLock {
            dateFormatter.timeZone = timeZone
            return dateFormatter.string(from: date)
        }
    }

    private static func pointScale(of image: NSImage, cgImage: CGImage) -> CGFloat {
        guard image.size.width > 0, cgImage.width > 0 else { return 1 }
        let scale = CGFloat(cgImage.width) / image.size.width
        return scale > 0 ? scale : 1
    }

    private static func pointSize(for cgImage: CGImage, pointScale: CGFloat) -> NSSize {
        let scale = pointScale > 0 ? pointScale : 1
        return NSSize(width: CGFloat(cgImage.width) / scale,
                      height: CGFloat(cgImage.height) / scale)
    }

    private func store(cgImage: CGImage, pointScale: CGFloat, fileName: String) throws -> CaptureResult {
        defer { MemoryReclaim.schedule() }
        let pointSize = Self.pointSize(for: cgImage, pointScale: pointScale)
        let image = NSImage(cgImage: cgImage, size: pointSize)
        let fileURL = try writeAndCopy(cgImage: cgImage, pointSize: pointSize) { try writeNewFile($0, named: fileName) }
        return CaptureResult(image: image, fileURL: fileURL)
    }

    /// Writes to the Screenshots directory, which it creates when needed.
    /// File names have one-second resolution, so rapid captures can collide;
    /// a write that finds the name taken tries -2, -3, … instead of
    /// overwriting.
    private func writeNewFile(_ png: Data, named fileName: String) throws -> URL {
        let dir = screenshotsDirectory()
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var url = dir.appendingPathComponent(fileName)
        var counter = 2
        while true {
            do {
                try fileManager.createImageFile(png, at: url)
                return url
            } catch CocoaError.fileWriteFileExists {
                url = dir.appendingPathComponent("\(base)-\(counter).\(ext)")
                counter += 1
            }
        }
    }

    /// Encodes a CGImage to PNG once, writes those bytes with `write`, which
    /// returns the file's URL, and copies them (plus an optional TIFF rep) to
    /// the clipboard. A failed write still copies, so the image is not lost,
    /// and then throws. Only a written file gets the content hash recorded
    /// against its URL and becomes `lastCopy`. Two independent
    /// NSBitmapImageRep PNG encodings of the same CGImage are not guaranteed
    /// byte-identical, and the hash that matters is the one for the bytes the
    /// clipboard received, so disk and clipboard share one encoding. Entering
    /// the main thread before acquiring `lock` matches `delete(at:)` and avoids
    /// lock-order inversion with `DispatchQueue.main.sync`.
    private func writeAndCopy(cgImage: CGImage, pointSize: NSSize, write: (Data) throws -> URL) throws -> URL {
        try autoreleasepool {
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            bitmap.size = pointSize
            guard let png = bitmap.representation(using: .png, properties: [:]) else {
                throw NoImageData()
            }
            let hash = ContentHash.of(png)
            let tiff = PasteboardImage.tiffFlavor(for: bitmap, maxPixels: clipboardTIFFMaxPixels)

            let url: URL
            do {
                url = try write(png)
            } catch {
                onMainThread {
                    lock.withLock { _ = clipboard.copyImage(tiffData: tiff, pngData: png) }
                }
                throw error
            }
            onMainThread {
                lock.withLock {
                    contentHashes[url, default: []].insert(hash)
                    lastCopy = (url, clipboard.copyImage(tiffData: tiff, pngData: png))
                }
            }
            return url
        }
    }

    private func onMainThread<T>(_ work: () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync(execute: work)
    }

    private func dateString(for date: Date) -> String {
        Self.dateString(for: date)
    }
}
