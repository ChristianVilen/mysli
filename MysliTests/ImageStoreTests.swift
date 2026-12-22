import XCTest
@testable import Mysli

final class ImageStoreTests: XCTestCase {
    var mockFileManager: MockFileManager!
    var mockClipboard: MockClipboard!
    var sut: ImageStore!

    override func setUp() {
        super.setUp()
        mockFileManager = MockFileManager()
        mockClipboard = MockClipboard()
        sut = ImageStore(fileManager: mockFileManager, clipboard: mockClipboard)
    }

    private func makeCaptureImage(width: Int, height: Int, red: CGFloat = 1, green: CGFloat = 0, blue: CGFloat = 0) -> NSImage {
        let cg = MockScreenCapture.makeImage(width: width, height: height, red: red, green: green, blue: blue)
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// Samples one pixel (y measured from the top scanline) by redrawing
    /// into an RGBA8 context, independent of the image's own byte layout.
    private func pixelRGB(in image: CGImage, x: Int, y: Int) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(data: &data, width: image.width, height: image.height,
                                bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let offset = (y * image.width + x) * 4
        return [data[offset], data[offset + 1], data[offset + 2]]
    }

    // MARK: - store()

    func testStoreWritesDiskCopiesClipboardAndReturnsResult() throws {
        let result = try sut.store(cgImage: MockScreenCapture.makeImage(width: 8, height: 6))

        XCTAssertEqual(mockFileManager.createdDirectories.count, 1)
        XCTAssertTrue(mockFileManager.createdDirectories[0].path.hasSuffix("Screenshots"))
        XCTAssertTrue(mockFileManager.createdDirectories[0].path.hasPrefix(mockFileManager.homeDirectoryForCurrentUser.path))
        XCTAssertEqual(mockFileManager.writtenFiles.count, 1)
        XCTAssertEqual(mockFileManager.writtenFiles[0].url, result.fileURL)
        XCTAssertEqual(mockClipboard.copiedCount, 1)
        XCTAssertEqual(Int(result.image.size.width), 8)
    }

    func testFailedWriteThrowsAndStillCopiesTheImage() {
        mockFileManager.writeError = CocoaError(.fileWriteOutOfSpace)

        XCTAssertThrowsError(try sut.store(cgImage: MockScreenCapture.make1x1Image()))
        XCTAssertEqual(mockClipboard.copiedCount, 1)
    }

    // MARK: - File naming

    func testThirdStoreInSameSecondCountsUp() throws {
        // File names have one-second resolution; a later capture in the
        // same second must not overwrite an earlier one on disk.
        let frozen = Date(timeIntervalSince1970: 1_700_000_000)
        let sut = ImageStore(fileManager: mockFileManager, clipboard: mockClipboard, now: { frozen })

        let first = try sut.store(cgImage: MockScreenCapture.make1x1Image())
        let second = try sut.store(cgImage: MockScreenCapture.make1x1Image())
        let third = try sut.store(cgImage: MockScreenCapture.make1x1Image())

        let firstBase = first.fileURL.deletingPathExtension().lastPathComponent
        XCTAssertEqual(second.fileURL.lastPathComponent, "\(firstBase)-2.png")
        XCTAssertEqual(third.fileURL.lastPathComponent, "\(firstBase)-3.png")
    }

    func testStoreWritesTheNextNameWhenTheWriteFindsTheNameTaken() throws {
        // Captures store from pool threads, so another capture in the same
        // second can write the name first.
        let frozen = Date(timeIntervalSince1970: 1_700_000_000)
        let sut = ImageStore(fileManager: mockFileManager, clipboard: mockClipboard, now: { frozen })
        mockFileManager.newFileWritesThatFindAFile = 1

        let result = try sut.store(cgImage: MockScreenCapture.make1x1Image())

        let base = (sut.generateFileName(for: frozen) as NSString).deletingPathExtension
        XCTAssertEqual(result.fileURL.lastPathComponent, "\(base)-2.png")
        XCTAssertEqual(mockFileManager.writtenFiles.map(\.url), [result.fileURL])
    }

    func testFileNameFormat() {
        let calendar = Calendar.current
        let components = DateComponents(year: 2026, month: 2, day: 25, hour: 14, minute: 30, second: 0)
        let date = calendar.date(from: components)!
        let name = sut.generateFileName(for: date)
        XCTAssertEqual(name, "Screenshot_2026-02-25_at_14-30-00.png")
    }

    func testCombinedFileNameFormat() {
        let components = DateComponents(year: 2026, month: 2, day: 25, hour: 14, minute: 30, second: 0)
        let date = Calendar.current.date(from: components)!
        XCTAssertEqual(sut.generateCombinedFileName(for: date), "Screenshot_2026-02-25_at_14-30-00_combined.png")
    }

    func testDateFormatterUsesEnUSPosixLocale() {
        XCTAssertEqual(ImageStore.fileNameFormatterLocale.identifier, "en_US_POSIX")
        let utc = TimeZone(secondsFromGMT: 0)!
        let fixed = Date(timeIntervalSince1970: 1_772_029_800)
        XCTAssertEqual(ImageStore.dateString(for: fixed, timeZone: utc), "2026-02-25_at_14-30-00")
    }

    // MARK: - Retina scale

    func testStoreWithPointScalePreservesLogicalSizeAndRetinaPNGMetadata() throws {
        let cg = MockScreenCapture.makeImage(width: 200, height: 120)
        let result = try sut.store(cgImage: cg, pointScale: 2)

        XCTAssertEqual(result.image.size, NSSize(width: 100, height: 60))
        let storedCG = try XCTUnwrap(result.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(storedCG.width, 200)
        XCTAssertEqual(storedCG.height, 120)

        let png = try XCTUnwrap(mockFileManager.writtenFiles.last?.data)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(rep.pixelsWide, 200)
        XCTAssertEqual(rep.pixelsHigh, 120)
        XCTAssertEqual(rep.size.width, 100, accuracy: 0.1)
        XCTAssertEqual(rep.size.height, 60, accuracy: 0.1)

        let second = try sut.store(cgImage: MockScreenCapture.makeImage(width: 200, height: 80), pointScale: 2)
        let combined = try XCTUnwrap(sut.storeCombined(top: result.image, bottom: second.image))
        XCTAssertEqual(combined.image.size, NSSize(width: 100, height: 100))
        let combinedRep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(mockFileManager.writtenFiles.last?.data)))
        XCTAssertEqual(combinedRep.pixelsWide, 200)
        XCTAssertEqual(combinedRep.pixelsHigh, 200)
        XCTAssertEqual(combinedRep.size.width, 100, accuracy: 0.1)
        XCTAssertEqual(combinedRep.size.height, 100, accuracy: 0.1)
    }

    func testCaptureManagerForwardsPointScaleToImageStore() async throws {
        final class ScaledScreenCapture: ScreenCapturing {
            func captureScreenImages(rects: [CGRect], excludingWindowIDs: Set<CGWindowID>) async -> [CapturedImage?] {
                rects.map { _ in CapturedImage(cgImage: MockScreenCapture.makeImage(width: 200, height: 100), pointScale: 2) }
            }
            func captureWindowImage(windowID: CGWindowID) async -> CapturedImage? {
                CapturedImage(cgImage: MockScreenCapture.makeImage(width: 160, height: 80), pointScale: 2)
            }
        }

        let manager = CaptureManager(screenCapture: ScaledScreenCapture(), store: sut)
        let frame = CGRect(x: 0, y: 0, width: 1440, height: 900)

        let areaResult = try await manager.capture(rect: CGRect(x: 0, y: 0, width: 100, height: 50),
                                                   screenFrame: frame, primaryHeight: 900, excludingWindowIDs: [])
        let area = try XCTUnwrap(areaResult)
        XCTAssertEqual(area.image.size, NSSize(width: 100, height: 50))

        let windowResult = try await manager.captureWindow(windowID: 1)
        let window = try XCTUnwrap(windowResult)
        XCTAssertEqual(window.image.size, NSSize(width: 80, height: 40))
    }

    func testSystemClipboardWritesPngAndTiffAtomicallyOnMainThread() throws {
        final class Box: @unchecked Sendable {
            var ranOffMainThread = false
            var result: CaptureResult?
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = SystemClipboard(pasteboard: board)
        let store = ImageStore(fileManager: mockFileManager, clipboard: clipboard)

        let capturedOnBackground = expectation(description: "background store finished")
        let box = Box()

        DispatchQueue.global(qos: .userInitiated).async {
            box.ranOffMainThread = !Thread.isMainThread
            box.result = try? store.store(cgImage: MockScreenCapture.makeImage(width: 6, height: 4))
            capturedOnBackground.fulfill()
        }
        wait(for: [capturedOnBackground], timeout: 1.0)

        XCTAssertTrue(box.ranOffMainThread)
        let result = try XCTUnwrap(box.result)
        XCTAssertEqual(board.pasteboardItems?.count, 1)
        XCTAssertNotNil(board.data(forType: .png))
        XCTAssertNotNil(board.data(forType: .tiff))
        XCTAssertEqual(clipboard.pngData, mockFileManager.writtenFiles.last?.data)

        try store.delete(at: result.fileURL)
        XCTAssertNil(board.data(forType: .png))
    }

    // MARK: - saveAnnotated()

    func testSaveAnnotatedWritesFileAndCopiesToClipboard() throws {
        let image = NSImage(size: NSSize(width: 10, height: 10))
        image.lockFocus()
        NSColor.red.setFill()
        NSRect(x: 0, y: 0, width: 10, height: 10).fill()
        image.unlockFocus()

        let url = URL(fileURLWithPath: "/tmp/mysli-test/annotated.png")
        try sut.saveAnnotated(image: image, to: url)

        XCTAssertEqual(mockFileManager.writtenFiles.count, 1)
        XCTAssertEqual(mockFileManager.writtenFiles[0].url, url)
        XCTAssertEqual(mockClipboard.copiedCount, 1)
    }

    func testFailedAnnotatedSaveThrowsAndStillCopiesTheImage() {
        mockFileManager.writeError = CocoaError(.fileWriteNoPermission)
        let url = URL(fileURLWithPath: "/tmp/mysli-test/Screenshots/annotated.png")

        XCTAssertThrowsError(try sut.saveAnnotated(image: makeCaptureImage(width: 4, height: 4), to: url))
        XCTAssertEqual(mockClipboard.copiedCount, 1)
    }

    // MARK: - storeCombined()

    func testStoreCombinedDimensionsAddLinearly() throws {
        let top = makeCaptureImage(width: 100, height: 80)
        let bottom = makeCaptureImage(width: 60, height: 50)

        let result = try sut.storeCombined(top: top, bottom: bottom)

        let combined = result?.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        XCTAssertEqual(combined?.width, 100)
        XCTAssertEqual(combined?.height, 130)
        XCTAssertEqual(mockFileManager.writtenFiles.count, 1)
        let written = NSBitmapImageRep(data: mockFileManager.writtenFiles[0].data)
        XCTAssertEqual(written?.pixelsWide, 100)
        XCTAssertEqual(written?.pixelsHigh, 130)
    }

    func testRepeatedCombineStaysLinear() throws {
        // Regression: composing via NSImage.lockFocus re-rendered at the
        // screen's backing scale, doubling pixel dimensions on every combine.
        let firstCombine = try sut.storeCombined(top: makeCaptureImage(width: 100, height: 80),
                                                 bottom: makeCaptureImage(width: 100, height: 80))!

        let secondCombine = try sut.storeCombined(top: firstCombine.image,
                                                  bottom: makeCaptureImage(width: 100, height: 40))

        let combined = secondCombine?.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        XCTAssertEqual(combined?.width, 100)
        XCTAssertEqual(combined?.height, 200)
    }

    func testStoreCombinedStacksTopImageAboveBottomImage() throws {
        let top = makeCaptureImage(width: 10, height: 10, red: 1, green: 0, blue: 0)
        let bottom = makeCaptureImage(width: 10, height: 10, red: 0, green: 0, blue: 1)

        let result = try sut.storeCombined(top: top, bottom: bottom)
        guard let combined = result?.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return XCTFail("storeCombined returned no image")
        }

        XCTAssertEqual(pixelRGB(in: combined, x: 5, y: 2), [255, 0, 0])
        XCTAssertEqual(pixelRGB(in: combined, x: 5, y: 17), [0, 0, 255])
    }

    func testStoreCombinedUsesCombinedFileNameAndCopiesClipboard() throws {
        let result = try sut.storeCombined(top: makeCaptureImage(width: 4, height: 4),
                                           bottom: makeCaptureImage(width: 4, height: 4))

        XCTAssertTrue(result!.fileURL.lastPathComponent.hasSuffix("_combined.png"))
        XCTAssertEqual(mockFileManager.writtenFiles[0].url, result!.fileURL)
        XCTAssertEqual(mockClipboard.copiedCount, 1)

        // storeCombined must go through the same content-hash tracking as a
        // plain store(), or deleting a combined screenshot would never clear
        // its clipboard-history row.
        let pngData = mockClipboard.lastPngData!

        var reportedHash: String?
        sut.onDeletedHash = { reportedHash = $0 }
        try sut.delete(at: result!.fileURL)
        XCTAssertEqual(reportedHash, ContentHash.of(pngData))
    }

    // MARK: - Clipboard TIFF threshold

    private func makeStore(tiffMaxPixels: Int) -> ImageStore {
        ImageStore(fileManager: mockFileManager, clipboard: mockClipboard, clipboardTIFFMaxPixels: tiffMaxPixels)
    }

    func testClipboardIncludesTiffAtOrBelowThreshold() throws {
        let sut = makeStore(tiffMaxPixels: 100)
        _ = try sut.store(cgImage: MockScreenCapture.makeImage(width: 10, height: 10))
        XCTAssertNotNil(mockClipboard.lastTiffData)
        XCTAssertNotNil(mockClipboard.lastPngData)
    }

    func testClipboardSkipsTiffAboveThreshold() throws {
        let sut = makeStore(tiffMaxPixels: 100)
        _ = try sut.store(cgImage: MockScreenCapture.makeImage(width: 11, height: 10))
        XCTAssertEqual(mockClipboard.copiedCount, 1)
        XCTAssertNil(mockClipboard.lastTiffData)
        XCTAssertNotNil(mockClipboard.lastPngData)
    }

    // MARK: - delete()

    func testDeleteMovesFileToTheTrash() throws {
        let url = URL(fileURLWithPath: "/tmp/mysli-test/Screenshots/test.png")
        try sut.delete(at: url)
        XCTAssertEqual(mockFileManager.trashedItems, [url])
    }

    func testFailedDeleteThrowsAndKeepsClipboardAndHistoryUntilARetryWorks() throws {
        let result = try sut.store(cgImage: MockScreenCapture.make1x1Image())
        var reportedHashes = 0
        sut.onDeletedHash = { _ in reportedHashes += 1 }

        mockFileManager.trashError = CocoaError(.fileWriteNoPermission)
        XCTAssertThrowsError(try sut.delete(at: result.fileURL))
        XCTAssertEqual(mockClipboard.clearedCount, 0)
        XCTAssertEqual(reportedHashes, 0)

        mockFileManager.trashError = nil
        try sut.delete(at: result.fileURL)
        XCTAssertEqual(mockClipboard.clearedCount, 1)
        XCTAssertEqual(reportedHashes, 1)
    }

    func testDeleteOfAFileThatIsAlreadyGoneStillCleansUp() throws {
        let result = try sut.store(cgImage: MockScreenCapture.make1x1Image())
        mockFileManager.trashError = CocoaError(.fileNoSuchFile)

        try sut.delete(at: result.fileURL)

        XCTAssertEqual(mockClipboard.clearedCount, 1)
    }

    func testDeleteOfLastCopiedCaptureClearsClipboard() throws {
        let result = try sut.store(cgImage: MockScreenCapture.make1x1Image())
        try sut.delete(at: result.fileURL)
        XCTAssertEqual(mockClipboard.clearedCount, 1)
    }

    func testDeleteKeepsANewerCopyFromAnotherApp() throws {
        let result = try sut.store(cgImage: MockScreenCapture.make1x1Image())
        mockClipboard.changeCount += 1
        mockClipboard.pngData = nil

        try sut.delete(at: result.fileURL)

        XCTAssertEqual(mockClipboard.clearedCount, 0)
    }

    func testDeleteOfOtherFileKeepsClipboard() throws {
        // The clipboard holds the most recent capture; deleting an older
        // screenshot must not wipe it.
        _ = try sut.store(cgImage: MockScreenCapture.make1x1Image())
        try sut.delete(at: URL(fileURLWithPath: "/tmp/mysli-test/Screenshots/older.png"))
        XCTAssertEqual(mockClipboard.clearedCount, 0)
    }

    func testDeleteAfterSaveAnnotatedToSameURLClearsClipboard() throws {
        // saveAnnotated re-copies the annotated image, so its URL becomes
        // the one the clipboard tracks.
        let url = URL(fileURLWithPath: "/tmp/mysli-test/Screenshots/annotated.png")
        try sut.saveAnnotated(image: makeCaptureImage(width: 4, height: 4), to: url)
        try sut.delete(at: url)
        XCTAssertEqual(mockClipboard.clearedCount, 1)
    }

    // MARK: - Content hash tracking

    func testStoreRemembersContentHashPerFile() throws {
        let first = try sut.store(cgImage: MockScreenCapture.makeImage(width: 4, height: 4, red: 1, green: 0, blue: 0))
        let firstPngData = mockClipboard.lastPngData!
        let second = try sut.store(cgImage: MockScreenCapture.makeImage(width: 4, height: 4, red: 0, green: 0, blue: 1))
        let secondPngData = mockClipboard.lastPngData!

        var reportedHashes: [String] = []
        sut.onDeletedHash = { reportedHashes.append($0) }

        // Delete out of order so this can't pass by coincidentally reporting
        // whichever hash was stored last.
        try sut.delete(at: second.fileURL)
        try sut.delete(at: first.fileURL)

        XCTAssertEqual(reportedHashes, [
            ContentHash.of(secondPngData),
            ContentHash.of(firstPngData)
        ])
    }

    func testDeleteOfUnknownURLReportsNothing() throws {
        // The map must be non-empty for this to be a meaningful check —
        // otherwise it would also pass with delete(at:) always silent.
        _ = try sut.store(cgImage: MockScreenCapture.make1x1Image())

        var callCount = 0
        sut.onDeletedHash = { _ in callCount += 1 }

        try sut.delete(at: URL(fileURLWithPath: "/tmp/mysli-test/Screenshots/unknown.png"))

        XCTAssertEqual(callCount, 0)
    }

    func testDeleteAfterAnnotationReportsBothHashes() throws {
        // The pre-annotation capture is nearly always already its own
        // clipboard-history row by the time annotating (which can take
        // seconds) finishes and re-saves to the same URL — the 0.5s poller
        // will have already read the original PNG off the clipboard. So
        // deleting the file must report both hashes, or the original row is
        // left behind with no file backing it.
        let captured = try sut.store(cgImage: MockScreenCapture.makeImage(width: 4, height: 4, red: 1, green: 0, blue: 0))
        let capturedPngData = mockClipboard.lastPngData!

        try sut.saveAnnotated(image: makeCaptureImage(width: 4, height: 4, red: 0, green: 1, blue: 0), to: captured.fileURL)
        let annotatedPngData = mockClipboard.lastPngData!

        var reportedHashes: Set<String> = []
        sut.onDeletedHash = { reportedHashes.insert($0) }

        try sut.delete(at: captured.fileURL)

        XCTAssertEqual(reportedHashes, [
            ContentHash.of(capturedPngData),
            ContentHash.of(annotatedPngData)
        ])
    }
}
