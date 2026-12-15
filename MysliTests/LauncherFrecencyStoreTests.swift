import XCTest
@testable import Mysli

final class LauncherFrecencyStoreTests: XCTestCase {
    private var tempDir: URL!
    private var historyURL: URL!
    private var currentTime: Date!
    private var createdStores: [LauncherFrecencyStore] = []

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mysli-launcher-frecency-\(UUID().uuidString)", isDirectory: true)
        historyURL = tempDir.appendingPathComponent("nested/launcher-history.json", isDirectory: false)
        currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        createdStores = []
    }

    override func tearDown() {
        for store in createdStores {
            store.flush()
        }
        createdStores = []
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        historyURL = nil
        currentTime = nil
        super.tearDown()
    }

    private func makeStore() -> LauncherFrecencyStore {
        let store = LauncherFrecencyStore(fileURL: historyURL, now: { [unowned self] in self.currentTime })
        createdStores.append(store)
        return store
    }

    // MARK: - Default Path & No-Write-On-Read

    func testDefaultFileURLUsesAppName() {
        let mysliURL = LauncherFrecencyStore.defaultFileURL(appName: "Mysli")
        let rcURL = LauncherFrecencyStore.defaultFileURL(appName: "Mysli RC")

        XCTAssertEqual(mysliURL.lastPathComponent, "launcher-history.json")
        XCTAssertEqual(mysliURL.deletingLastPathComponent().lastPathComponent, "Mysli")
        XCTAssertEqual(rcURL.deletingLastPathComponent().lastPathComponent, "Mysli RC")
        XCTAssertNotEqual(mysliURL, rcURL)
    }

    func testInitAndReadsNeverWriteToDisk() {
        let store = makeStore()
        XCTAssertEqual(store.frecencyBoost(for: "com.apple.Safari", query: "saf"), 0)
        XCTAssertEqual(store.topItemIDs(for: .app, limit: 5), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.path))
    }

    // MARK: - Persistence Round-Trip & Clear

    func testRecordPickPersistsAtomicallyAndReloads() {
        let store = makeStore()
        store.recordPick(itemID: "com.apple.Safari", kind: .app, rawQuery: "Saf")
        store.recordPick(itemID: "com.apple.Safari", kind: .app, rawQuery: "Saf")
        store.recordPick(itemID: "com.apple.Terminal", kind: .app, rawQuery: "t")
        store.flush()

        XCTAssertTrue(FileManager.default.fileExists(atPath: historyURL.path))

        let reloaded = makeStore()
        XCTAssertEqual(
            reloaded.frecencyBoost(for: "com.apple.Safari", query: "saf"),
            store.frecencyBoost(for: "com.apple.Safari", query: "saf"),
            accuracy: 1e-9
        )
        XCTAssertEqual(reloaded.topItemIDs(for: .app, limit: 5), ["com.apple.Safari", "com.apple.Terminal"])
    }

    func testClearEmptiesMemoryAndRemovesFileFromDisk() {
        let store = makeStore()
        store.recordPick(itemID: "com.apple.Safari", kind: .app, rawQuery: "s")
        store.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: historyURL.path))

        store.clear()
        XCTAssertEqual(store.frecencyBoost(for: "com.apple.Safari", query: "s"), 0)
        XCTAssertEqual(store.topItemIDs(for: .app, limit: 10), [])
        store.flush()

        XCTAssertFalse(FileManager.default.fileExists(atPath: historyURL.path))

        // Calling clear again when absent is a safe no-op.
        store.clear()
        store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyURL.path))
    }

    // MARK: - Decay With Injected Clock

    func testFrecencyAndPrefixBoostDecayOverTime() {
        let store = makeStore()
        store.recordPick(itemID: "com.apple.Safari", kind: .app, rawQuery: "saf")

        let initialGeneral = store.frecencyBoost(for: "com.apple.Safari", query: "")
        let initialWithPrefix = store.frecencyBoost(for: "com.apple.Safari", query: "saf")
        XCTAssertGreaterThan(initialGeneral, 0)
        XCTAssertGreaterThan(initialWithPrefix, initialGeneral)

        // Advance one half-life (14 days): decayed score drops from 1.0 to 0.5.
        currentTime = currentTime.addingTimeInterval(LauncherFrecencyStore.halfLifeSeconds)
        let afterHalfLifeGeneral = store.frecencyBoost(for: "com.apple.Safari", query: "")
        let afterHalfLifePrefix = store.frecencyBoost(for: "com.apple.Safari", query: "saf")

        XCTAssertLessThan(afterHalfLifeGeneral, initialGeneral)
        XCTAssertLessThan(afterHalfLifePrefix, initialWithPrefix)
        XCTAssertGreaterThan(afterHalfLifeGeneral, 0)
        XCTAssertGreaterThan(afterHalfLifePrefix, afterHalfLifeGeneral)

        // A fresh pick for another app now beats the decayed older pick.
        store.recordPick(itemID: "com.apple.Mail", kind: .app, rawQuery: "m")
        XCTAssertEqual(store.topItemIDs(for: .app, limit: 2), ["com.apple.Mail", "com.apple.Safari"])
    }

    func testBackwardClockSkewDoesNotProduceInvalidBoost() {
        let store = makeStore()
        store.recordPick(itemID: "com.apple.Safari", kind: .app, rawQuery: "s")
        let atPick = store.frecencyBoost(for: "com.apple.Safari", query: "s")

        currentTime = currentTime.addingTimeInterval(-3600)
        let earlier = store.frecencyBoost(for: "com.apple.Safari", query: "s")
        XCTAssertTrue(earlier.isFinite)
        XCTAssertEqual(earlier, atPick, accuracy: 1e-9)
    }

    // MARK: - Short-Prefix Learning & Privacy Policy Gate

    func testAllowedKindsLearnFolded1To3CharPrefixesOnly() throws {
        let store = makeStore()
        store.recordPick(itemID: "com.apple.Safari", kind: .app, rawQuery: "Ä")
        store.recordPick(itemID: "com.apple.Appearance-Settings.extension", kind: .systemSetting, rawQuery: "Öl")
        store.recordPick(itemID: "mysli.keepAwake", kind: .mysliAction, rawQuery: "Awk")
        store.recordPick(itemID: "🚀", kind: .emoji, rawQuery: "roc")
        // 4-char query and empty/whitespace queries must NOT create prefix entries.
        store.recordPick(itemID: "com.apple.Notes", kind: .app, rawQuery: "Note")
        store.recordPick(itemID: "com.apple.Mail", kind: .app, rawQuery: "")
        store.recordPick(itemID: "com.apple.Music", kind: .app, rawQuery: "   ")

        // Accented/uppercase queries match folded ASCII prefix keys.
        XCTAssertGreaterThan(
            store.frecencyBoost(for: "com.apple.Safari", query: "a"),
            store.frecencyBoost(for: "com.apple.Safari", query: "")
        )
        XCTAssertGreaterThan(
            store.frecencyBoost(for: "com.apple.Appearance-Settings.extension", query: "ol"),
            store.frecencyBoost(for: "com.apple.Appearance-Settings.extension", query: "")
        )
        XCTAssertGreaterThan(
            store.frecencyBoost(for: "mysli.keepAwake", query: "awk"),
            store.frecencyBoost(for: "mysli.keepAwake", query: "")
        )
        XCTAssertGreaterThan(
            store.frecencyBoost(for: "🚀", query: "ROC"),
            store.frecencyBoost(for: "🚀", query: "")
        )

        // 4-char query updates item frecency, not prefix boost.
        XCTAssertGreaterThan(store.frecencyBoost(for: "com.apple.Notes", query: ""), 0)
        XCTAssertEqual(
            store.frecencyBoost(for: "com.apple.Notes", query: "note"),
            store.frecencyBoost(for: "com.apple.Notes", query: ""),
            accuracy: 1e-9
        )

        // Inspect on-disk JSON to verify only folded 1...3 char keys exist (never raw "Ä"/"Öl"/"Awk"/"Note").
        store.flush()
        let data = try Data(contentsOf: historyURL)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let prefixes = try XCTUnwrap(json["prefixes"] as? [String: Any])
        XCTAssertEqual(Set(prefixes.keys), ["a", "ol", "awk", "roc"])
    }

    func testMeetingsAndFilesNeverWritePrefixEntries() throws {
        let store = makeStore()
        store.recordPick(itemID: "2026-12-15_10-00-board-review", kind: .meeting, rawQuery: "boa")
        store.recordPick(itemID: "2026-12-15_10-00-board-review", kind: .meeting, rawQuery: "b")
        store.recordPick(itemID: "/Users/example/Documents/salary.pdf", kind: .file, rawQuery: "sal")
        store.recordPick(itemID: "/Users/example/Documents/salary.pdf", kind: .file, rawQuery: "s")

        // Item frecency still updates for meetings and files...
        let meetingGeneral = store.frecencyBoost(for: "2026-12-15_10-00-board-review", query: "")
        let fileGeneral = store.frecencyBoost(for: "/Users/example/Documents/salary.pdf", query: "")
        XCTAssertGreaterThan(meetingGeneral, 0)
        XCTAssertGreaterThan(fileGeneral, 0)

        // ...but short-prefix boost is strictly zero (identical to empty query).
        XCTAssertEqual(
            store.frecencyBoost(for: "2026-12-15_10-00-board-review", query: "boa"),
            meetingGeneral,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            store.frecencyBoost(for: "/Users/example/Documents/salary.pdf", query: "sal"),
            fileGeneral,
            accuracy: 1e-9
        )

        // Verify the JSON on disk has zero prefix entries.
        store.flush()
        let data = try Data(contentsOf: historyURL)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let prefixes = try XCTUnwrap(json["prefixes"] as? [String: Any])
        XCTAssertTrue(prefixes.isEmpty, "Meetings and files must never persist short-prefix entries")
    }

    func testPrefixBucketIsBoundedToMaxEntries() throws {
        let store = makeStore()
        // Advance time by 1 day per app so each newer app has strictly higher decayed score,
        // keeping disk writes low (<10) so the test stays well under the 0.1 s budget.
        for index in 1...7 {
            currentTime = currentTime.addingTimeInterval(24 * 60 * 60)
            store.recordPick(itemID: "app.\(index)", kind: .app, rawQuery: "s")
        }
        // Pick app.7 once more so it cleanly outranks earlier entries.
        store.recordPick(itemID: "app.7", kind: .app, rawQuery: "s")
        store.flush()

        let data = try Data(contentsOf: historyURL)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let prefixes = try XCTUnwrap(json["prefixes"] as? [String: [[String: Any]]])
        let bucket = try XCTUnwrap(prefixes["s"])
        XCTAssertEqual(bucket.count, LauncherFrecencyStore.maxEntriesPerPrefix)

        let retainedIDs = bucket.compactMap { $0["itemID"] as? String }
        XCTAssertEqual(retainedIDs, ["app.7", "app.6", "app.5", "app.4", "app.3"])
    }

    // MARK: - Top Items Ordering

    func testTopItemIDsFiltersByKindAndRespectsLimit() {
        let store = makeStore()
        store.recordPick(itemID: "🔥", kind: .emoji, rawQuery: "fir")
        store.recordPick(itemID: "🚀", kind: .emoji, rawQuery: "roc")
        store.recordPick(itemID: "🚀", kind: .emoji, rawQuery: "roc")
        store.recordPick(itemID: "✅", kind: .emoji, rawQuery: "che")
        store.recordPick(itemID: "✅", kind: .emoji, rawQuery: "che")
        store.recordPick(itemID: "✅", kind: .emoji, rawQuery: "che")
        store.recordPick(itemID: "com.apple.Safari", kind: .app, rawQuery: "s")
        store.recordPick(itemID: "2026-12-15_10-00", kind: .meeting, rawQuery: "sta")

        XCTAssertEqual(store.topItemIDs(for: .emoji, limit: 10), ["✅", "🚀", "🔥"])
        XCTAssertEqual(store.topItemIDs(for: .emoji, limit: 2), ["✅", "🚀"])
        XCTAssertEqual(store.topItemIDs(for: .emoji, limit: 0), [])
        XCTAssertEqual(store.topItemIDs(for: .app, limit: 10), ["com.apple.Safari"])
    }

    // MARK: - Corrupt & Tampered JSON Recovery

    func testCorruptJSONFailsClosedWithoutCrashingOrOverwriting() throws {
        try FileManager.default.createDirectory(
            at: historyURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let garbage = Data("{ not valid json !!!".utf8)
        try garbage.write(to: historyURL)

        let store = makeStore()
        XCTAssertEqual(store.frecencyBoost(for: "com.apple.Safari", query: "s"), 0)
        XCTAssertEqual(store.topItemIDs(for: .app, limit: 5), [])

        // Loading corrupt data must never write/modify disk until an explicit user pick.
        XCTAssertEqual(try Data(contentsOf: historyURL), garbage)

        // A subsequent user pick cleanly recovers and persists valid history.
        store.recordPick(itemID: "com.apple.Safari", kind: .app, rawQuery: "s")
        store.flush()
        let reloaded = makeStore()
        XCTAssertEqual(reloaded.topItemIDs(for: .app, limit: 5), ["com.apple.Safari"])
    }

    func testUnsupportedVersionFailsClosed() throws {
        try FileManager.default.createDirectory(
            at: historyURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let futurePayload = Data(#"{"version":999,"items":{},"prefixes":{}}"#.utf8)
        try futurePayload.write(to: historyURL)

        let store = makeStore()
        XCTAssertEqual(store.topItemIDs(for: .app, limit: 5), [])
    }

    func testLoadSanitizesDisallowedPrefixEntriesFromDisk() throws {
        try FileManager.default.createDirectory(
            at: historyURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let tampered = Data(
            """
            {
              "version": 1,
              "items": {
                "meeting-secret": { "kind": "meeting", "score": 3.0, "lastUsedAt": 1700000000 }
              },
              "prefixes": {
                "sec": [{ "itemID": "meeting-secret", "score": 5.0, "lastUsedAt": 1700000000 }]
              }
            }
            """.utf8
        )
        try tampered.write(to: historyURL)

        let store = makeStore()
        let base = store.frecencyBoost(for: "meeting-secret", query: "")
        let withPrefix = store.frecencyBoost(for: "meeting-secret", query: "sec")
        XCTAssertGreaterThan(base, 0)
        XCTAssertEqual(withPrefix, base, accuracy: 1e-9)
    }

    // MARK: - Regression Tests (B5, B2, C8)

    func testSiblingPicksDoNotDoubleDecayUntouchedPrefixEntries() {
        let store = makeStore()
        store.recordPick(itemID: "com.example.Alpha", kind: .app, rawQuery: "s")

        // Advance exactly one half-life (14 days): Alpha's decayed score is 0.5 for both item and prefix.
        currentTime = currentTime.addingTimeInterval(LauncherFrecencyStore.halfLifeSeconds)
        let expectedAlphaBoost = log2(1.5) * 10.0 + log2(1.5) * 20.0
        XCTAssertEqual(store.frecencyBoost(for: "com.example.Alpha", query: "s"), expectedAlphaBoost, accuracy: 1e-9)

        // Pick a sibling item 5 times under the same prefix on day 14.
        for _ in 0..<5 {
            store.recordPick(itemID: "com.example.Beta", kind: .app, rawQuery: "s")
        }

        // Alpha must retain exact 1-half-life decay (never re-decayed on each sibling pick).
        XCTAssertEqual(store.frecencyBoost(for: "com.example.Alpha", query: "s"), expectedAlphaBoost, accuracy: 1e-9)

        // Same after persisting and reloading from disk.
        store.flush()
        let reloaded = makeStore()
        XCTAssertEqual(reloaded.frecencyBoost(for: "com.example.Alpha", query: "s"), expectedAlphaBoost, accuracy: 1e-9)
    }

    func testOrphanedPrefixEntryFailsClosedAndIsPrunedOnSanitize() throws {
        try FileManager.default.createDirectory(
            at: historyURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let tampered = Data(
            """
            {
              "version": 1,
              "items": {},
              "prefixes": {
                "sec": [{ "itemID": "ghost-meeting-id", "score": 5.0, "lastUsedAt": 1700000000 }]
              }
            }
            """.utf8
        )
        try tampered.write(to: historyURL)

        let store = makeStore()
        XCTAssertEqual(store.frecencyBoost(for: "ghost-meeting-id", query: "sec"), 0)
        XCTAssertEqual(store.boostLookup(for: "sec").boost(for: "ghost-meeting-id"), 0)

        // Trigger a clean write and confirm the orphaned prefix entry was pruned during sanitize.
        store.recordPick(itemID: "com.apple.Safari", kind: .app, rawQuery: "saf")
        store.flush()
        let data = try Data(contentsOf: historyURL)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let prefixes = try XCTUnwrap(json["prefixes"] as? [String: Any])
        XCTAssertNil(prefixes["sec"])
        XCTAssertNotNil(prefixes["saf"])
    }

    func testZeroByteHistoryFileLoadsCleanlyAsEmpty() throws {
        try FileManager.default.createDirectory(
            at: historyURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data().write(to: historyURL)

        let store = makeStore()
        XCTAssertEqual(store.frecencyBoost(for: "com.apple.Safari", query: "s"), 0)
        XCTAssertEqual(store.topItemIDs(for: .app, limit: 5), [])

        store.recordPick(itemID: "com.apple.Safari", kind: .app, rawQuery: "s")
        store.flush()
        let reloaded = makeStore()
        XCTAssertEqual(reloaded.topItemIDs(for: .app, limit: 5), ["com.apple.Safari"])
    }

    func testBoostLookupMatchesFrecencyBoostAcrossQueriesAndKinds() {
        let store = makeStore()
        store.recordPick(itemID: "com.apple.Safari", kind: .app, rawQuery: "Ä")
        store.recordPick(itemID: "com.apple.Safari", kind: .app, rawQuery: "saf")
        store.recordPick(itemID: "mysli.keepAwake", kind: .mysliAction, rawQuery: "awk")
        store.recordPick(itemID: "meeting-1", kind: .meeting, rawQuery: "saf")
        store.recordPick(itemID: "/tmp/file.pdf", kind: .file, rawQuery: "saf")

        let itemIDs = [
            "com.apple.Safari",
            "mysli.keepAwake",
            "meeting-1",
            "/tmp/file.pdf",
            "unknown.item",
        ]
        let queries = ["", "a", "Ä", "saf", "SAF", "awk", "safari"]

        for query in queries {
            let lookup = store.boostLookup(for: query)
            for id in itemIDs {
                XCTAssertEqual(
                    lookup.boost(for: id),
                    store.frecencyBoost(for: id, query: query),
                    accuracy: 1e-12,
                    "Mismatch for query='\(query)' item='\(id)'"
                )
            }
        }
    }
}
