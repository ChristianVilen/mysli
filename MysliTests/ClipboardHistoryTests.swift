import Cocoa
import XCTest
@testable import Mysli

final class ClipboardHistoryTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func text(_ plain: String, rtf: Data? = nil, html: Data? = nil, at offset: TimeInterval = 0) -> ClipboardItem {
        .text(plain: plain, rtf: rtf, html: html, copiedAt: t0.addingTimeInterval(offset))
    }

    private func image(bytes: Int, fill: UInt8 = 0xAB, at offset: TimeInterval = 0) -> ClipboardItem {
        .image(png: Data(repeating: fill, count: bytes), pixelSize: CGSize(width: 100, height: 100), copiedAt: t0.addingTimeInterval(offset))
    }

    /// The real limits scaled down a million times, so no test allocates
    /// and hashes 100 MB.
    private func smallHistory() -> ClipboardHistory {
        ClipboardHistory(maxImageBytes: 100, maxItemBytes: 50)
    }

    // MARK: - Ordering

    func testAddSkipsEmptyAndWhitespaceOnlyText() {
        for plain in ["", " ", "\t", "\n", "\r\n", " \t\r\n ", "\u{00A0}\u{2003}\u{2028}\u{2029}"] {
            var history = ClipboardHistory()
            history.add(text("keeper"))

            let added = history.add(text(plain, rtf: Data([0x01]), html: Data([0x02]), at: 1))

            XCTAssertFalse(added, "Copy: \(plain.debugDescription)")
            XCTAssertEqual(history.items.map(\.previewLabel), ["keeper"], "Copy: \(plain.debugDescription)")
        }
    }

    func testAddPreservesTextWithSurroundingWhitespace() {
        for plain in [" \thello\r\n ", String(repeating: "\n", count: 3000) + "hello"] {
            var history = ClipboardHistory()
            let item = text(plain, rtf: Data([0x01]), html: Data([0x02]))

            history.add(item)

            XCTAssertEqual(history.items, [item])
        }
    }

    func testAddPutsNewestFirst() {
        var history = ClipboardHistory()
        let first = text("first", at: 0)
        let second = text("second", at: 1)
        history.add(first)
        history.add(second)
        XCTAssertEqual(history.items.map(\.contentHash), [second.contentHash, first.contentHash])
    }

    func testDuplicateHashMovesToTopWithoutGrowing() {
        var history = ClipboardHistory()
        let hello = text("hello", at: 0)
        let world = text("world", at: 1)
        let helloAgain = text("hello", at: 2)
        history.add(hello)
        history.add(world)
        history.add(helloAgain)
        XCTAssertEqual(history.items.count, 2)
        XCTAssertEqual(history.items[0].contentHash, hello.contentHash)
        XCTAssertEqual(history.items[0].copiedAt, helloAgain.copiedAt)
        XCTAssertEqual(history.items[1].contentHash, world.contentHash)
    }

    func testItemCapEvictsOldest() {
        var history = ClipboardHistory()
        var itemsAdded: [ClipboardItem] = []
        for i in 0..<(ClipboardHistory.maxItems + 1) {
            let item = text("item\(i)", at: TimeInterval(i))
            itemsAdded.append(item)
            history.add(item)
        }
        XCTAssertEqual(history.items.count, ClipboardHistory.maxItems)
        XCTAssertFalse(history.items.contains { $0.contentHash == itemsAdded[0].contentHash })
        XCTAssertEqual(history.items.first?.contentHash, itemsAdded.last?.contentHash)
    }

    // MARK: - Budgets

    func testImageByteBudgetEvictsOldestUntilUnderBudget() {
        var history = smallHistory()
        // a, b, c sum to 90 (under the 100 image budget). Adding d (45)
        // pushes the total to 135, which requires evicting *two* oldest
        // items (a, then b) to fall back under budget (75).
        let a = image(bytes: 30, fill: 0x01, at: 0)
        let b = image(bytes: 30, fill: 0x02, at: 1)
        let c = image(bytes: 30, fill: 0x03, at: 2)
        let d = image(bytes: 45, fill: 0x04, at: 3)
        history.add(a)
        history.add(b)
        history.add(c)
        history.add(d)
        XCTAssertEqual(history.items.map(\.contentHash), [d.contentHash, c.contentHash])
    }

    func testTextByteCostCountsPlainRtfAndHtmlAndEvictsOldestWhenOverBudget() {
        let richA = text("aaaa", rtf: Data(repeating: 0x01, count: 20), html: Data(repeating: 0x02, count: 16), at: 0)
        XCTAssertEqual(richA.byteCost, 40)

        var history = smallHistory()
        let richB = text("bbbb", rtf: Data(repeating: 0x03, count: 36), at: 1) // 40 bytes
        let plainC = text(String(repeating: "c", count: 35), at: 2) // 35 bytes

        history.add(richA)
        history.add(richB)
        history.add(plainC) // total 115 > 100 budget -> evicts oldest (richA), leaving 75 bytes

        XCTAssertEqual(history.items.map(\.contentHash), [plainC.contentHash, richB.contentHash])
    }

    func testSizeLimitDropsImagesBeforeOlderTextAndNeverTheNewCopy() {
        let oldText = text(String(repeating: "a", count: 30), at: 0)
        let oldImage = image(bytes: 40, fill: 0x01, at: 1)
        var history = smallHistory()
        history.add(oldText)
        history.add(oldImage)
        let newImage = image(bytes: 45, fill: 0x02, at: 2)
        history.add(newImage)
        XCTAssertEqual(history.items.map(\.contentHash), [newImage.contentHash, oldText.contentHash])

        var texts = smallHistory()
        let newerText = text(String(repeating: "b", count: 30), at: 1)
        texts.add(oldText)
        texts.add(newerText)
        texts.add(newImage)
        XCTAssertEqual(texts.items.map(\.contentHash), [newImage.contentHash, newerText.contentHash])
    }

    func testItemAboveMaxItemBytesIsRefused() {
        var history = smallHistory()
        let keeper = text("keeper", at: 0)
        history.add(keeper)
        let tooBigImage = image(bytes: 51, at: 1)
        XCTAssertFalse(history.add(tooBigImage))
        let tooBigRichText = text("hi", rtf: Data(repeating: 0x01, count: 30), html: Data(repeating: 0x02, count: 20), at: 2)
        XCTAssertFalse(history.add(tooBigRichText))
        XCTAssertEqual(history.items.map(\.contentHash), [keeper.contentHash])
    }

    // MARK: - Filtering

    func testFilterMatchesTextContentCaseInsensitive() {
        var history = ClipboardHistory()
        let hello = text("Hello World", at: 0)
        let bye = text("Goodbye", at: 1)
        history.add(hello)
        history.add(bye)
        XCTAssertEqual(history.filtered(query: "hello").map(\.contentHash), [hello.contentHash])
        XCTAssertEqual(history.filtered(query: "").count, 2)
    }

    // MARK: - Removal

    func testRemoveByHash() {
        var history = ClipboardHistory()
        let first = text("first", at: 0)
        let second = text("second", at: 1)
        history.add(first)
        history.add(second)
        history.remove(hash: first.contentHash)
        XCTAssertEqual(history.items.map(\.contentHash), [second.contentHash])
    }

    // MARK: - Flavors

    func testHasRichFlavorsOnlyWhenRtfOrHtmlPresent() {
        let plain = text("plain", at: 0)
        let withRTF = text("rtf", rtf: Data([0x01]), at: 1)
        let withHTML = text("html", html: Data([0x02]), at: 2)
        let picture = image(bytes: 100, at: 3)

        XCTAssertFalse(plain.hasRichFlavors)
        XCTAssertTrue(withRTF.hasRichFlavors)
        XCTAssertTrue(withHTML.hasRichFlavors)
        XCTAssertFalse(picture.hasRichFlavors)
    }

    // MARK: - Preview Label

    func testWhitespaceOnlyPrefixGetsPlaceholderLabel() {
        let whitespacePrefix = String(repeating: "\n", count: 3000)
        let item = text(whitespacePrefix + "hello", at: 0)
        XCTAssertEqual(item.previewLabel, "(whitespace)")
    }

    func testPreviewLinesAreCollapsedAndLabelIsTheirJoin() {
        let item = text("  one   two \n\n \n three\t\n")
        XCTAssertEqual(item.previewLines, ["one two", "three"])
        XCTAssertEqual(item.previewLabel, item.previewLines.joined(separator: " "))
    }

    func testPreviewLabelCapCutsLinesAndLabelAtTheSameCharacter() {
        let line = String(repeating: "abcdefghi ", count: 6)
        let item = text(Array(repeating: line, count: 12).joined(separator: "\n"))
        XCTAssertEqual(item.previewLabel.count, 500)
        XCTAssertEqual(item.previewLabel, item.previewLines.joined(separator: " "))
    }

    func testWhitespaceOnlyTextHasOnePlaceholderLine() {
        let item = text("\n \n")
        XCTAssertEqual(item.previewLabel, "(whitespace)")
        XCTAssertEqual(item.previewLines, ["(whitespace)"])
    }

    // MARK: - SystemPasteboard

    func testSystemPasteboardSkipsFinderFileCopyIconAndAllowsPathnameCopy() throws {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let adapter = SystemPasteboard(pasteboard: pb)

        let iconTIFF = try makeBitmapData(width: 16, height: 16, format: .tiff)
        pb.clearContents()
        pb.setString("file:///tmp/Report.pdf", forType: .fileURL)
        pb.setString("Report.pdf", forType: .string)
        pb.setData(iconTIFF, forType: .tiff)

        XCTAssertNil(adapter.readCurrentItem(now: t0))

        // Finder's Option+Cmd+C ("Copy as Pathname") omits `.fileURL` and writes the path as `.string`.
        pb.clearContents()
        pb.setString("/tmp/Report.pdf", forType: .string)
        let pathnameItem = adapter.readCurrentItem(now: t0)
        XCTAssertEqual(pathnameItem, .text(plain: "/tmp/Report.pdf", copiedAt: t0))
    }

    func testSystemPasteboardReadsTiffImageAndEnforcesRawByteAndPixelLimits() throws {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let tiff = try makeBitmapData(width: 4, height: 3, format: .tiff)
        pb.clearContents()
        pb.setData(tiff, forType: .tiff)

        let normalAdapter = SystemPasteboard(pasteboard: pb)
        let decoded = try XCTUnwrap(normalAdapter.readCurrentItem(now: t0))
        if case .image(_, let pixelSize) = decoded.kind {
            XCTAssertEqual(pixelSize, CGSize(width: 4, height: 3))
        } else {
            XCTFail("expected image item")
        }

        // Pixel limit rejects a 4x3 (12 px) image without falling back to `.string`.
        pb.setString("should not fall back to text", forType: .string)
        let pixelCapped = SystemPasteboard(pasteboard: pb, maxImagePixels: 8)
        XCTAssertNil(pixelCapped.readCurrentItem(now: t0))

        // Raw TIFF byte limit rejects before transcoding.
        let byteCapped = SystemPasteboard(pasteboard: pb, maxRawTIFFBytes: 16)
        XCTAssertNil(byteCapped.readCurrentItem(now: t0))
    }

    func testSystemPasteboardRespectsOptOutMarkersAndRoundTripsWrites() throws {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let adapter = SystemPasteboard(pasteboard: pb)

        pb.clearContents()
        pb.setString("secret", forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        XCTAssertTrue(adapter.hasOptOutMarker)
        XCTAssertNil(adapter.readCurrentItem(now: t0))

        let rich = ClipboardItem.text(
            plain: "Hello",
            rtf: Data("{\\rtf1 Hello}".utf8),
            html: Data("<b>Hello</b>".utf8),
            copiedAt: t0
        )
        let richWriteCount = adapter.write(rich, withFormatting: true)
        XCTAssertEqual(adapter.changeCount, richWriteCount)
        XCTAssertEqual(adapter.readCurrentItem(now: t0), rich)

        _ = adapter.write(rich, withFormatting: false)
        XCTAssertEqual(adapter.readCurrentItem(now: t0), .text(plain: "Hello", copiedAt: t0))

        let png = try makeBitmapData(width: 5, height: 4, format: .png)
        let imageItem = ClipboardItem.image(png: png, pixelSize: CGSize(width: 5, height: 4), copiedAt: t0)
        _ = adapter.write(imageItem, withFormatting: false)
        XCTAssertEqual(adapter.readCurrentItem(now: t0)?.contentHash, imageItem.contentHash)
    }

    private func makeBitmapData(width: Int, height: Int, format: NSBitmapImageRep.FileType) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = try XCTUnwrap(context.makeImage())
        return try XCTUnwrap(NSBitmapImageRep(cgImage: cgImage).representation(using: format, properties: [:]))
    }
}
