import AppKit
import XCTest
@testable import Mysli

// Run with: just test-contract
// Or directly: TEST_RUNNER_MYSLI_CONTRACT_TESTS=1 xcodebuild -project Mysli.xcodeproj -scheme Mysli -only-testing:MysliTests/DictationPasteboardContractTests test
//
// Runs the same DictationPasteboardAccess contract against DictationTestPasteboard and real
// NativeDictationPasteboard backed by a unique named NSPasteboard. Never touches NSPasteboard.general.
@MainActor
final class DictationPasteboardContractTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        guard ProcessInfo.processInfo.environment["MYSLI_CONTRACT_TESTS"] == "1" else {
            throw XCTSkip("Opt-in macOS contract test. Run with `just test-contract`.")
        }
    }

    func testFakeDictationPasteboardMatchesContract() async throws {
        let fake = DictationTestPasteboard()
        try await assertPasteboardContract(
            board: fake,
            readOfferedText: {
                fake.read?()
                return fake.contents.first?[.string].flatMap { String(data: $0, encoding: .utf8) }
            },
            hasTransientMarker: {
                fake.contents.first?[.init("org.nspasteboard.TransientType")] != nil
            },
            label: "DictationTestPasteboard"
        )
    }

    func testRealNativeDictationPasteboardMatchesContract() async throws {
        let named = NSPasteboard(name: .init("mysli-pasteboard-contract-\(UUID().uuidString)"))
        defer { named.releaseGlobally() }
        let real = NativeDictationPasteboard(pasteboard: named)
        try await assertPasteboardContract(
            board: real,
            readOfferedText: {
                NSPasteboard(name: named.name).string(forType: .string)
            },
            hasTransientMarker: {
                SystemPasteboard(pasteboard: named).hasOptOutMarker
            },
            label: "NativeDictationPasteboard"
        )
    }

    // MARK: - Shared contract (runs identically on DictationTestPasteboard and NativeDictationPasteboard)

    private func assertPasteboardContract(board: any DictationPasteboardAccess,
                                          readOfferedText: () -> String?,
                                          hasTransientMarker: () -> Bool,
                                          label: String,
                                          file: StaticString = #filePath,
                                          line: UInt = #line) async throws {
        let customType = NSPasteboard.PasteboardType("io.mysli.contract.custom")
        let snapshot: DictationPasteSnapshot = [
            [.string: Data("synthetic".utf8), customType: Data([0, 255])],
            [.html: Data([4])],
        ]

        // 1. Multi-item replace increments changeCount and preserves exact representations.
        let beforeCount = board.changeCount
        let written = try board.replace(with: snapshot)
        XCTAssertTrue(written.succeeded, "\(label): replace must succeed", file: file, line: line)
        XCTAssertGreaterThan(written.changeCount, beforeCount, "\(label): replace must advance changeCount", file: file, line: line)
        XCTAssertEqual(board.changeCount, written.changeCount, "\(label): changeCount must match write result", file: file, line: line)

        let readBack = try board.items.map { item in
            try Dictionary(uniqueKeysWithValues: item.types.map { ($0, try XCTUnwrap(item.data(forType: $0))) })
        }
        XCTAssertEqual(readBack, snapshot, "\(label): items must round-trip all representations", file: file, line: line)

        // 2. offer(_:onRead:) writes with the transient marker and fires onRead without changing changeCount.
        let readGate = DictationTestGate<Void>()
        let offered = try board.offer("offered-text", onRead: { readGate.resume(()) })
        XCTAssertTrue(offered.succeeded, "\(label): offer must succeed", file: file, line: line)
        XCTAssertGreaterThan(offered.changeCount, written.changeCount, "\(label): offer must advance changeCount", file: file, line: line)
        XCTAssertEqual(board.changeCount, offered.changeCount, "\(label): changeCount must match offer result", file: file, line: line)
        XCTAssertTrue(hasTransientMarker(), "\(label): offer must carry the transient opt-out marker", file: file, line: line)
        XCTAssertEqual(readOfferedText(), "offered-text", "\(label): reading offered text must return it", file: file, line: line)
        await readGate.value()
        XCTAssertEqual(board.changeCount, offered.changeCount,
                       "\(label): fulfilling an offered read must not increment changeCount", file: file, line: line)

        // 3. Restoring the original snapshot preserves every item and byte.
        let restored = try board.replace(with: readBack)
        XCTAssertTrue(restored.succeeded, "\(label): restore must succeed", file: file, line: line)
        XCTAssertEqual(board.changeCount, restored.changeCount, file: file, line: line)
        let restoredItems = try board.items.map { item in
            try Dictionary(uniqueKeysWithValues: item.types.map { ($0, try XCTUnwrap(item.data(forType: $0))) })
        }
        XCTAssertEqual(restoredItems, snapshot, "\(label): restored items must match original snapshot", file: file, line: line)

        // 4. Replacing with an empty snapshot clears the pasteboard.
        let cleared = try board.replace(with: [])
        XCTAssertTrue(cleared.succeeded, "\(label): clearing with empty snapshot must succeed", file: file, line: line)
        XCTAssertEqual(board.changeCount, cleared.changeCount, file: file, line: line)
        XCTAssertTrue(try board.items.isEmpty, "\(label): items must be empty after empty replace", file: file, line: line)
    }
}
