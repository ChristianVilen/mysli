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

        // ⌘Y expanded preview stays inside Launcher (does NOT dismiss) and tracks selection changes
        contentLoader.resultsByPath[LauncherFileFixtures.launcherDoc.path] = .text("# Launcher", language: .markdown, truncated: false)
        contentLoader.resultsByPath[LauncherFileFixtures.panelSwift.path] = .text("final class LauncherPanel {}", language: .code(.swift), truncated: false)
        var dismissed = false
        controller.onPanelShouldClose = { dismissed = true }
        controller.prepareForPresentation(initialMode: .files)
        controller.setQuery("launcher")
        await settleAsyncTasks { controller.selectedFileMetadata == LauncherFileFixtures.launcherDoc }

        controller.toggleQuickLook()
        XCTAssertFalse(dismissed)
        XCTAssertTrue(controller.isExpandedFilePreviewOpen)
        XCTAssertEqual(controller.expandedFilePreviewModel?.visual, .text("# Launcher", language: .markdown, truncated: false))
        XCTAssertEqual(controller.expandedFilePreviewPosition, LauncherFilePreviewPosition(index: 0, count: 3))

        controller.moveSelectionDown()
        controller.refreshFilePreview(iconProvider: { _ in nil }, scale: 2.0)
        XCTAssertEqual(controller.expandedFilePreviewModel?.name, LauncherFileFixtures.panelSwift.name)
        XCTAssertEqual(controller.expandedFilePreviewModel?.visual, .text("final class LauncherPanel {}", language: .code(.swift), truncated: false))
        XCTAssertEqual(controller.expandedFilePreviewPosition, LauncherFilePreviewPosition(index: 1, count: 3))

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

    func testExpandedPreviewInAllModeStepsOnlyAcrossFileRows() async {
        contentLoader.resultsByPath[LauncherFileFixtures.launcherDoc.path] = .text("# Doc", language: .markdown, truncated: false)
        contentLoader.resultsByPath[LauncherFileFixtures.panelSwift.path] = .text("let x = 1", language: .code(.swift), truncated: false)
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
        XCTAssertEqual(controller.expandedFilePreviewPosition, LauncherFilePreviewPosition(index: 0, count: 2))

        // Arrow Up at first file stays clamped on file rows (does not jump into Safari app row)
        controller.moveSelectionUp()
        XCTAssertEqual(controller.selectedFileMetadata, LauncherFileFixtures.launcherDoc)
        XCTAssertTrue(controller.isExpandedFilePreviewOpen)

        // Arrow Down moves to second file and clamps there
        controller.moveSelectionDown()
        XCTAssertEqual(controller.selectedFileMetadata, LauncherFileFixtures.panelSwift)
        XCTAssertEqual(controller.expandedFilePreviewPosition, LauncherFilePreviewPosition(index: 1, count: 2))
        controller.moveSelectionDown()
        XCTAssertEqual(controller.selectedFileMetadata, LauncherFileFixtures.panelSwift)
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
        expanded.update(codeModel, position: LauncherFilePreviewPosition(index: 0, count: 2), animated: false)
        XCTAssertEqual(expanded.displayedText, "let hello = 1")
        XCTAssertFalse(expanded.isShowingQuickLook)

        expanded.update(folderModel, position: LauncherFilePreviewPosition(index: 1, count: 2), animated: false)
        XCTAssertNil(expanded.displayedText)
        XCTAssertEqual(expanded.displayedFolderRowCount, 3)

        expanded.clear()
        XCTAssertNil(expanded.displayedText)
        XCTAssertEqual(expanded.displayedFolderRowCount, 0)
    }
}
