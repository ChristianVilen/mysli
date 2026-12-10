import XCTest
@testable import Mysli

final class ClipboardPreviewContentTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private let enUS = Locale(identifier: "en_US")

    func testPlainTextMetadataUsesSingularAndPluralCharacterCounts() {
        let one = ClipboardItem.text(plain: "x", copiedAt: t0)
        let onePreview = ClipboardPreviewContent(item: one, now: t0.addingTimeInterval(10), locale: enUS)
        XCTAssertEqual(onePreview.body, .text("x"))
        XCTAssertEqual(onePreview.metadata, "1 character · Just now")

        let many = ClipboardItem.text(plain: String(repeating: "a", count: 1_234), copiedAt: t0)
        let manyPreview = ClipboardPreviewContent(item: many, now: t0.addingTimeInterval(120), locale: enUS)
        XCTAssertEqual(manyPreview.metadata, "1,234 characters · 2m ago")
    }

    func testMultiLineRichTextIncludesFormattedAndLineCount() {
        let item = ClipboardItem.text(
            plain: "First line\nSecond line\nThird line\n",
            html: Data("<b>First</b>".utf8),
            copiedAt: t0
        )
        let preview = ClipboardPreviewContent(item: item, now: t0.addingTimeInterval(3_600), locale: enUS)

        XCTAssertEqual(preview.body, .text("First line\nSecond line\nThird line\n"))
        XCTAssertEqual(preview.metadata, "Formatted · 34 characters · 3 lines · 1h ago")
    }

    func testLongTextCapsPreviewBodyWhileKeepingFullCharacterCount() {
        let item = ClipboardItem.text(plain: "abcdefghijklmno", copiedAt: t0)
        let preview = ClipboardPreviewContent(item: item, now: t0, locale: enUS, maxCharacters: 10)

        XCTAssertEqual(preview.body, .text("abcdefghij\n…"))
        XCTAssertEqual(preview.metadata, "15 characters · Just now")
    }

    func testImagePreviewReportsDimensionsSizeAndTime() {
        let png = Data(repeating: 0xAA, count: 2_048)
        let item = ClipboardItem.image(png: png, pixelSize: CGSize(width: 1920, height: 1080), copiedAt: t0)
        let preview = ClipboardPreviewContent(item: item, now: t0.addingTimeInterval(300), locale: enUS)

        XCTAssertEqual(preview.body, .image)
        XCTAssertTrue(preview.metadata.hasPrefix("1920×1080 · "))
        XCTAssertTrue(preview.metadata.hasSuffix(" · 5m ago"))
    }

    func testRelativeTimeBoundaries() {
        XCTAssertEqual(ClipboardPreviewContent.relativeTime(from: t0, to: t0.addingTimeInterval(-5)), "Just now")
        XCTAssertEqual(ClipboardPreviewContent.relativeTime(from: t0, to: t0.addingTimeInterval(59)), "Just now")
        XCTAssertEqual(ClipboardPreviewContent.relativeTime(from: t0, to: t0.addingTimeInterval(60)), "1m ago")
        XCTAssertEqual(ClipboardPreviewContent.relativeTime(from: t0, to: t0.addingTimeInterval(3_599)), "59m ago")
        XCTAssertEqual(ClipboardPreviewContent.relativeTime(from: t0, to: t0.addingTimeInterval(3_600)), "1h ago")
        XCTAssertEqual(ClipboardPreviewContent.relativeTime(from: t0, to: t0.addingTimeInterval(86_399)), "23h ago")
        XCTAssertEqual(ClipboardPreviewContent.relativeTime(from: t0, to: t0.addingTimeInterval(86_400)), "1d ago")
    }
}
