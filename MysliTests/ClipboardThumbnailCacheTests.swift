import XCTest
@testable import Mysli

@MainActor
final class ClipboardThumbnailCacheTests: XCTestCase {
    private var decodes: HeldThumbnailDecodes!
    private var listed: Set<String> = []
    private var ready: [String] = []
    private var cache: ClipboardThumbnailCache!

    override func setUp() {
        super.setUp()
        decodes = HeldThumbnailDecodes()
        listed = []
        ready = []
        cache = ClipboardThumbnailCache(runDecode: decodes.run, isListed: { [unowned self] in listed.contains($0) })
        cache.onThumbnailReady = { [unowned self] in ready.append($0) }
    }

    func testDecodeThatEndsAfterRemoveAllFillsNothing() {
        let item = ClipboardItem.testImage(width: 4)
        listed = [item.contentHash]
        XCTAssertNil(cache.thumbnail(for: item))

        cache.removeAll()
        decodes.finish(0)

        XCTAssertTrue(ready.isEmpty)
        XCTAssertNil(cache.thumbnail(for: item))
        XCTAssertEqual(decodes.startedCount, 2, "the next opening decodes the thumbnail again")
    }

    func testDecodeForAnItemNoLongerListedFillsNothing() {
        let item = ClipboardItem.testImage(width: 4)
        XCTAssertNil(cache.thumbnail(for: item))

        decodes.finish(0)

        XCTAssertTrue(ready.isEmpty)
        XCTAssertNil(cache.thumbnail(for: item))
        XCTAssertEqual(decodes.startedCount, 2)
    }
}
