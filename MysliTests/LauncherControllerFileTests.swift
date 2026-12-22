import Cocoa
import os
import XCTest
@testable import Mysli

@MainActor
final class LauncherControllerFileTests: XCTestCase {
    private var tempDir: URL!
    private var frecencyStore: LauncherFrecencyStore!
    private var discoverer: FakeAppDiscoverer!
    private var appIndex: LauncherAppIndex!
    private var runningApps: FakeRunningAppController!
    private var fileIndex: FakeLauncherFileIndex!
    private var thumbnailLoader: FakeFileThumbnailLoader!
    private var contentLoader: FakeFileContentLoader!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mysli-launcher-file-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        frecencyStore = LauncherFrecencyStore(
            fileURL: tempDir.appendingPathComponent("history.json"),
            persistToDisk: false
        )
        discoverer = FakeAppDiscoverer()
        appIndex = LauncherAppIndex(
            discoverer: discoverer,
            excludedBundleIDs: [],
            canonicalURL: { $0 },
            runWork: LauncherAppIndex.runSynchronously
        )
        appIndex.start()
        discoverer.emit([
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/Applications/Safari.app"),
                bundleID: "com.apple.Safari",
                displayName: "Safari"
            ),
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/Applications/Notes.app"),
                bundleID: "com.apple.Notes",
                displayName: "Notes"
            ),
        ])
        runningApps = FakeRunningAppController()
        fileIndex = FakeLauncherFileIndex()
        thumbnailLoader = FakeFileThumbnailLoader()
        contentLoader = FakeFileContentLoader()
    }

    override func tearDown() {
        appIndex?.stop()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        frecencyStore = nil
        discoverer = nil
        appIndex = nil
        runningApps = nil
        fileIndex = nil
        thumbnailLoader = nil
        contentLoader = nil
        super.tearDown()
    }

    private func makeController(
        actions: LauncherActionExecutor? = nil
    ) -> LauncherController {
        LauncherController(
            appIndex: appIndex,
            runningApps: runningApps,
            meetingsFolder: { [unowned self] in self.tempDir },
            refreshMeetings: { _, done in done([]) },
            frecencyStore: frecencyStore,
            actions: actions ?? .inert,
            emojiIndex: LauncherEmojiIndex(entries: LauncherEmojiFixtures.sampleEntries()),
            emojiInserter: .inert(),
            fileIndex: fileIndex,
            thumbnailLoader: thumbnailLoader,
            contentLoader: contentLoader
        )
    }

    /// Drives the main run loop briefly until an async file search task settles (no real-time sleep).
    private func settleAsyncTasks(until condition: () -> Bool) async {
        for _ in 0..<50 {
            if condition() { return }
            await Task.yield()
        }
    }

    // MARK: - Predictable Return & Root Mode Integration

    func testLateArrivingFilesInAllModeNeverStealReturnFromApp() async {
        var openedApps: [URL] = []
        var openedFiles: [URL] = []
        let controller = makeController(actions: LauncherActionExecutor(
            openApp: { url, _ in openedApps.append(url) },
            openURL: { openedFiles.append($0) },
            revealInFinder: { _ in },
            copyToPasteboard: { _ in },
            copyFileToPasteboard: { _ in },
            runMysliAction: { _ in },
            openMeeting: { _ in }
        ))

        fileIndex.suspendNextSearch = true
        controller.prepareForPresentation(initialMode: .all)
        controller.setQuery("saf")

        // Synchronous app result is selected immediately before file search returns.
        XCTAssertEqual(controller.selectedItem?.id, "com.apple.Safari")

        await settleAsyncTasks { self.fileIndex.hasSuspendedSearch }
        XCTAssertTrue(fileIndex.hasSuspendedSearch)

        // Late-arriving file result with higher raw fuzzy score must still appear BELOW Safari
        // and must NOT steal selection or Return.
        let safariNote = LauncherFileMetadata(
            url: URL(fileURLWithPath: "/Users/test/Documents/saf.txt"),
            name: "saf.txt",
            parentPath: "~/Documents",
            isDirectory: false,
            isDataless: false,
            size: 120,
            modifiedAt: LauncherFileFixtures.modifiedDate
        )
        fileIndex.resumeSuspendedSearch(with: [
            LauncherFileMatch(file: safariNote, score: 999, matchedUTF16Ranges: [NSRange(location: 0, length: 3)])
        ])
        await settleAsyncTasks {
            controller.visibleItems.contains(where: { $0.category == .file })
        }

        XCTAssertEqual(controller.selectedItem?.id, "com.apple.Safari")
        XCTAssertTrue(controller.rows.contains(.sectionHeader("Files")))
        XCTAssertEqual(controller.visibleItems.last?.id, safariNote.path)

        controller.enterPressed()
        XCTAssertEqual(openedApps, [URL(fileURLWithPath: "/Applications/Safari.app")])
        XCTAssertTrue(openedFiles.isEmpty)
    }

    func testAllModeSelectsFileWhenNoAppMatchesAndCapsAtFive() async {
        let files = (0..<8).map { i in
            LauncherFileMatch(
                file: LauncherFileMetadata(
                    url: URL(fileURLWithPath: "/Users/test/work/zqxfile-\(i).md"),
                    name: "zqxfile-\(i).md",
                    parentPath: "~/work",
                    isDirectory: false,
                    isDataless: false,
                    size: 100,
                    modifiedAt: LauncherFileFixtures.modifiedDate
                ),
                score: 200 - i,
                matchedUTF16Ranges: [NSRange(location: 0, length: 3)]
            )
        }
        fileIndex.defaultSearchResults = files

        let controller = makeController()
        controller.prepareForPresentation(initialMode: .all)
        controller.setQuery("zqx")
        await settleAsyncTasks { !controller.visibleItems.isEmpty }

        let fileItems = controller.visibleItems.filter { $0.category == .file }
        XCTAssertEqual(fileItems.count, LauncherFileSession.maxRootFileResults)
        XCTAssertEqual(controller.selectedItem?.id, fileItems.first?.id)
    }

    func testEmptyAllQueryNeverIncludesFilesAndListsFileSearchModeEntry() {
        fileIndex.recentResults = [LauncherFileFixtures.launcherDoc]
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .all)

        XCTAssertFalse(controller.visibleItems.contains { $0.category == .file })
        XCTAssertTrue(controller.visibleItems.contains { $0.id == LauncherItem.filesModeEntry.id })
    }

    // MARK: - Files Mode, Frecency & Secondary Actions

    func testFilesModeEmptyQueryLoadsRecentFilesPassingFileFrecency() async {
        frecencyStore.recordPick(
            itemID: LauncherFileFixtures.launcherDoc.path,
            kind: .file,
            rawQuery: "la"
        )
        fileIndex.recentResults = [LauncherFileFixtures.launcherDoc, LauncherFileFixtures.panelSwift]

        let controller = makeController()
        controller.prepareForPresentation(initialMode: .files)
        await settleAsyncTasks { !controller.rows.isEmpty }

        XCTAssertEqual(fileIndex.recentFrecencyInputs.last, [LauncherFileFixtures.launcherDoc.path])
        XCTAssertEqual(controller.rows.first, .sectionHeader("Recent Files"))
        XCTAssertEqual(controller.selectedFileMetadata, LauncherFileFixtures.launcherDoc)
    }

    func testSearchMadeWhileIndexingRunsAgainWhenTheIndexIsReady() async {
        fileIndex.indexState = .indexing
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("launcher")
        await settleAsyncTasks { self.fileIndex.hasReadyWaiter }
        XCTAssertTrue(controller.rows.isEmpty)

        fileIndex.defaultSearchResults = LauncherFileFixtures.sampleMatches()
        fileIndex.finishIndexing(entryCount: 4)
        await settleAsyncTasks { !controller.rows.isEmpty }

        XCTAssertEqual(controller.selectedFileMetadata, LauncherFileFixtures.launcherDoc)
    }

    func testRecentFilesAskedForWhileIndexingLoadAgainWhenTheIndexIsReady() async {
        fileIndex.indexState = .indexing
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .files)
        await settleAsyncTasks { self.fileIndex.hasReadyWaiter }

        fileIndex.recentResults = [LauncherFileFixtures.launcherDoc]
        fileIndex.finishIndexing(entryCount: 4)
        await settleAsyncTasks { !controller.rows.isEmpty }

        XCTAssertEqual(controller.selectedFileMetadata, LauncherFileFixtures.launcherDoc)
    }

    func testOpenFileRecordsItemFrecencyWithoutShortPrefixLearning() async {
        var openedURLs: [URL] = []
        let controller = makeController(actions: LauncherActionExecutor(
            openApp: { _, _ in },
            openURL: { openedURLs.append($0) },
            revealInFinder: { _ in },
            copyToPasteboard: { _ in },
            copyFileToPasteboard: { _ in },
            runMysliAction: { _ in },
            openMeeting: { _ in }
        ))
        fileIndex.defaultSearchResults = [LauncherFileFixtures.sampleMatches()[0]]

        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("la")
        await settleAsyncTasks { controller.selectedFileMetadata != nil }

        controller.enterPressed()

        XCTAssertEqual(openedURLs, [LauncherFileFixtures.launcherDoc.url])
        // Item frecency boost is recorded (query == ""), and short-prefix boost for "la"
        // must be identical (no extra prefix bonus for files).
        let itemBoost = frecencyStore.frecencyBoost(for: LauncherFileFixtures.launcherDoc.path, query: "")
        let prefixBoost = frecencyStore.frecencyBoost(for: LauncherFileFixtures.launcherDoc.path, query: "la")
        XCTAssertGreaterThan(itemBoost, 0)
        XCTAssertEqual(itemBoost, prefixBoost, accuracy: 0.0001)
    }

    func testSecondaryActionsRevealCopyPathCopyFileAndQuickLook() async {
        var revealed: [URL] = []
        var copiedText: [String] = []
        var copiedFiles: [URL] = []
        let controller = makeController(actions: LauncherActionExecutor(
            openApp: { _, _ in },
            openURL: { _ in },
            revealInFinder: { revealed.append($0) },
            copyToPasteboard: { copiedText.append($0) },
            copyFileToPasteboard: { copiedFiles.append($0) },
            runMysliAction: { _ in },
            openMeeting: { _ in }
        ))
        fileIndex.defaultSearchResults = LauncherFileFixtures.sampleMatches()

        // ⌘Return -> Reveal in Finder
        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("launcher")
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.launcherDoc }

        controller.runPrimarySecondaryAction()
        XCTAssertEqual(revealed, [LauncherFileFixtures.launcherDoc.url])

        // ⌘K -> Copy File
        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("launcher")
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.launcherDoc }
        controller.toggleActionMenu()
        let copyFileIdx = try? XCTUnwrap(controller.actionMenuItems.firstIndex { $0.id == "secondary.copyFile" })
        XCTAssertNotNil(copyFileIdx)
        if let copyFileIdx {
            controller.executeActionMenuItem(at: copyFileIdx)
        }
        XCTAssertEqual(copiedFiles, [LauncherFileFixtures.launcherDoc.url])

        // ⌘K -> Copy Path
        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("launcher")
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.launcherDoc }
        controller.toggleActionMenu()
        let copyPathIdx = try? XCTUnwrap(controller.actionMenuItems.firstIndex { $0.id == "secondary.copyPath" })
        XCTAssertNotNil(copyPathIdx)
        if let copyPathIdx {
            controller.executeActionMenuItem(at: copyPathIdx)
        }
        XCTAssertEqual(copiedText, [LauncherFileFixtures.launcherDoc.path])

        // ⌘Y expanded preview stays inside Launcher (does NOT dismiss) and keeps file selection locked
        contentLoader.resultsByPath[LauncherFileFixtures.launcherDoc.path] = .text("# Launcher", language: .markdown, truncated: false)
        var dismissed = false
        controller.onPanelShouldClose = { dismissed = true }
        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("launcher")
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.launcherDoc }

        controller.toggleQuickLook()
        XCTAssertFalse(dismissed)
        XCTAssertTrue(controller.isExpandedFilePreviewOpen)
        XCTAssertEqual(controller.expandedFilePreviewModel?.visual, .text("# Launcher", language: .markdown, truncated: false))

        // Arrows while expanded scroll the preview and must NEVER jump to the next file
        controller.moveSelectionDown()
        XCTAssertEqual(controller.selectedFileMetadata, LauncherFileFixtures.launcherDoc)
        XCTAssertEqual(controller.expandedFilePreviewModel?.name, LauncherFileFixtures.launcherDoc.name)

        controller.noteDismissed()
        XCTAssertFalse(controller.isExpandedFilePreviewOpen)
        XCTAssertNil(controller.expandedFilePreviewModel)
    }

    // MARK: - SF_DATALESS Placeholder Protection & Preview Cancellation

    func testDatalessFileSkipsThumbnailAndQuickLook() async {
        fileIndex.defaultSearchResults = [
            LauncherFileMatch(file: LauncherFileFixtures.iCloudArchive, score: 200, matchedUTF16Ranges: [])
        ]
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("archive")
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.iCloudArchive }

        controller.refreshFilePreview(iconProvider: { _ in nil }, scale: 2.0)

        XCTAssertTrue(thumbnailLoader.requestedPaths.isEmpty)
        XCTAssertTrue(contentLoader.requests.isEmpty)
        XCTAssertEqual(controller.filePreviewModel?.visual, .iCloudPlaceholder)
        XCTAssertEqual(controller.filePreviewModel?.isDataless, true)

        // Quick Look action omitted from ⌘K menu and blocked on ⌘Y
        controller.toggleActionMenu()
        XCTAssertFalse(controller.actionMenuItems.contains { $0.id == "secondary.quickLook" })
        controller.toggleQuickLook()
        XCTAssertFalse(controller.isExpandedFilePreviewOpen)
        XCTAssertTrue(contentLoader.requests.isEmpty)
    }

    func testSelectionChangeCancelsInFlightThumbnailAndIgnoresStaleResult() async {
        thumbnailLoader.automaticResult = nil
        let pdfA = LauncherFileFixtures.designPDF
        let pdfB = LauncherFileMetadata(
            url: URL(fileURLWithPath: "/Users/test/Documents/Spec.pdf"),
            name: "Spec.pdf",
            parentPath: "~/Documents",
            isDirectory: false,
            isDataless: false,
            size: 120_000,
            modifiedAt: LauncherFileFixtures.modifiedDate
        )
        fileIndex.defaultSearchResults = [
            LauncherFileMatch(file: pdfA, score: 200, matchedUTF16Ranges: []),
            LauncherFileMatch(file: pdfB, score: 180, matchedUTF16Ranges: []),
        ]
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("pdf")
        await settleAsyncTasks { controller.selectedFileMetadata == pdfA }

        controller.refreshFilePreview(iconProvider: { _ in nil }, scale: 2.0)
        XCTAssertEqual(thumbnailLoader.requestedPaths, [pdfA.path])

        // Move selection to second PDF before first thumbnail completes
        controller.moveSelectionDown()
        controller.refreshFilePreview(iconProvider: { _ in nil }, scale: 2.0)
        XCTAssertEqual(thumbnailLoader.cancelledCount, 1)
        XCTAssertEqual(thumbnailLoader.requestedPaths, [pdfA.path, pdfB.path])

        // Delivering stale thumbnail for first file must NOT overwrite second file's preview
        let staleImg = NSImage(size: NSSize(width: 40, height: 40))
        thumbnailLoader.finishNext(with: .thumbnail(staleImg))
        XCTAssertEqual(controller.filePreviewModel?.name, pdfB.name)
        XCTAssertNotEqual(controller.filePreviewModel?.visual, .thumbnail(staleImg))

        // Delivering current thumbnail updates preview cleanly
        let freshImg = NSImage(size: NSSize(width: 60, height: 60))
        thumbnailLoader.finishNext(with: .thumbnail(freshImg))
        XCTAssertEqual(controller.filePreviewModel?.visual, .thumbnail(freshImg))
    }

    // MARK: - Mode Cycling & Single-Window Expanded Preview Lifecycle

    func testModeCyclingIncludesFilesAndEscapeRulesMatchDirectVsTab() {
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .all)

        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .files)
        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .menu)
        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .emoji)
        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .all)

        // Tab-entered .files pops back to .all on Escape
        var closed = false
        controller.onPanelShouldClose = { closed = true }
        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .files)
        controller.escapePressed()
        XCTAssertEqual(controller.mode, .all)
        XCTAssertFalse(closed)

        // Direct .files dismisses directly on Escape
        controller.prepareForPresentation(initialMode: .files)
        controller.escapePressed()
        XCTAssertTrue(closed)
    }

    func testPanelResignKeyDismissesUnifiedDrawerAndClearsExpandedPreview() async {
        contentLoader.resultsByPath[LauncherFileFixtures.panelSwift.path] = .text(
            "let answer = 42",
            language: .code(.swift),
            truncated: false
        )
        fileIndex.defaultSearchResults = [LauncherFileFixtures.sampleMatches()[1]]
        let controller = makeController()
        let panel = LauncherPanel(
            controller: controller,
            screens: FakeScreens(),
            iconCache: LauncherIconCache(loader: { _ in nil }),
            reduceMotion: { true }
        )
        defer { panel.close() }
        panel.bindController()

        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("panel")
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.panelSwift }

        panel.toggleLauncherQuickLook(nil)
        XCTAssertTrue(controller.isExpandedFilePreviewOpen)
        XCTAssertTrue(controller.isPresented)

        // Single-window panel dismisses cleanly on resignKey without multi-window juggling
        panel.resignKey()
        XCTAssertFalse(controller.isPresented)
        XCTAssertFalse(controller.isExpandedFilePreviewOpen)
    }

    func testEscapeClosesExpandedPreviewBeforeLeavingFilesModeAndTypingCollapsesIt() async {
        contentLoader.resultsByPath[LauncherFileFixtures.launcherDoc.path] = .text("# Doc", language: .markdown, truncated: false)
        fileIndex.defaultSearchResults = LauncherFileFixtures.sampleMatches()
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .all)
        controller.cycleMode(forward: true)
        controller.setQuery("launcher")
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.launcherDoc }

        controller.toggleQuickLook()
        XCTAssertTrue(controller.isExpandedFilePreviewOpen)

        controller.escapePressed()
        XCTAssertFalse(controller.isExpandedFilePreviewOpen)
        XCTAssertEqual(controller.mode, .files, "First Escape collapses expanded preview without leaving Files mode")

        // Re-open and verify typing collapses expanded preview back to search immediately
        controller.toggleQuickLook()
        XCTAssertTrue(controller.isExpandedFilePreviewOpen)
        controller.setQuery("panel")
        XCTAssertFalse(controller.isExpandedFilePreviewOpen)
        XCTAssertEqual(controller.mode, .files)

        controller.escapePressed()
        XCTAssertEqual(controller.mode, .all)
    }

    func testExpandedPreviewArrowsNeverJumpFilesWhileActionMenuStillNavigates() async {
        contentLoader.resultsByPath[LauncherFileFixtures.launcherDoc.path] = .text("# Doc", language: .markdown, truncated: false)
        fileIndex.defaultSearchResults = [
            LauncherFileFixtures.sampleMatches()[0],
            LauncherFileFixtures.sampleMatches()[1],
        ]
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .all)
        controller.setQuery("saf")
        await settleAsyncTasks { controller.rows.contains { $0.matchedItem?.item.id == LauncherFileFixtures.launcherDoc.path } }

        let firstFileRow = try! XCTUnwrap(controller.rows.firstIndex { $0.matchedItem?.item.id == LauncherFileFixtures.launcherDoc.path })
        controller.selectRow(firstFileRow)
        controller.toggleQuickLook()
        XCTAssertTrue(controller.isExpandedFilePreviewOpen)

        // Up/Down never jump away from the previewed file (neither up into Apps nor down to next file)
        controller.moveSelectionUp()
        XCTAssertEqual(controller.selectedFileMetadata, LauncherFileFixtures.launcherDoc)
        controller.moveSelectionDown()
        XCTAssertEqual(controller.selectedFileMetadata, LauncherFileFixtures.launcherDoc)

        // Opening ⌘K over expanded preview still allows arrow navigation inside the action menu
        controller.toggleActionMenu()
        XCTAssertTrue(controller.isActionMenuOpen)
        XCTAssertEqual(controller.actionMenuSelectionIndex, 0)
        controller.moveSelectionDown()
        XCTAssertEqual(controller.actionMenuSelectionIndex, 1)
    }

    func testDiskDiscoveredDatalessDropsQuickLookFromRowsAndActionMenu() async {
        contentLoader.automaticResult = .dataless
        fileIndex.defaultSearchResults = [LauncherFileFixtures.sampleMatches()[0]]
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("launcher")
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.launcherDoc }

        controller.toggleActionMenu()
        XCTAssertTrue(controller.actionMenuItems.contains { $0.id == "secondary.quickLook" })

        // Content load discovers SF_DATALESS on disk -> drops Quick Look from rows, action menu, and ⌘Y
        controller.refreshFilePreview(iconProvider: { _ in nil }, scale: 2.0)
        XCTAssertEqual(controller.filePreviewModel?.visual, .iCloudPlaceholder)
        XCTAssertEqual(controller.selectedFileMetadata?.isDataless, true)
        XCTAssertFalse(controller.actionMenuItems.contains { $0.id == "secondary.quickLook" })

        controller.toggleQuickLook()
        XCTAssertFalse(controller.isExpandedFilePreviewOpen)
    }

    func testFilesModeSetQueryClearsStaleMatchesBeforeAsyncSearchResolves() async {
        var opened: [URL] = []
        let controller = makeController(actions: LauncherActionExecutor(
            openApp: { _, _ in },
            openURL: { opened.append($0) },
            revealInFinder: { _ in },
            copyToPasteboard: { _ in },
            copyFileToPasteboard: { _ in },
            runMysliAction: { _ in },
            openMeeting: { _ in }
        ))
        fileIndex.defaultSearchResults = LauncherFileFixtures.sampleMatches()
        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("launcher")
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.launcherDoc }

        // Start a suspended query for a completely different filename; pressing Return immediately
        // must NOT open the stale file from "launcher".
        fileIndex.suspendNextSearch = true
        controller.setQuery("zzz-nomatch")
        XCTAssertNil(controller.selectedFileMetadata)
        controller.enterPressed()
        XCTAssertTrue(opened.isEmpty)

        await settleAsyncTasks { self.fileIndex.hasSuspendedSearch }
        fileIndex.resumeSuspendedSearch(with: [])
        await settleAsyncTasks { !self.fileIndex.hasSuspendedSearch }
        XCTAssertTrue(controller.rows.isEmpty)
    }

    func testPreviewUpgradesDirectoryFallbackIconWhenIconCacheFinishes() async {
        fileIndex.defaultSearchResults = [
            LauncherFileMatch(file: LauncherFileFixtures.docsFolder, score: 160, matchedUTF16Ranges: [])
        ]
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("docs")
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.docsFolder }

        // Initial pass: icon cache miss -> generic fallback symbol
        controller.refreshFilePreview(iconProvider: { _ in nil }, scale: 2.0)
        let realIcon = NSImage(size: NSSize(width: 64, height: 64))
        XCTAssertNotEqual(controller.filePreviewModel?.visual, .icon(realIcon))

        // Icon cache finishes -> preview upgrades from fallback symbol to real folder icon
        controller.refreshFilePreview(iconProvider: { _ in realIcon }, scale: 2.0)
        XCTAssertEqual(controller.filePreviewModel?.visual, .icon(realIcon))
    }

    func testTabAndRailModeSwitchPreserveAndHighlightQueryWhileModeEntryClearsIt() async {
        fileIndex.setResults([LauncherFileFixtures.sampleMatches()[0]], forQuery: "rekku")
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .all)
        controller.setQuery("rekku")

        // Tab from All -> Files preserves "rekku", marks select-all, and runs file search for "rekku".
        controller.cycleMode(forward: true)
        XCTAssertEqual(controller.mode, .files)
        XCTAssertEqual(controller.query, "rekku")
        XCTAssertTrue(controller.consumeSelectAllFlag())
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.launcherDoc }
        XCTAssertEqual(fileIndex.searchQueries.last, "rekku")

        // Clicking rail pill back to All preserves "rekku" and highlights it; clicking active pill is a no-op.
        controller.selectModeFromRail(.all)
        XCTAssertEqual(controller.mode, .all)
        XCTAssertEqual(controller.query, "rekku")
        XCTAssertTrue(controller.consumeSelectAllFlag())
        controller.selectModeFromRail(.all)
        XCTAssertFalse(controller.consumeSelectAllFlag())

        // Picking "File Search" command row clears the mode-name query.
        controller.setQuery("file search")
        XCTAssertEqual(controller.selectedItem?.id, LauncherItem.filesModeEntry.id)
        controller.enterPressed()
        XCTAssertEqual(controller.mode, .files)
        XCTAssertEqual(controller.query, "")
        XCTAssertFalse(controller.consumeSelectAllFlag())
    }

    func testSystemFileContentLoaderReadsBoundedTextRejectsBinariesListsFoldersAndSkipsDataless() async throws {
        // 1. Bounded UTF-8 text with multi-byte emoji at truncation boundary + CRLF normalization.
        let swiftFile = tempDir.appendingPathComponent("Sample.swift")
        try "import Cocoa\r\n// café 🔥\r\nlet x = \"trailing\\".write(to: swiftFile, atomically: true, encoding: .utf8)
        let truncated = SystemFileContentLoader.readBoundedUTF8Text(
            at: swiftFile,
            language: .code(.swift),
            maxBytes: 22,
            maxLines: 50
        )
        if case .text(let snippet, let lang, let isTruncated) = truncated {
            XCTAssertEqual(lang, .code(.swift))
            XCTAssertTrue(isTruncated)
            XCTAssertTrue(snippet.hasPrefix("import Cocoa\n"))
            XCTAssertFalse(snippet.contains("\r"))
        } else {
            XCTFail("Expected bounded text preview, got \(String(describing: truncated))")
        }

        // Highlighter must never crash on trailing backslash escape at EOF.
        let full = SystemFileContentLoader.readBoundedUTF8Text(at: swiftFile, language: .code(.swift), maxBytes: 4096, maxLines: 50)
        if case .text(let fullText, let lang, let isTruncated) = full {
            XCTAssertFalse(isTruncated)
            let styled = LauncherSyntaxHighlighter.attributedString(for: fullText, language: lang, fontSize: 12)
            XCTAssertEqual(styled.string, fullText)
        } else {
            XCTFail("Expected full text preview")
        }

        // 2. Misnamed binary with NUL byte is rejected cleanly.
        let fakeText = tempDir.appendingPathComponent("binary.txt")
        try Data([0x48, 0x69, 0x00, 0x7F]).write(to: fakeText)
        XCTAssertNil(SystemFileContentLoader.readBoundedUTF8Text(at: fakeText, language: .plainText, maxBytes: 1024, maxLines: 50))

        // 3. Folder peek sorts directories first, skips .DS_Store & dotfiles, and reports totalCount.
        let folder = tempDir.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Sources", isDirectory: true), withIntermediateDirectories: true)
        try "readme".write(to: folder.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "data".write(to: folder.appendingPathComponent("App.swift"), atomically: true, encoding: .utf8)
        try "junk".write(to: folder.appendingPathComponent(".DS_Store"), atomically: true, encoding: .utf8)
        let folderResult = SystemFileContentLoader.loadFolderEntries(at: folder, maxEntries: 2)
        if case .folder(let entries, let totalCount) = folderResult {
            XCTAssertEqual(totalCount, 3)
            XCTAssertEqual(entries.map(\.name), ["Sources", "App.swift"])
            XCTAssertEqual(entries.map(\.isDirectory), [true, false])
        } else {
            XCTFail("Expected folder preview")
        }

        // 4. Dataless file skips disk read entirely.
        let datalessChecked = OSAllocatedUnfairLock(initialState: false)
        let loader = SystemFileContentLoader(isDatalessOnDisk: { _ in
            datalessChecked.withLock { $0 = true }
            return true
        })
        let meta = LauncherFileMetadata(
            url: swiftFile,
            name: "Sample.swift",
            parentPath: tempDir.path,
            isDirectory: false,
            isDataless: false,
            size: 40,
            modifiedAt: Date()
        )
        let received = await withCheckedContinuation { continuation in
            _ = loader.loadContent(for: meta, scope: .expanded) { result in
                continuation.resume(returning: result)
            }
        }
        XCTAssertTrue(datalessChecked.withLock { $0 })
        XCTAssertEqual(received, .dataless)
    }

    func testInlinePreviewPaneAndExpandedPreviewRenderTextAndFolderContents() {
        let inlinePane = LauncherFilePreviewPane(reduceMotion: { true })
        let codeModel = LauncherFileSession.makePreviewModel(
            for: LauncherFileFixtures.panelSwift,
            visual: .text("let hello = 1", language: .code(.swift), truncated: true)
        )
        inlinePane.update(codeModel, animated: false)
        XCTAssertEqual(inlinePane.displayedText, "let hello = 1")
        XCTAssertEqual(inlinePane.displayedFolderRowCount, 0)

        let folderModel = LauncherFileSession.makePreviewModel(
            for: LauncherFileFixtures.docsFolder,
            visual: .folder(
                entries: [
                    LauncherFolderPreviewEntry(name: "launcher.md", isDirectory: false, size: 18_420, modifiedAt: LauncherFileFixtures.modifiedDate),
                    LauncherFolderPreviewEntry(name: "guides", isDirectory: true, size: nil, modifiedAt: nil),
                ],
                totalCount: 5
            )
        )
        inlinePane.update(folderModel, animated: false)
        XCTAssertNil(inlinePane.displayedText)
        XCTAssertEqual(inlinePane.displayedFolderRowCount, 3, "2 entries + 1 overflow caption row")

        let expanded = LauncherExpandedFilePreviewView(reduceMotion: { true })
        expanded.frame = NSRect(x: 0, y: 0, width: 660, height: 420)
        let longCode = (1...80).map { "let line\($0) = \($0)" }.joined(separator: "\n")
        let longModel = LauncherFileSession.makePreviewModel(
            for: LauncherFileFixtures.panelSwift,
            visual: .text(longCode, language: .code(.swift), truncated: false)
        )
        expanded.update(longModel, animated: false)
        expanded.layoutSubtreeIfNeeded()
        XCTAssertEqual(expanded.displayedText, longCode)
        XCTAssertFalse(expanded.isShowingQuickLook)

        // Keyboard arrow/page/top/bottom scrolling moves the native scroll view cleanly.
        XCTAssertEqual(expanded.nativeScrollOffsetY, 0)
        expanded.scrollBody(points: 44)
        XCTAssertGreaterThan(expanded.nativeScrollOffsetY, 0)
        expanded.scrollBodyToTop()
        XCTAssertEqual(expanded.nativeScrollOffsetY, 0)

        expanded.update(folderModel, animated: false)
        XCTAssertNil(expanded.displayedText)
        XCTAssertEqual(expanded.displayedFolderRowCount, 3)

        expanded.clear()
        XCTAssertNil(expanded.displayedText)
        XCTAssertEqual(expanded.displayedFolderRowCount, 0)
    }

    func testRecomputeCollapsesExpandedPreviewWhenSelectedFileDisappearsAndBackspaceClosesPreviewFirst() async {
        contentLoader.resultsByPath[LauncherFileFixtures.launcherDoc.path] = .text("# Doc", language: .markdown, truncated: false)
        fileIndex.defaultSearchResults = [LauncherFileFixtures.sampleMatches()[0]]
        fileIndex.recentResults = [LauncherFileFixtures.launcherDoc]
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .all)
        controller.cycleMode(forward: true)
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.launcherDoc }

        // Backspace on empty query while expanded closes expanded preview without exiting Files mode.
        controller.toggleQuickLook()
        XCTAssertTrue(controller.isExpandedFilePreviewOpen)
        XCTAssertTrue(controller.handleBackspaceOnEmptyQuery())
        XCTAssertFalse(controller.isExpandedFilePreviewOpen)
        XCTAssertEqual(controller.mode, .files)

        // When recompute changes selection away from the expanded file (e.g. clearHistory in All mode
        // or same-mode setMode), expanded preview collapses so Return never acts on a mismatched item.
        controller.toggleQuickLook()
        XCTAssertTrue(controller.isExpandedFilePreviewOpen)
        controller.setMode(.files, query: "")
        XCTAssertFalse(controller.isExpandedFilePreviewOpen)
    }

    func testContentLoaderCancellationStaleCallbacksFallbackAndExpandedDatalessPropagation() async {
        contentLoader.automaticResult = nil
        thumbnailLoader.automaticResult = nil
        fileIndex.defaultSearchResults = [
            LauncherFileFixtures.sampleMatches()[0],
            LauncherFileFixtures.sampleMatches()[1],
        ]
        let controller = makeController()
        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("launcher")
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.launcherDoc }

        // 1. Switching selection cancels in-flight inline content load and ignores stale result.
        controller.refreshFilePreview(iconProvider: { _ in nil }, scale: 2.0)
        XCTAssertEqual(contentLoader.requests, [
            FakeFileContentLoader.Request(path: LauncherFileFixtures.launcherDoc.path, scope: .inline)
        ])

        controller.moveSelectionDown()
        controller.refreshFilePreview(iconProvider: { _ in nil }, scale: 2.0)
        XCTAssertEqual(contentLoader.cancelledCount, 1)

        contentLoader.finishNext(with: .text("stale doc", language: .markdown, truncated: false))
        XCTAssertEqual(controller.filePreviewModel?.name, LauncherFileFixtures.panelSwift.name)
        XCTAssertNotEqual(controller.filePreviewModel?.visual, .text("stale doc", language: .markdown, truncated: false))

        // 2. Inline .unavailable on a misnamed text/code file falls back to thumbnailLoader.
        contentLoader.finishNext(with: .unavailable)
        XCTAssertEqual(thumbnailLoader.requestedPaths, [LauncherFileFixtures.panelSwift.path])
        let thumb = NSImage(size: NSSize(width: 48, height: 48))
        thumbnailLoader.finishNext(with: .thumbnail(thumb))
        XCTAssertEqual(controller.filePreviewModel?.visual, .thumbnail(thumb))

        // 3. Expanded load discovering .dataless updates both expanded and inline models and drops Quick Look.
        controller.toggleQuickLook()
        XCTAssertTrue(controller.isExpandedFilePreviewOpen)
        contentLoader.finishNext(with: .dataless)
        XCTAssertEqual(controller.expandedFilePreviewModel?.visual, .iCloudPlaceholder)
        XCTAssertEqual(controller.filePreviewModel?.visual, .iCloudPlaceholder)
        XCTAssertEqual(controller.selectedFileMetadata?.isDataless, true)
        controller.toggleActionMenu()
        XCTAssertFalse(controller.actionMenuItems.contains { $0.id == "secondary.quickLook" })
    }

    func testExactLineLimitUTF8RejectionImageDimensionsAndInertContentLoader() throws {
        // Exact maxLines + trailing newline must NOT report truncated.
        let exactLines = tempDir.appendingPathComponent("exact.txt")
        try "line 1\nline 2\nline 3\n".write(to: exactLines, atomically: true, encoding: .utf8)
        let exactResult = SystemFileContentLoader.readBoundedUTF8Text(
            at: exactLines,
            language: .plainText,
            maxBytes: 1024,
            maxLines: 3
        )
        XCTAssertEqual(exactResult, .text("line 1\nline 2\nline 3\n", language: .plainText, truncated: false))

        let overLimit = SystemFileContentLoader.readBoundedUTF8Text(
            at: exactLines,
            language: .plainText,
            maxBytes: 1024,
            maxLines: 2
        )
        XCTAssertEqual(overLimit, .text("line 1\nline 2", language: .plainText, truncated: true))

        // Invalid UTF-8 lead bytes (0xC0, 0xFF) at truncation boundary are NOT silently stripped.
        XCTAssertEqual(SystemFileContentLoader.trimIncompleteTrailingUTF8([0x41, 0xFF], length: 2), 2)
        XCTAssertEqual(SystemFileContentLoader.trimIncompleteTrailingUTF8([0x41, 0xC0], length: 2), 2)
        // Valid incomplete 4-byte emoji lead byte IS trimmed cleanly.
        XCTAssertEqual(SystemFileContentLoader.trimIncompleteTrailingUTF8([0x41, 0xF0, 0x9F], length: 3), 1)

        // Header-only PNG image dimensions.
        let pngURL = tempDir.appendingPathComponent("pixel.png")
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 32,
            pixelsHigh: 18,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try pngData.write(to: pngURL)
        XCTAssertEqual(
            SystemFileContentLoader.readImageDimensions(at: pngURL),
            LauncherImageDimensions(width: 32, height: 18)
        )

        // InertFileContentLoader never returns .quickLookReady (keeps tests & previews isolated from QL XPC).
        var inertResult: LauncherFileContentResult?
        _ = InertFileContentLoader().loadContent(for: LauncherFileFixtures.designPDF, scope: .expanded) {
            inertResult = $0
        }
        XCTAssertEqual(inertResult, .unavailable)
    }

    func testLanguageDetectionAndSyntaxHighlighterEdgeCases() {
        let makefile = LauncherFileMetadata(url: URL(fileURLWithPath: "/tmp/Makefile"), name: "Makefile", parentPath: "/tmp", isDirectory: false, isDataless: false, size: 10, modifiedAt: nil)
        let appBundle = LauncherFileMetadata(url: URL(fileURLWithPath: "/Applications/Safari.app"), name: "Safari.app", parentPath: "/Applications", isDirectory: true, isDataless: false, size: 0, modifiedAt: nil)
        XCTAssertEqual(LauncherCodeLanguage.detect(for: makefile), .code(.hashScript))
        XCTAssertTrue(LauncherCodeLanguage.isPackageDirectory(appBundle))
        XCTAssertNil(LauncherCodeLanguage.detect(for: LauncherFileFixtures.designPDF))

        // Unterminated comments, JSON keys vs values, markdown fences/code spans, and minified fallback.
        let json = "{\"key\": \"val\", \"ok\": true}"
        let jsonStyled = LauncherSyntaxHighlighter.attributedString(for: json, language: .code(.json), fontSize: 12)
        XCTAssertEqual(jsonStyled.string, json)

        let unterminated = "/* unterminated comment with 🔥"
        let swiftStyled = LauncherSyntaxHighlighter.attributedString(for: unterminated, language: .code(.swift), fontSize: 12)
        XCTAssertEqual(swiftStyled.string, unterminated)

        let html = "<!-- unterminated <div"
        let htmlStyled = LauncherSyntaxHighlighter.attributedString(for: html, language: .code(.markup), fontSize: 12)
        XCTAssertEqual(htmlStyled.string, html)

        let md = "# Title\n- `code` item\n```\nlet a = 1\n```"
        let mdStyled = LauncherSyntaxHighlighter.attributedString(for: md, language: .markdown, fontSize: 12)
        XCTAssertEqual(mdStyled.string, md)

        let minified = String(repeating: "a", count: 2_500)
        let minStyled = LauncherSyntaxHighlighter.attributedString(for: minified, language: .code(.cLike), fontSize: 12)
        XCTAssertEqual(minStyled.string, minified)
    }

    func testPanelCommandRoutingScrollsExpandedPreviewAndValidatesQuickLookMenuItem() async {
        let longCode = (1...80).map { "let line\($0) = \($0)" }.joined(separator: "\n")
        contentLoader.resultsByPath[LauncherFileFixtures.launcherDoc.path] = .text(longCode, language: .markdown, truncated: false)
        fileIndex.defaultSearchResults = [
            LauncherFileFixtures.sampleMatches()[0],
            LauncherFileFixtures.sampleMatches()[1],
        ]
        let controller = makeController()
        let panel = LauncherPanel(
            controller: controller,
            screens: FakeScreens(),
            iconCache: LauncherIconCache(loader: { _ in nil }),
            reduceMotion: { true }
        )
        defer { panel.close() }
        panel.bindController()

        let qlMenuItem = NSMenuItem(
            title: "Quick Look",
            action: #selector(LauncherCommandHandling.toggleLauncherQuickLook(_:)),
            keyEquivalent: "y"
        )

        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("launcher")
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.launcherDoc }
        XCTAssertTrue(panel.validateMenuItem(qlMenuItem))

        panel.toggleLauncherQuickLook(nil)
        XCTAssertTrue(controller.isExpandedFilePreviewOpen)
        XCTAssertTrue(panel.validateMenuItem(qlMenuItem))

        let editor = NSTextView()
        XCTAssertTrue(panel.control(panel.searchField, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
        XCTAssertTrue(panel.control(panel.searchField, textView: editor, doCommandBy: #selector(NSResponder.scrollPageDown(_:))))
        XCTAssertTrue(panel.control(panel.searchField, textView: editor, doCommandBy: #selector(NSResponder.scrollPageUp(_:))))
        XCTAssertEqual(controller.selectedFileMetadata, LauncherFileFixtures.launcherDoc, "Scrolling commands must not jump to next file")

        // When ⌘K action menu opens over expanded preview, moveDown navigates the menu instead.
        panel.toggleLauncherActions(nil)
        XCTAssertTrue(controller.isActionMenuOpen)
        XCTAssertEqual(controller.actionMenuSelectionIndex, 0)
        XCTAssertTrue(panel.control(panel.searchField, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
        XCTAssertEqual(controller.actionMenuSelectionIndex, 1)
    }

    func testContentLoaderBlocksSymlinkEscapesIntoExcludedMeetingsFolder() async throws {
        let meetingsDir = tempDir.appendingPathComponent("meetings", isDirectory: true)
        let sessionDir = meetingsDir.appendingPathComponent("2026-12-16", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let secretSummary = sessionDir.appendingPathComponent("summary.md")
        try "# Confidential summary".write(to: secretSummary, atomically: true, encoding: .utf8)
        let secretPDF = sessionDir.appendingPathComponent("deck.pdf")
        try Data("pdf".utf8).write(to: secretPDF)

        let publicDir = tempDir.appendingPathComponent("public", isDirectory: true)
        try FileManager.default.createDirectory(at: publicDir, withIntermediateDirectories: true)
        let fileSymlink = publicDir.appendingPathComponent("leak.md")
        try FileManager.default.createSymbolicLink(at: fileSymlink, withDestinationURL: secretSummary)
        let dirSymlink = publicDir.appendingPathComponent("leak-dir")
        try FileManager.default.createSymbolicLink(at: dirSymlink, withDestinationURL: sessionDir)

        let loader = SystemFileContentLoader(excludedFolder: meetingsDir, isDatalessOnDisk: { _ in false })

        let leakFileMeta = LauncherFileMetadata(
            url: fileSymlink,
            name: "leak.md",
            parentPath: publicDir.path,
            isDirectory: false,
            isDataless: false,
            size: 24,
            modifiedAt: Date()
        )
        let inlineLeak = await withCheckedContinuation { continuation in
            _ = loader.loadContent(for: leakFileMeta, scope: .inline) { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(inlineLeak, .unavailable)

        let expandedPDFViaSymlinkDir = LauncherFileMetadata(
            url: dirSymlink.appendingPathComponent("deck.pdf"),
            name: "deck.pdf",
            parentPath: dirSymlink.path,
            isDirectory: false,
            isDataless: false,
            size: 3,
            modifiedAt: Date()
        )
        let expandedLeak = await withCheckedContinuation { continuation in
            _ = loader.loadContent(for: expandedPDFViaSymlinkDir, scope: .expanded) { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(expandedLeak, .unavailable)

        let leakFolderMeta = LauncherFileMetadata(
            url: dirSymlink,
            name: "leak-dir",
            parentPath: publicDir.path,
            isDirectory: true,
            isDataless: false,
            size: 0,
            modifiedAt: Date()
        )
        let folderLeak = await withCheckedContinuation { continuation in
            _ = loader.loadContent(for: leakFolderMeta, scope: .inline) { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(folderLeak, .unavailable)
    }

    func testContentLoaderQuickLookReturnsDatalessWhenPackageContainsDatalessInnerEntry() async throws {
        let evictedPkg = tempDir.appendingPathComponent("Roadmap.key", isDirectory: true)
        let evictedDataDir = evictedPkg.appendingPathComponent("Data", isDirectory: true)
        try FileManager.default.createDirectory(at: evictedDataDir, withIntermediateDirectories: true)
        try Data("index".utf8).write(to: evictedPkg.appendingPathComponent("Index.zip"))
        try Data("video".utf8).write(to: evictedDataDir.appendingPathComponent("demo.mov"))

        let localPkg = tempDir.appendingPathComponent("Notes.pages", isDirectory: true)
        try FileManager.default.createDirectory(at: localPkg, withIntermediateDirectories: true)
        try Data("index".utf8).write(to: localPkg.appendingPathComponent("Index.zip"))

        let loader = SystemFileContentLoader(isDatalessOnDisk: { url in
            url.lastPathComponent == "demo.mov"
        })

        let evictedMeta = LauncherFileMetadata(
            url: evictedPkg,
            name: "Roadmap.key",
            parentPath: tempDir.path,
            isDirectory: true,
            isDataless: false,
            size: 0,
            modifiedAt: Date()
        )
        let evictedResult = await withCheckedContinuation { continuation in
            _ = loader.loadContent(for: evictedMeta, scope: .expanded) { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(evictedResult, .dataless)

        let localMeta = LauncherFileMetadata(
            url: localPkg,
            name: "Notes.pages",
            parentPath: tempDir.path,
            isDirectory: true,
            isDataless: false,
            size: 0,
            modifiedAt: Date()
        )
        let localResult = await withCheckedContinuation { continuation in
            _ = loader.loadContent(for: localMeta, scope: .expanded) { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(localResult, .quickLookReady(localPkg, dimensions: nil))
    }

    func testNaturalLanguageFileQueryWiresParsedQueryToFileIndex() async throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        cal.firstWeekday = 2
        let fixedNow = cal.date(from: DateComponents(
            calendar: cal, timeZone: cal.timeZone, year: 2026, month: 12, day: 16, hour: 14
        ))!
        let expectedRange = LauncherFileDateRange(
            start: cal.date(from: DateComponents(calendar: cal, timeZone: cal.timeZone, year: 2026, month: 12, day: 7))!,
            end: cal.date(from: DateComponents(calendar: cal, timeZone: cal.timeZone, year: 2026, month: 12, day: 14))!
        )

        let controller = LauncherController(
            appIndex: appIndex,
            runningApps: runningApps,
            meetingsFolder: { [unowned self] in self.tempDir },
            refreshMeetings: { _, done in done([]) },
            frecencyStore: frecencyStore,
            now: { fixedNow },
            calendar: cal,
            actions: .inert,
            emojiIndex: LauncherEmojiIndex(entries: LauncherEmojiFixtures.sampleEntries()),
            emojiInserter: .inert(),
            fileIndex: fileIndex,
            thumbnailLoader: thumbnailLoader,
            contentLoader: contentLoader
        )

        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("pdf invoice last week")
        await settleAsyncTasks { self.fileIndex.searchRequests.count == 1 }

        let structured = try XCTUnwrap(fileIndex.searchRequests.last)
        XCTAssertEqual(structured.raw, "pdf invoice last week")
        XCTAssertEqual(
            structured.parsed,
            LauncherParsedFileQuery(
                kind: LauncherFileKindFilter(extensions: ["pdf"]),
                modifiedRange: expectedRange,
                keywords: ["invoice"]
            )
        )

        controller.setQuery("launcher")
        await settleAsyncTasks { self.fileIndex.searchRequests.count == 2 }

        let plain = try XCTUnwrap(fileIndex.searchRequests.last)
        XCTAssertEqual(plain, .literal("launcher"))
    }

    func testPlainQueriesUseLauncherRankerTieBreakWhileStructuredQueriesPreserveIndexOrder() async {
        let zebraPlain = LauncherFileMetadata(
            url: URL(fileURLWithPath: "/Users/test/work/zebra-report.txt"),
            name: "zebra-report.txt",
            parentPath: "~/work",
            isDirectory: false,
            isDataless: false,
            size: 100,
            modifiedAt: LauncherFileFixtures.modifiedDate
        )
        let alphaPlain = LauncherFileMetadata(
            url: URL(fileURLWithPath: "/Users/test/work/alpha-report.txt"),
            name: "alpha-report.txt",
            parentPath: "~/work",
            isDirectory: false,
            isDataless: false,
            size: 100,
            modifiedAt: LauncherFileFixtures.modifiedDate.addingTimeInterval(-3600)
        )
        fileIndex.setResults([
            LauncherFileMatch(file: zebraPlain, score: 200, matchedUTF16Ranges: []),
            LauncherFileMatch(file: alphaPlain, score: 200, matchedUTF16Ranges: []),
        ], forQuery: "report")

        let zebraPDF = LauncherFileMetadata(
            url: URL(fileURLWithPath: "/Users/test/work/zebra.pdf"),
            name: "zebra.pdf",
            parentPath: "~/work",
            isDirectory: false,
            isDataless: false,
            size: 100,
            modifiedAt: LauncherFileFixtures.modifiedDate
        )
        let alphaPDF = LauncherFileMetadata(
            url: URL(fileURLWithPath: "/Users/test/work/alpha.pdf"),
            name: "alpha.pdf",
            parentPath: "~/work",
            isDirectory: false,
            isDataless: false,
            size: 100,
            modifiedAt: LauncherFileFixtures.modifiedDate.addingTimeInterval(-3600)
        )
        fileIndex.setResults([
            LauncherFileMatch(file: zebraPDF, score: 0, matchedUTF16Ranges: []),
            LauncherFileMatch(file: alphaPDF, score: 0, matchedUTF16Ranges: []),
        ], forQuery: "pdf last week")

        let controller = makeController()

        // Plain query in Files mode: equal scores break with LauncherRanker.tieBreak (alphabetical).
        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("report")
        await settleAsyncTasks { controller.visibleItems.count == 2 }
        XCTAssertEqual(controller.visibleItems.map(\.title), ["alpha-report.txt", "zebra-report.txt"])

        // Plain query in All mode: equal scores also break with LauncherRanker.tieBreak.
        controller.prepareForPresentation(initialMode: .all)
        controller.setQuery("report")
        await settleAsyncTasks {
            controller.visibleItems.filter { $0.category == .file }.count == 2
        }
        let rootPlainTitles = controller.visibleItems.filter { $0.category == .file }.map(\.title)
        XCTAssertEqual(rootPlainTitles, ["alpha-report.txt", "zebra-report.txt"])

        // Structured query in Files mode: equal scores preserve index recency order.
        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("pdf last week")
        await settleAsyncTasks { controller.visibleItems.count == 2 }
        XCTAssertEqual(controller.visibleItems.map(\.title), ["zebra.pdf", "alpha.pdf"])
    }
}
