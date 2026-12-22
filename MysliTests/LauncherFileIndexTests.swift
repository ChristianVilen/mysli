import Cocoa
import CoreServices
import os
import XCTest
@testable import Mysli

/// Fake of `SystemFSEventsWatcher` (`LauncherFileWatching`).
/// Contract checked against real `SystemFSEventsWatcher` in `FileWatcherContractTests` (real run).
final class FakeFileWatcher: LauncherFileWatching {
    private struct State: Sendable {
        var isStarted = false
        var startCount = 0
        var stopCount = 0
        var roots: [URL] = []
        var onEvents: (@Sendable ([LauncherFileEvent]) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var isStarted: Bool { lock.withLock { $0.isStarted } }
    var startCount: Int { lock.withLock { $0.startCount } }
    var stopCount: Int { lock.withLock { $0.stopCount } }

    func start(roots: [URL], onEvents: @escaping @Sendable ([LauncherFileEvent]) -> Void) -> Bool {
        lock.withLock { state in
            state.isStarted = false
            state.roots = []
            state.onEvents = nil
            guard !roots.isEmpty else { return false }
            state.isStarted = true
            state.startCount += 1
            state.roots = roots
            state.onEvents = onEvents
            return true
        }
    }

    func stop() {
        lock.withLock { state in
            state.isStarted = false
            state.stopCount += 1
            state.onEvents = nil
        }
    }

    func emit(_ events: [LauncherFileEvent]) {
        let handler = lock.withLock { $0.onEvents }
        handler?(events)
    }
}

final class LauncherFileIndexTests: XCTestCase {
    private var tempDir: URL!
    private var meetingsDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LauncherFileIndexTests-\(UUID().uuidString)", isDirectory: true)
        meetingsDir = tempDir.appendingPathComponent("meetings", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    // MARK: - Helpers

    @discardableResult
    private func createDir(_ relativePath: String) throws -> URL {
        let url = tempDir.appendingPathComponent(relativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func createFile(
        _ relativePath: String,
        content: String = "hello",
        modifiedAt: Date? = nil
    ) throws -> URL {
        let url = tempDir.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        if let modifiedAt {
            try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        }
        return url
    }

    private func makeIndex(
        excludedFolder: URL? = nil,
        watcher: FakeFileWatcher = FakeFileWatcher(),
        now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_765_900_000) }
    ) -> (LauncherFileIndex, FakeFileWatcher) {
        let index = LauncherFileIndex(
            roots: [tempDir],
            excludedFolder: excludedFolder ?? meetingsDir,
            watcher: watcher,
            homeDirectory: tempDir,
            now: now
        )
        return (index, watcher)
    }

    // MARK: - 1. Crawl Accuracy, Exclusions & Package Leaf Stopping

    func testCrawlAccuracyExcludesHiddenNoiseAndStopsAtPackages() async throws {
        let mtime = Date(timeIntervalSince1970: 1_765_000_000)
        try createFile("notes.txt", content: "1234567890", modifiedAt: mtime)
        try createFile("work/mysli/docs/launcher.md", content: "design doc", modifiedAt: mtime)
        // Packages: indexed by name, internal files NOT indexed
        try createFile("Apps/Demo.app/Contents/Info.plist", content: "plist")
        try createFile("work/App.xcodeproj/project.pbxproj", content: "pbx")
        // Hidden files & directories: skipped
        try createFile(".env", content: "SECRET=1")
        try createFile(".git/config", content: "git")
        try createFile("work/.hidden-dir/inside.txt", content: "hidden")
        // Noisy directories: skipped
        try createFile("work/node_modules/pkg/index.js", content: "js")
        try createFile("Library/Preferences/com.example.plist", content: "pref")

        let (index, _) = makeIndex()
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        let state = await index.state()
        if case .ready(let count) = state {
            // notes.txt, work, mysli, docs, launcher.md, Apps, Demo.app, App.xcodeproj = 8 entries
            XCTAssertEqual(count, 8)
        } else {
            XCTFail("Expected ready state, got \(state)")
        }

        let notesHits = await index.search(query: "notes.txt", limit: 10)
        XCTAssertEqual(notesHits.count, 1)
        let notes = try XCTUnwrap(notesHits.first?.file)
        XCTAssertEqual(notes.name, "notes.txt")
        XCTAssertEqual(notes.parentPath, "~")
        XCTAssertFalse(notes.isDirectory)
        XCTAssertFalse(notes.isDataless)
        XCTAssertEqual(notes.size, 10)
        XCTAssertEqual(notes.modifiedAt?.timeIntervalSince1970, mtime.timeIntervalSince1970)

        let docHits = await index.search(query: "launcher.md", limit: 10)
        XCTAssertEqual(docHits.first?.file.parentPath, "~/work/mysli/docs")

        // Packages themselves are indexed, internal contents are not
        let demoAppHits = await index.search(query: "Demo.app", limit: 10)
        XCTAssertEqual(demoAppHits.map(\.file.name), ["Demo.app"])
        let xcodeProjHits = await index.search(query: "App.xcodeproj", limit: 10)
        XCTAssertEqual(xcodeProjHits.map(\.file.name), ["App.xcodeproj"])

        let plistHits = await index.search(query: "Info.plist", limit: 10)
        XCTAssertTrue(plistHits.isEmpty)
        let pbxHits = await index.search(query: "project.pbxproj", limit: 10)
        XCTAssertTrue(pbxHits.isEmpty)

        // Hidden & noisy entries excluded
        let envHits = await index.search(query: "env", limit: 10)
        XCTAssertTrue(envHits.isEmpty)
        let jsHits = await index.search(query: "index.js", limit: 10)
        XCTAssertTrue(jsHits.isEmpty)
        let prefHits = await index.search(query: "com.example", limit: 10)
        XCTAssertTrue(prefHits.isEmpty)
        let hiddenInside = await index.search(query: "inside.txt", limit: 10)
        XCTAssertTrue(hiddenInside.isEmpty)
    }

    // MARK: - 2. Meetings Folder Exclusion & Dynamic Update

    func testMeetingsFolderExcludedInitiallyAndOnDynamicUpdate() async throws {
        try createFile("meetings/2026-12-15-board-sync/summary.md", content: "secret")
        let altMeetings = try createDir("private-syncs")
        try createFile("private-syncs/2026-12-16-roadmap/notes.md", content: "roadmap")
        try createFile("public/roadmap.md", content: "public")

        let (index, _) = makeIndex(excludedFolder: meetingsDir)
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        // Initial meetings folder and its descendants must not appear
        let meetingsDirHits = await index.search(query: "meetings", limit: 10)
        XCTAssertTrue(meetingsDirHits.isEmpty)
        let secretSummary = await index.search(query: "summary.md", limit: 10)
        XCTAssertTrue(secretSummary.isEmpty)

        // Alternate folder is initially indexed
        let beforeUpdate = await index.search(query: "notes.md", limit: 10)
        XCTAssertEqual(beforeUpdate.map(\.file.name), ["notes.md"])

        // Dynamically changing Settings.meetingsFolder immediately excludes it and prunes existing entries
        index.updateExcludedFolder(altMeetings)
        let afterUpdateNotes = await index.search(query: "notes.md", limit: 10)
        XCTAssertTrue(afterUpdateNotes.isEmpty)
        let afterUpdateFolder = await index.search(query: "private-syncs", limit: 10)
        XCTAssertTrue(afterUpdateFolder.isEmpty)
        let publicStillPresent = await index.search(query: "roadmap.md", limit: 10)
        XCTAssertEqual(publicStillPresent.map(\.file.name), ["roadmap.md"])
    }

    // MARK: - 3. Unicode NFD/NFC & Finnish Diacritics

    func testUnicodeDiacriticsAndNFDMatchWithAccurateUTF16Ranges() async throws {
        // Write NFD filename (as macOS filesystems often store accented characters)
        let nfdName = "Päätös.pdf".decomposedStringWithCanonicalMapping
        try createFile("docs/\(nfdName)", content: "finnish")

        let (index, _) = makeIndex()
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        let asciiHits = await index.search(query: "paatos", limit: 10)
        XCTAssertEqual(asciiHits.count, 1)
        let asciiMatch = try XCTUnwrap(asciiHits.first)
        XCTAssertEqual(asciiMatch.file.name.precomposedStringWithCanonicalMapping, "Päätös.pdf")
        XCTAssertFalse(asciiMatch.matchedUTF16Ranges.isEmpty)
        let nsName = asciiMatch.file.name as NSString
        let highlighted = asciiMatch.matchedUTF16Ranges.map { nsName.substring(with: $0) }.joined()
        XCTAssertEqual(highlighted.precomposedStringWithCanonicalMapping, "Päätös")

        let diacriticHits = await index.search(query: "päätös", limit: 10)
        XCTAssertEqual(diacriticHits.count, 1)
        XCTAssertEqual(diacriticHits.first?.matchedUTF16Ranges, asciiMatch.matchedUTF16Ranges)
    }

    // MARK: - 4. Single-Token Filename Bound vs Path & Multi-Word Queries

    func testSingleTokenFilenameOnlyVersusPathAndMultiWordQueries() async throws {
        try createFile("work/mysli/docs/launcher.md", content: "spec")
        try createFile("work/mysli/README.md", content: "readme")
        try createFile("archive/other.txt", content: "other")

        let (index, _) = makeIndex()
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        // Single-token "docs" matches the "docs" folder itself, NOT "launcher.md" via parent path
        let singleToken = await index.search(query: "docs", limit: 10)
        XCTAssertEqual(singleToken.map(\.file.name), ["docs"])

        // Slash path query "docs/launcher" matches launcher.md under docs and highlights leaf name
        let slashHits = await index.search(query: "docs/launcher", limit: 10)
        XCTAssertEqual(slashHits.map(\.file.name), ["launcher.md"])
        let slashMatch = try XCTUnwrap(slashHits.first)
        let slashHighlight = slashMatch.matchedUTF16Ranges.map { (slashMatch.file.name as NSString).substring(with: $0) }.joined()
        XCTAssertEqual(slashHighlight, "launcher")

        // Multi-word query "mysli launcher" matches launcher.md via ancestor + filename
        let multiWordHits = await index.search(query: "mysli launcher", limit: 10)
        XCTAssertEqual(multiWordHits.map(\.file.name), ["launcher.md"])
        XCTAssertFalse(multiWordHits.first?.matchedUTF16Ranges.isEmpty ?? true)
    }

    // MARK: - 5. FSEvents Incremental Updates & Full-Recrawl Flags

    func testFSEventsCreateDeleteRenameMustScanAndFullRecrawlFlags() async throws {
        let alphaURL = try createFile("alpha-dir/alpha.txt", content: "v1")
        let (index, watcher) = makeIndex()
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        XCTAssertTrue(watcher.isStarted)

        // File create
        let betaURL = try createFile("alpha-dir/beta.txt", content: "new")
        watcher.emit([LauncherFileEvent(path: betaURL.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated))])
        let created = await index.search(query: "beta.txt", limit: 10)
        XCTAssertEqual(created.map(\.file.name), ["beta.txt"])

        // File delete (tombstone)
        try FileManager.default.removeItem(at: alphaURL)
        watcher.emit([LauncherFileEvent(path: alphaURL.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved))])
        let deleted = await index.search(query: "alpha.txt", limit: 10)
        XCTAssertTrue(deleted.isEmpty)

        // Folder rename (offloads recursive crawl off actor)
        let oldFolder = tempDir.appendingPathComponent("alpha-dir", isDirectory: true)
        let newFolder = tempDir.appendingPathComponent("omega-dir", isDirectory: true)
        try FileManager.default.moveItem(at: oldFolder, to: newFolder)
        watcher.emit([
            LauncherFileEvent(path: oldFolder.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)),
            LauncherFileEvent(path: newFolder.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)),
        ])
        await index.waitForCurrentCrawl()
        let renamedHits = await index.search(query: "omega-dir/beta", limit: 10)
        XCTAssertEqual(renamedHits.map(\.file.name), ["beta.txt"])
        let oldPathHits = await index.search(query: "alpha-dir/beta", limit: 10)
        XCTAssertTrue(oldPathHits.isEmpty)

        // MustScanSubDirs on subdirectory (offloads recursive crawl off actor)
        try createFile("omega-dir/deep/gamma.txt", content: "deep")
        watcher.emit([LauncherFileEvent(path: newFolder.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs))])
        await index.waitForCurrentCrawl()
        let mustScanHits = await index.search(query: "gamma.txt", limit: 10)
        XCTAssertEqual(mustScanHits.map(\.file.name), ["gamma.txt"])

        // Events inside excluded meetings folder are ignored
        let secretFile = try createFile("meetings/new-meeting/transcript.md", content: "private")
        watcher.emit([LauncherFileEvent(path: secretFile.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated))])
        let secretHits = await index.search(query: "transcript.md", limit: 10)
        XCTAssertTrue(secretHits.isEmpty)

        // KernelDropped triggers full background recrawl
        try createFile("after-drop.txt", content: "dropped")
        watcher.emit([LauncherFileEvent(path: tempDir.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped))])
        await index.waitForCurrentCrawl()
        let droppedHits = await index.search(query: "after-drop.txt", limit: 10)
        XCTAssertEqual(droppedHits.map(\.file.name), ["after-drop.txt"])

        // RootChanged triggers full background recrawl
        try createFile("after-root-change.txt", content: "root")
        watcher.emit([LauncherFileEvent(path: tempDir.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged))])
        await index.waitForCurrentCrawl()
        let rootChangedHits = await index.search(query: "after-root-change.txt", limit: 10)
        XCTAssertEqual(rootChangedHits.map(\.file.name), ["after-root-change.txt"])
    }

    // MARK: - 6. Recent Files & Frecency Precedence

    func testRecentFilesOrdersValidFrecencyFirstAndSkipsMissingOrExcluded() async throws {
        let oldest = try createFile("a-oldest.txt", modifiedAt: Date(timeIntervalSince1970: 1_700_000_100))
        let middle = try createFile("b-middle.txt", modifiedAt: Date(timeIntervalSince1970: 1_700_000_200))
        let newest = try createFile("c-newest.txt", modifiedAt: Date(timeIntervalSince1970: 1_700_000_300))
        let excluded = try createFile("meetings/secret.txt", modifiedAt: Date(timeIntervalSince1970: 1_700_000_999))
        let missingPath = tempDir.appendingPathComponent("does-not-exist.txt").path

        let (index, _) = makeIndex()
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        let recents = await index.recentFiles(
            frecencyPaths: [missingPath, excluded.path, oldest.path],
            limit: 3
        )
        XCTAssertEqual(recents.map(\.url), [oldest, newest, middle])
    }

    // MARK: - 7. Stop Releases Watcher & In-Memory Tree

    func testStopStopsWatcherAndClearsInMemoryEntries() async throws {
        try createFile("report.pdf", content: "pdf")
        let (index, watcher) = makeIndex()
        index.start()
        await index.waitForCurrentCrawl()

        let before = await index.search(query: "report", limit: 10)
        XCTAssertEqual(before.count, 1)

        index.stop()
        XCTAssertFalse(watcher.isStarted)
        XCTAssertEqual(watcher.stopCount, 1)

        let stateAfterStop = await index.state()
        XCTAssertEqual(stateAfterStop, .idle)
        let after = await index.search(query: "report", limit: 10)
        XCTAssertTrue(after.isEmpty)
    }

    // MARK: - 8. SF_DATALESS Guards in Thumbnail Loader & Content Loader

    @MainActor
    func testThumbnailLoaderNeverInvokesGeneratorForDatalessFile() async {
        let checkCount = OSAllocatedUnfairLock(initialState: 0)
        let generateCount = OSAllocatedUnfairLock(initialState: 0)

        let loader = SystemFileThumbnailLoader(
            isDatalessOnDisk: { _ in
                checkCount.withLock { $0 += 1 }
                return false
            },
            generateThumbnail: { _, _, _, completion in
                generateCount.withLock { $0 += 1 }
                completion(nil)
                return NSObject()
            },
            cancelThumbnail: { _ in }
        )

        let datalessFile = LauncherFileMetadata(
            url: tempDir.appendingPathComponent("cloud.pdf"),
            name: "cloud.pdf",
            parentPath: "~",
            isDirectory: false,
            isDataless: true,
            size: 1024,
            modifiedAt: nil
        )

        var received: LauncherFileThumbnailResult?
        let token = loader.loadThumbnail(for: datalessFile, size: CGSize(width: 64, height: 64), scale: 2) { result in
            received = result
        }
        XCTAssertNil(token)
        XCTAssertEqual(received, .placeholder)
        XCTAssertEqual(checkCount.withLock { $0 }, 0)
        XCTAssertEqual(generateCount.withLock { $0 }, 0)

        // Also guard files evicted after indexing (isDataless == false in metadata, true on disk via lstat)
        let evictedLoader = SystemFileThumbnailLoader(
            isDatalessOnDisk: { _ in
                checkCount.withLock { $0 += 1 }
                return true
            },
            generateThumbnail: { _, _, _, completion in
                generateCount.withLock { $0 += 1 }
                completion(nil)
                return NSObject()
            },
            cancelThumbnail: { _ in }
        )
        let localMetadata = LauncherFileMetadata(
            url: tempDir.appendingPathComponent("evicted.pdf"),
            name: "evicted.pdf",
            parentPath: "~",
            isDirectory: false,
            isDataless: false,
            size: 2048,
            modifiedAt: nil
        )

        let evictedResult = await withCheckedContinuation { continuation in
            _ = evictedLoader.loadThumbnail(for: localMetadata, size: CGSize(width: 64, height: 64), scale: 2) { result in
                continuation.resume(returning: result)
            }
        }
        XCTAssertEqual(evictedResult, .placeholder)
        XCTAssertEqual(checkCount.withLock { $0 }, 1)
        XCTAssertEqual(generateCount.withLock { $0 }, 0)
    }

    @MainActor
    func testContentLoaderRefusesDatalessFilesWithoutReturningQuickLookURL() async {
        let diskCheckCount = OSAllocatedUnfairLock(initialState: 0)
        let loader = SystemFileContentLoader(isDatalessOnDisk: { _ in
            diskCheckCount.withLock { $0 += 1 }
            return true
        })

        let datalessFile = LauncherFileMetadata(
            url: tempDir.appendingPathComponent("cloud.pdf"),
            name: "cloud.pdf",
            parentPath: "~",
            isDirectory: false,
            isDataless: true,
            size: 1024,
            modifiedAt: nil
        )
        var immediateResult: LauncherFileContentResult?
        let token = loader.loadContent(for: datalessFile, scope: .expanded) { result in
            immediateResult = result
        }
        XCTAssertNil(token)
        XCTAssertEqual(immediateResult, .dataless)
        XCTAssertEqual(diskCheckCount.withLock { $0 }, 0)

        let evictedFile = LauncherFileMetadata(
            url: tempDir.appendingPathComponent("evicted.pdf"),
            name: "evicted.pdf",
            parentPath: "~",
            isDirectory: false,
            isDataless: false,
            size: 1024,
            modifiedAt: nil
        )
        let evictedResult = await withCheckedContinuation { continuation in
            _ = loader.loadContent(for: evictedFile, scope: .expanded) { result in
                continuation.resume(returning: result)
            }
        }
        XCTAssertEqual(evictedResult, .dataless)
        XCTAssertEqual(diskCheckCount.withLock { $0 }, 1)
    }

    @MainActor
    func testThumbnailLoaderCachesResultAndSupportsCancellationAndClearCache() async throws {
        let generateCount = OSAllocatedUnfairLock(initialState: 0)
        let cancelCount = OSAllocatedUnfairLock(initialState: 0)
        var secondStarted: CheckedContinuation<Void, Never>?
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let sampleCGImage = try XCTUnwrap(ctx.makeImage())

        let loader = SystemFileThumbnailLoader(
            isDatalessOnDisk: { _ in false },
            generateThumbnail: { _, _, _, completion in
                let call = generateCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    completion(sampleCGImage)
                } else {
                    Task { @MainActor in
                        secondStarted?.resume()
                        secondStarted = nil
                    }
                }
                return NSObject()
            },
            cancelThumbnail: { _ in cancelCount.withLock { $0 += 1 } }
        )

        let file = LauncherFileMetadata(
            url: tempDir.appendingPathComponent("image.png"),
            name: "image.png",
            parentPath: "~",
            isDirectory: false,
            isDataless: false,
            size: 512,
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let first = await withCheckedContinuation { continuation in
            _ = loader.loadThumbnail(for: file, size: CGSize(width: 32, height: 32), scale: 2) { result in
                continuation.resume(returning: result)
            }
        }
        if case .thumbnail = first {} else { XCTFail("Expected thumbnail, got \(first)") }
        XCTAssertEqual(generateCount.withLock { $0 }, 1)

        // Cache hit serves synchronously without re-invoking generator
        var cachedResult: LauncherFileThumbnailResult?
        let cachedToken = loader.loadThumbnail(for: file, size: CGSize(width: 32, height: 32), scale: 2) { result in
            cachedResult = result
        }
        XCTAssertNil(cachedToken)
        if case .thumbnail = cachedResult {} else { XCTFail("Expected cached thumbnail") }
        XCTAssertEqual(generateCount.withLock { $0 }, 1)

        // Clearing cache forces a fresh underlying request; cancelling it cancels the underlying request.
        loader.clearCache()
        var cancelledCallbackFired = false
        var inflightToken: AnyObject?
        await withCheckedContinuation { continuation in
            secondStarted = continuation
            inflightToken = loader.loadThumbnail(for: file, size: CGSize(width: 32, height: 32), scale: 2, completion: { _ in
                cancelledCallbackFired = true
            })
        }
        let token = try XCTUnwrap(inflightToken)
        loader.cancel(token)
        await Task.yield()
        XCTAssertFalse(cancelledCallbackFired)
        XCTAssertEqual(cancelCount.withLock { $0 }, 1)
    }

    // MARK: - 9. Review Regression Tests (Exclusion Case/Unicode, Stop/Start Race, Re-Indexing)

    func testMeetingsExclusionHandlesCaseInsensitiveAndUnicodePathsAndReindexesPreviousFolder() async throws {
        try createFile("Päätökset/2026-12-16/summary.md", content: "private")
        try createFile("other-notes/public.md", content: "public")

        // Pass differently-cased + NFD-decomposed excluded URL
        let nfdName = "PÄÄTÖKSET".decomposedStringWithCanonicalMapping
        let excludedURL = tempDir.appendingPathComponent(nfdName, isDirectory: true)
        let (index, _) = makeIndex(excludedFolder: excludedURL)
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        let privateHits = await index.search(query: "summary.md", limit: 10)
        XCTAssertTrue(privateHits.isEmpty, "Case/NFD variant of excluded folder must never be indexed")

        // Moving excluded folder to other-notes prunes other-notes AND re-indexes Päätökset
        index.updateExcludedFolder(tempDir.appendingPathComponent("other-notes", isDirectory: true))
        await index.waitForCurrentCrawl()

        let nowExcluded = await index.search(query: "public.md", limit: 10)
        XCTAssertTrue(nowExcluded.isEmpty)
        let nowReindexed = await index.search(query: "summary.md", limit: 10)
        XCTAssertEqual(nowReindexed.map(\.file.name), ["summary.md"])
    }

    func testRapidStopAndStartNeverDeadlocksInIndexingState() async throws {
        try createFile("fast.txt", content: "ok")
        let (index, _) = makeIndex()
        index.start()
        index.stop()
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        let state = await index.state()
        if case .ready(let count) = state {
            XCTAssertGreaterThanOrEqual(count, 1)
        } else {
            XCTFail("Expected .ready after rapid stop()+start(), got \(state)")
        }
        let hits = await index.search(query: "fast.txt", limit: 10)
        XCTAssertEqual(hits.map(\.file.name), ["fast.txt"])
    }

    /// An index whose crawls wait until `open` is called, and the number of crawls so far.
    private func makeGatedIndex(
        watcher: FakeFileWatcher
    ) -> (index: LauncherFileIndex, crawlCount: () -> Int, open: () -> Void) {
        let (gate, continuation) = AsyncStream.makeStream(of: Void.self)
        let crawls = OSAllocatedUnfairLock(initialState: 0)
        let index = LauncherFileIndex(
            roots: [tempDir],
            excludedFolder: meetingsDir,
            watcher: watcher,
            homeDirectory: tempDir,
            crawl: { roots, excluded in
                crawls.withLock { $0 += 1 }
                for await _ in gate {}
                return await LauncherFileCrawler.crawl(roots: roots, excluded: excluded)
            }
        )
        return (index, { crawls.withLock { $0 } }, { continuation.finish() })
    }

    func testEventsOfExcludedFoldersDuringACrawlDoNotStartAnotherFullCrawl() async throws {
        try createFile("keep/alive.txt", content: "ok")
        let watcher = FakeFileWatcher()
        let (index, crawlCount, open) = makeGatedIndex(watcher: watcher)
        index.start()
        defer { index.stop() }

        let builtFile = LauncherFileEvent(
            path: tempDir.path + "/work/DerivedData/a.o",
            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated)
        )
        watcher.emit(Array(repeating: builtFile, count: 4_097))
        let state = await index.state()
        XCTAssertEqual(state, .indexing)
        open()
        await index.waitForCurrentCrawl()

        XCTAssertEqual(crawlCount(), 1)
    }

    func testWaitUntilReadyReturnsWhenTheFirstCrawlEnds() async throws {
        try createFile("keep.txt", content: "ok")
        let (index, _, open) = makeGatedIndex(watcher: FakeFileWatcher())
        index.start()
        defer { index.stop() }

        async let ready: Void = index.waitUntilReady()
        open()
        await ready

        let hits = await index.search(query: "keep.txt", limit: 10)
        XCTAssertEqual(hits.map(\.file.name), ["keep.txt"])
    }

    func testOnlyTheLibraryAtTheTopOfTheHomeFolderIsSkipped() async throws {
        try createFile("Library/Preferences/settings.plist", content: "pref")
        try createFile("work/game/Library/sprite.png", content: "png")

        let (index, watcher) = makeIndex()
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        let deeper = await index.search(query: "sprite.png", limit: 10)
        XCTAssertEqual(deeper.map(\.file.name), ["sprite.png"])
        let homeLibrary = await index.search(query: "settings.plist", limit: 10)
        XCTAssertTrue(homeLibrary.isEmpty)

        let added = try createFile("work/game/Library/tile.png", content: "png")
        watcher.emit([LauncherFileEvent(path: added.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated))])
        let afterEvent = await index.search(query: "tile.png", limit: 10)
        XCTAssertEqual(afterEvent.map(\.file.name), ["tile.png"])
    }

    /// `/dev` is the only other volume that every Mac has at a known path.
    func testCrawlDoesNotEnterAnotherVolume() async throws {
        let rules = LauncherFileExclusionRules(excludedFolder: meetingsDir)
        let crawled = await LauncherFileCrawler.crawlSubtree(at: "/dev", baseDepth: 1, excluded: rules)
        let tree = try XCTUnwrap(crawled)
        XCTAssertEqual(tree.nodes.count, 1)
    }

    func testHomeAndTildePathQueriesMatchIndexedFiles() async throws {
        let reportURL = try createFile("Documents/report.pdf", content: "pdf")
        let notesURL = try createFile("work/notes.txt", content: "notes")
        let topURL = try createFile("readme.txt", content: "top")

        let (index, _) = makeIndex()
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        let tildeNested = await index.search(query: "~/Documents/report.pdf", limit: 10)
        XCTAssertEqual(tildeNested.first?.file.url.standardizedFileURL, reportURL.standardizedFileURL)

        let tildeTrailingSlash = await index.search(query: "~/Documents/", limit: 10)
        XCTAssertEqual(tildeTrailingSlash.map(\.file.name), ["report.pdf"])

        let tildeTop = await index.search(query: "~/readme.txt", limit: 10)
        XCTAssertEqual(tildeTop.first?.file.url.standardizedFileURL, topURL.standardizedFileURL)

        let rawHomeQuery = "\(tempDir.standardizedFileURL.path)/work/notes.txt"
        let rawHomeHits = await index.search(query: rawHomeQuery, limit: 10)
        XCTAssertEqual(rawHomeHits.first?.file.url.standardizedFileURL, notesURL.standardizedFileURL)

        let resolvedHome = LauncherFileExclusionRules.resolveRealPath(tempDir.standardizedFileURL.path)
        let resolvedHomeHits = await index.search(query: "\(resolvedHome)/work/notes.txt", limit: 10)
        XCTAssertEqual(resolvedHomeHits.first?.file.url.standardizedFileURL, notesURL.standardizedFileURL)
    }

    func testExcludedLeafDirsAndDirRemovalsDoNotTriggerFullRecrawlWhileUnifiedPackagesStopAtLeaf() async throws {
        for idx in 0..<8 {
            try createFile("keep/alive-\(idx).txt", content: "ok")
        }
        let victimDir = try createDir("sandbox/victim-dir")
        try createFile("sandbox/victim-dir/child.txt", content: "gone")
        try createFile("Music/Song.logicx/Alternatives/000/ProjectData", content: "pkg")

        let (index, watcher) = makeIndex()
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        let logicxHits = await index.search(query: "Song.logicx", limit: 10)
        XCTAssertEqual(logicxHits.map(\.file.name), ["Song.logicx"])
        let innerPkgHits = await index.search(query: "ProjectData", limit: 10)
        XCTAssertTrue(innerPkgHits.isEmpty)

        // Write an unannounced file without emitting an FSEvent; any full recrawl would index it.
        try createFile("unannounced/canary.txt", content: "canary")

        let dirFlags = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemCreated)
        watcher.emit([
            LauncherFileEvent(path: tempDir.appendingPathComponent("keep/node_modules").path, flags: dirFlags),
            LauncherFileEvent(path: tempDir.appendingPathComponent("DerivedData").path, flags: dirFlags),
            LauncherFileEvent(path: tempDir.appendingPathComponent("Library").path, flags: dirFlags),
        ])
        let afterSkippedDirEvents = await index.search(query: "canary.txt", limit: 10)
        XCTAssertTrue(afterSkippedDirEvents.isEmpty)

        try FileManager.default.removeItem(at: victimDir)
        let removeDirFlags = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRemoved)
        watcher.emit([LauncherFileEvent(path: victimDir.path, flags: removeDirFlags)])

        let deletedChild = await index.search(query: "child.txt", limit: 10)
        XCTAssertTrue(deletedChild.isEmpty)
        let deletedDir = await index.search(query: "victim-dir", limit: 10)
        XCTAssertTrue(deletedDir.isEmpty)
        await index.waitForCurrentCrawl()
        let canaryAfterRemove = await index.search(query: "canary.txt", limit: 10)
        XCTAssertTrue(canaryAfterRemove.isEmpty)
    }

    func testSymlinksPointingIntoExcludedMeetingsFolderAreSkippedAndPruned() async throws {
        let secretSummary = try createFile("meetings/2026-12-16/summary.md", content: "secret")
        let publicFolder = try createDir("public-docs")
        let publicFile = try createFile("public-docs/guide.md", content: "public")
        try createDir("work")

        let absLeakLink = tempDir.appendingPathComponent("work/abs-leak.md")
        try FileManager.default.createSymbolicLink(at: absLeakLink, withDestinationURL: secretSummary)
        let relLeakLink = tempDir.appendingPathComponent("work/rel-leak")
        try FileManager.default.createSymbolicLink(atPath: relLeakLink.path, withDestinationPath: "../meetings/2026-12-16")
        let validLink = tempDir.appendingPathComponent("work/guide-link.md")
        try FileManager.default.createSymbolicLink(at: validLink, withDestinationURL: publicFile)

        let (index, _) = makeIndex(excludedFolder: meetingsDir)
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        let absLeakHits = await index.search(query: "abs-leak", limit: 10)
        XCTAssertTrue(absLeakHits.isEmpty)
        let relLeakHits = await index.search(query: "rel-leak", limit: 10)
        XCTAssertTrue(relLeakHits.isEmpty)
        let validHits = await index.search(query: "guide-link.md", limit: 10)
        XCTAssertEqual(validHits.map(\.file.name), ["guide-link.md"])

        index.updateExcludedFolder(publicFolder)
        let prunedLinkHits = await index.search(query: "guide-link.md", limit: 10)
        XCTAssertTrue(prunedLinkHits.isEmpty)
    }

    func testProtectedFoldersSeamSkipsTopLevelDesktopDocumentsDownloadsUntilAllowed() async throws {
        let desktopShot = try createFile("Desktop/shot.png", content: "png")
        try createFile("Documents/secret.pdf", content: "pdf")
        try createFile("Downloads/installer.dmg", content: "dmg")
        try createFile("work/Documents/nested-spec.md", content: "allowed")

        let allowed = OSAllocatedUnfairLock(initialState: false)
        let watcher = FakeFileWatcher()
        let index = LauncherFileIndex(
            roots: [tempDir],
            excludedFolder: meetingsDir,
            watcher: watcher,
            homeDirectory: tempDir,
            allowsProtectedFolders: { allowed.withLock { $0 } }
        )
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        let initialDesktop = await index.search(query: "shot.png", limit: 10)
        XCTAssertTrue(initialDesktop.isEmpty)
        let initialDocs = await index.search(query: "secret.pdf", limit: 10)
        XCTAssertTrue(initialDocs.isEmpty)
        let initialDownloads = await index.search(query: "installer.dmg", limit: 10)
        XCTAssertTrue(initialDownloads.isEmpty)
        let nestedDocs = await index.search(query: "nested-spec.md", limit: 10)
        XCTAssertEqual(nestedDocs.map(\.file.name), ["nested-spec.md"])

        watcher.emit([LauncherFileEvent(path: desktopShot.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated))])
        let stillBlocked = await index.search(query: "shot.png", limit: 10)
        XCTAssertTrue(stillBlocked.isEmpty)

        allowed.withLock { $0 = true }
        index.resyncProtectedFolders()
        await index.waitForCurrentCrawl()

        let allowedDesktop = await index.search(query: "shot.png", limit: 10)
        XCTAssertEqual(allowedDesktop.map(\.file.name), ["shot.png"])
        let allowedDocs = await index.search(query: "secret.pdf", limit: 10)
        XCTAssertEqual(allowedDocs.map(\.file.name), ["secret.pdf"])
        let allowedDownloads = await index.search(query: "installer.dmg", limit: 10)
        XCTAssertEqual(allowedDownloads.map(\.file.name), ["installer.dmg"])

        allowed.withLock { $0 = false }
        index.resyncProtectedFolders()
        let prunedDocs = await index.search(query: "secret.pdf", limit: 10)
        XCTAssertTrue(prunedDocs.isEmpty)
    }

    func testFolderCreateRenameAndMustScanSubDirsSyncSubtreeWithoutFullRecrawl() async throws {
        try createFile("keep/alive.txt", content: "ok")
        try createFile("work/src/nested/inside.txt", content: "v1")
        try createDir("other")

        let (index, watcher) = makeIndex()
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        // Write an unannounced canary in an unrelated folder without emitting an FSEvent; any full recrawl would index it.
        try createFile("other/unannounced/canary.txt", content: "canary")

        // 1. Creating a nested directory syncs only that subtree.
        try createFile("work/fresh/sub/deep.txt", content: "deep")
        let freshDir = tempDir.appendingPathComponent("work/fresh", isDirectory: true)
        watcher.emit([
            LauncherFileEvent(path: freshDir.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemCreated))
        ])
        await index.waitForCurrentCrawl()
        let deepHits = await index.search(query: "deep.txt", limit: 10)
        XCTAssertEqual(deepHits.map(\.file.name), ["deep.txt"])
        let canaryAfterCreate = await index.search(query: "canary.txt", limit: 10)
        XCTAssertTrue(canaryAfterCreate.isEmpty, "Folder creation must sync incrementally without full recrawl")

        // 2. Renaming a directory syncs only the renamed subtree.
        let oldSrc = tempDir.appendingPathComponent("work/src", isDirectory: true)
        let newSrc = tempDir.appendingPathComponent("work/renamed-src", isDirectory: true)
        try FileManager.default.moveItem(at: oldSrc, to: newSrc)
        let renameFlags = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRenamed)
        watcher.emit([
            LauncherFileEvent(path: oldSrc.path, flags: renameFlags),
            LauncherFileEvent(path: newSrc.path, flags: renameFlags),
        ])
        await index.waitForCurrentCrawl()
        let renamedHits = await index.search(query: "renamed-src/inside.txt", limit: 10)
        XCTAssertEqual(renamedHits.map(\.file.name), ["inside.txt"])
        let staleHits = await index.search(query: "src/inside.txt", limit: 10)
        XCTAssertEqual(staleHits.map(\.file.parentPath), ["~/work/renamed-src/nested"])
        let canaryAfterRename = await index.search(query: "canary.txt", limit: 10)
        XCTAssertTrue(canaryAfterRename.isEmpty, "Folder rename must sync incrementally without full recrawl")

        // 3. MustScanSubDirs on a non-root subdirectory syncs only that subtree.
        try createFile("work/renamed-src/extra/leaf.txt", content: "leaf")
        watcher.emit([
            LauncherFileEvent(path: newSrc.path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs))
        ])
        await index.waitForCurrentCrawl()
        let leafHits = await index.search(query: "leaf.txt", limit: 10)
        XCTAssertEqual(leafHits.map(\.file.name), ["leaf.txt"])
        let canaryAfterMustScan = await index.search(query: "canary.txt", limit: 10)
        XCTAssertTrue(canaryAfterMustScan.isEmpty, "Subdirectory MustScanSubDirs must not trigger a full recrawl")
    }

    // MARK: - 10. Structured Kind/Date Filtering & Literal Name Merge

    func testStructuredKindAndDateFilteringAndLiteralMerge() async throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        cal.firstWeekday = 2

        func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
            cal.date(from: DateComponents(
                calendar: cal, timeZone: cal.timeZone, year: year, month: month, day: day, hour: hour
            ))!
        }

        // Fixed now: Wednesday 2026-12-16 14:00 UTC.
        // Last week: [2026-12-07 00:00, 2026-12-14 00:00)
        let now = utcDate(2026, 12, 16, 14)
        let lastWeekStart = utcDate(2026, 12, 7, 0)
        let thisWeekStart = utcDate(2026, 12, 14, 0)
        let lastWeekRange = LauncherFileDateRange(start: lastWeekStart, end: thisWeekStart)

        try createFile("finance/invoice-acme.pdf", modifiedAt: utcDate(2026, 12, 10, 9))
        try createFile("finance/INVOICE-UPPER.PDF", modifiedAt: utcDate(2026, 12, 11, 9))
        try createFile("finance/invoice-old.pdf", modifiedAt: utcDate(2026, 11, 1, 9))
        try createFile("finance/invoice-boundary-start.pdf", modifiedAt: lastWeekStart)
        try createFile("finance/invoice-boundary-end.pdf", modifiedAt: thisWeekStart)
        try createFile("finance/invoice-notes.txt", modifiedAt: utcDate(2026, 12, 10, 9))
        try createFile("finance/pdf-invoice-notes.txt", modifiedAt: utcDate(2026, 10, 1, 9))
        try createFile("docs/contract.pages/index.xml", modifiedAt: utcDate(2026, 12, 11, 9))
        try FileManager.default.setAttributes(
            [.modificationDate: utcDate(2026, 12, 11, 9)],
            ofItemAtPath: tempDir.appendingPathComponent("docs/contract.pages").path
        )
        try createDir("projects/invoices")
        try createDir("projects/not-a-file.pdf")
        try createFile("notes/last week notes.txt", modifiedAt: utcDate(2026, 9, 1, 9))
        for i in 1...6 {
            try createFile("recent/item-\(i).png", modifiedAt: utcDate(2026, 12, 8 + (i % 5), 10 + i))
        }

        let (index, _) = makeIndex(now: { now })
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        // 1. Combined kind + date + keyword ("pdf invoice last week")
        let pdfInvoiceLastWeek = LauncherFileSearchQuery(
            raw: "pdf invoice last week",
            parsed: LauncherParsedFileQuery(
                kind: LauncherFileKindFilter(extensions: ["pdf"]),
                modifiedRange: lastWeekRange,
                keywords: ["invoice"]
            )
        )
        let combinedHits = await index.search(query: pdfInvoiceLastWeek, limit: 10)
        XCTAssertEqual(
            Set(combinedHits.map(\.file.name)),
            ["invoice-acme.pdf", "INVOICE-UPPER.PDF", "invoice-boundary-start.pdf"]
        )
        XCTAssertFalse(combinedHits.contains { $0.file.name == "invoice-old.pdf" })
        XCTAssertFalse(combinedHits.contains { $0.file.name == "invoice-boundary-end.pdf" })
        XCTAssertFalse(combinedHits.contains { $0.file.name == "invoice-notes.txt" })
        XCTAssertFalse(combinedHits.contains { $0.file.name == "not-a-file.pdf" })

        // 2. Kind filter matches package documents (.pages) and excludes non-package folders
        let docContract = LauncherFileSearchQuery(
            raw: "document contract",
            parsed: LauncherParsedFileQuery(
                kind: LauncherFileKindFilter(extensions: ["pdf", "docx", "pages"]),
                modifiedRange: nil,
                keywords: ["contract"]
            )
        )
        let packageDocHits = await index.search(query: docContract, limit: 10)
        XCTAssertEqual(packageDocHits.map(\.file.name), ["contract.pages"])

        // 3. Folder kind filter matches directories but excludes packages (.pages)
        let folderOnly = LauncherFileSearchQuery(
            raw: "folder",
            parsed: LauncherParsedFileQuery(
                kind: LauncherFileKindFilter(matchFolders: true),
                modifiedRange: nil,
                keywords: []
            )
        )
        let folderHits = await index.search(query: folderOnly, limit: 20)
        XCTAssertTrue(folderHits.contains { $0.file.name == "invoices" && $0.file.isDirectory })
        XCTAssertFalse(folderHits.contains { $0.file.name == "contract.pages" })

        // 4. Literal name match survives even when many structured matches exist and limit is small
        let lastWeekQuery = LauncherFileSearchQuery(
            raw: "last week",
            parsed: LauncherParsedFileQuery(
                kind: nil,
                modifiedRange: lastWeekRange,
                keywords: []
            )
        )
        let lastWeekHits = await index.search(query: lastWeekQuery, limit: 5)
        XCTAssertEqual(lastWeekHits.count, 5)
        XCTAssertEqual(lastWeekHits.first?.file.name, "last week notes.txt")
        let structuredDates = lastWeekHits.dropFirst().compactMap(\.file.modifiedAt)
        XCTAssertEqual(structuredDates.count, 4)
        XCTAssertTrue(structuredDates.allSatisfy { $0 >= lastWeekStart && $0 < thisWeekStart })
        XCTAssertEqual(structuredDates, structuredDates.sorted(by: >))

        // 5. Keyworded query merges literal matches (pdf-invoice-notes.txt) with structured PDFs
        let pdfInvoice = LauncherFileSearchQuery(
            raw: "pdf invoice",
            parsed: LauncherParsedFileQuery(
                kind: LauncherFileKindFilter(extensions: ["pdf"]),
                modifiedRange: nil,
                keywords: ["invoice"]
            )
        )
        let mergedHits = await index.search(query: pdfInvoice, limit: 10)
        XCTAssertTrue(mergedHits.contains { $0.file.name == "invoice-acme.pdf" })
        XCTAssertTrue(mergedHits.contains { $0.file.name == "pdf-invoice-notes.txt" })
        XCTAssertFalse(mergedHits.contains { $0.file.name == "invoice-notes.txt" })
    }

    func testStructuredKeywordMatchRanksAbovePathOnlyLiteralMatch() async throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        cal.firstWeekday = 2

        func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
            cal.date(from: DateComponents(
                calendar: cal, timeZone: cal.timeZone, year: year, month: month, day: day, hour: hour
            ))!
        }

        // Fixed now: Wednesday 2026-12-16 14:00 UTC. Last week: [2026-12-07, 2026-12-14).
        let now = utcDate(2026, 12, 16, 14)
        let lastWeekRange = LauncherFileDateRange(start: utcDate(2026, 12, 7, 0), end: utcDate(2026, 12, 14, 0))

        try createFile("finance/invoice.pdf", modifiedAt: utcDate(2026, 12, 10, 9))
        // Literal-only match: not a PDF and outside last week; "pdf", "last", "week" match only via folder path.
        try createFile("pdf/last-week/invoice-notes.txt", modifiedAt: utcDate(2026, 9, 1, 9))

        let (index, _) = makeIndex(now: { now })
        index.start()
        await index.waitForCurrentCrawl()
        defer { index.stop() }

        let query = LauncherFileSearchQuery(
            raw: "pdf invoice last week",
            parsed: LauncherParsedFileQuery(
                kind: LauncherFileKindFilter(extensions: ["pdf"]),
                modifiedRange: lastWeekRange,
                keywords: ["invoice"]
            )
        )
        let hits = await index.search(query: query, limit: 10)
        XCTAssertEqual(hits.map(\.file.name), ["invoice.pdf", "invoice-notes.txt"])
        XCTAssertGreaterThan(hits[0].score, hits[1].score)
    }
}

private extension LauncherFileIndex {
    func search(query: String, limit: Int) async -> [LauncherFileMatch] {
        await search(query: .literal(query), limit: limit)
    }
}
