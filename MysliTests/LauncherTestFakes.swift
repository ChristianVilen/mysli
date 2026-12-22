import Cocoa
import Foundation
import os
@testable import Mysli

@MainActor
final class FakeAppDiscoverer: LauncherAppDiscovering {
    private struct FallbackState: Sendable {
        var records: [LauncherAppRecord]
        var scanCount = 0
    }

    let startResult: Bool
    private let fallbackState: OSAllocatedUnfairLock<FallbackState>
    private(set) var startCount = 0
    private(set) var stopCount = 0
    var didStop: Bool { stopCount > 0 }
    private var onUpdate: (@MainActor ([LauncherAppRecord]) -> Void)?

    var fallbackRecords: [LauncherAppRecord] {
        get { fallbackState.withLock { $0.records } }
        set { fallbackState.withLock { $0.records = newValue } }
    }

    var fallbackScanCount: Int {
        fallbackState.withLock { $0.scanCount }
    }

    init(startResult: Bool = true, fallbackRecords: [LauncherAppRecord] = []) {
        self.startResult = startResult
        self.fallbackState = OSAllocatedUnfairLock(initialState: FallbackState(records: fallbackRecords))
    }

    func start(onUpdate: @escaping @MainActor ([LauncherAppRecord]) -> Void) -> Bool {
        startCount += 1
        self.onUpdate = onUpdate
        return startResult
    }

    func stop() {
        stopCount += 1
        onUpdate = nil
    }

    func makeFallbackScanner() -> @Sendable () -> [LauncherAppRecord] {
        let state = fallbackState
        return {
            state.withLock {
                $0.scanCount += 1
                return $0.records
            }
        }
    }

    func emit(_ records: [LauncherAppRecord]) {
        onUpdate?(records)
    }
}

final class FakeRunningAppController: LauncherRunningAppControlling {
    var apps: [LauncherRunningApp]
    private(set) var quitCalls: [String] = []
    private(set) var hideCalls: [String] = []
    private(set) var forceQuitCalls: [String] = []
    private(set) var recordedCalls: [String] = []

    init(apps: [LauncherRunningApp] = []) {
        self.apps = apps
    }

    func runningApps() -> [LauncherRunningApp] { apps }

    func quitApp(bundleID: String?, bundleURL: URL?) -> Bool {
        let key = bundleID ?? bundleURL?.path ?? ""
        quitCalls.append(key)
        recordedCalls.append("quit:\(key)")
        return true
    }

    func hideApp(bundleID: String?, bundleURL: URL?) -> Bool {
        let key = bundleID ?? bundleURL?.path ?? ""
        hideCalls.append(key)
        recordedCalls.append("hide:\(key)")
        return true
    }

    func forceQuitApp(bundleID: String?, bundleURL: URL?) -> Bool {
        let key = bundleID ?? bundleURL?.path ?? ""
        forceQuitCalls.append(key)
        recordedCalls.append("forceQuit:\(key)")
        return true
    }
}

final class FakeUnicodeSender: UnicodeKeystrokeSending {
    var sent: [String] = []
    var errorToThrow: Error?

    func sendUnicode(_ text: String) throws {
        sent.append(text)
        if let errorToThrow {
            throw errorToThrow
        }
    }
}

@MainActor
final class FakeEmojiPasteboard: DictationPasting {
    var isBusy = false
    var pasted: [PasteText] = []
    var errorToThrow: Error?
    var onPaste: (() -> Void)?

    func paste(_ text: PasteText) async throws {
        pasted.append(text)
        onPaste?()
        if let errorToThrow {
            throw errorToThrow
        }
    }

    func whenIdle() async {}
}

enum LauncherEmojiFixtures {
    static func sampleEntries() -> [LauncherEmojiEntry] {
        var entries: [LauncherEmojiEntry] = []
        // 13 Smileys (row 0: 0...9, row 1: 10...12) to test multi-row + short-row 2D navigation.
        let smileys: [(String, String, [String])] = [
            ("😀", "Grinning Face", ["smile", "happy"]),
            ("😃", "Grinning Face with Big Eyes", ["smile", "happy"]),
            ("😄", "Grinning Face with Smiling Eyes", ["laugh"]),
            ("😁", "Beaming Face", ["grin"]),
            ("😆", "Grinning Squinting Face", ["haha"]),
            ("😅", "Grinning Face with Sweat", ["phew"]),
            ("🤣", "Rolling on the Floor Laughing", ["rofl"]),
            ("😂", "Face with Tears of Joy", ["lol"]),
            ("🙂", "Slightly Smiling Face", ["smile"]),
            ("🙃", "Upside-Down Face", ["silly"]),
            ("😉", "Winking Face", ["wink"]),
            ("😊", "Smiling Face with Smiling Eyes", ["blush"]),
            ("😇", "Smiling Face with Halo", ["angel"]),
        ]
        for (glyph, name, keywords) in smileys {
            entries.append(LauncherEmojiEntry(baseGlyph: glyph, name: name, keywords: keywords, category: .smileys))
        }
        entries.append(LauncherEmojiEntry(
            baseGlyph: "👍",
            name: "Thumbs Up",
            keywords: ["yes", "approve", "ok"],
            category: .people,
            skinToneVariants: ["👍🏻", "👍🏼", "👍🏽", "👍🏾", "👍🏿"]
        ))
        entries.append(LauncherEmojiEntry(
            baseGlyph: "👋",
            name: "Waving Hand",
            keywords: ["hello", "wave"],
            category: .people,
            skinToneVariants: ["👋🏻", "👋🏼", "👋🏽", "👋🏾", "👋🏿"]
        ))
        entries.append(LauncherEmojiEntry(
            baseGlyph: "🔥",
            name: "Fire",
            keywords: ["flame", "hot", "lit"],
            category: .nature
        ))
        entries.append(LauncherEmojiEntry(
            baseGlyph: "⌘",
            name: "Command Key",
            keywords: ["cmd", "mac", "shortcut"],
            category: .symbols,
            isSymbol: true
        ))
        entries.append(LauncherEmojiEntry(
            baseGlyph: "→",
            name: "Rightwards Arrow",
            keywords: ["arrow", "right"],
            category: .symbols,
            isSymbol: true
        ))
        return entries
    }
}

final class FakeAXMenuNode: LauncherAXMenuNode {
    private struct State {
        var readCount = 0
        var pressCount = 0
        var lastPressTimeout: Float?
    }

    private let attributes: LauncherAXMenuAttributes?
    private let pressResult: Bool
    private let onRead: (@Sendable () -> Void)?
    private let onPress: (@Sendable () -> Void)?
    private let state = OSAllocatedUnfairLock(initialState: State())

    private init(
        attributes: LauncherAXMenuAttributes?,
        pressResult: Bool,
        onRead: (@Sendable () -> Void)?,
        onPress: (@Sendable () -> Void)?
    ) {
        self.attributes = attributes
        self.pressResult = pressResult
        self.onRead = onRead
        self.onPress = onPress
    }

    convenience init(
        role: String?,
        title: String? = nil,
        isEnabled: Bool = true,
        children: [FakeAXMenuNode] = [],
        commandChar: String? = nil,
        commandModifiers: Int? = nil,
        commandVirtualKey: Int? = nil,
        commandGlyph: Int? = nil,
        pressResult: Bool = true,
        onRead: (@Sendable () -> Void)? = nil,
        onPress: (@Sendable () -> Void)? = nil
    ) {
        self.init(
            attributes: LauncherAXMenuAttributes(
                role: role,
                title: title,
                isEnabled: isEnabled,
                children: children,
                commandChar: commandChar,
                commandModifiers: commandModifiers,
                commandVirtualKey: commandVirtualKey,
                commandGlyph: commandGlyph
            ),
            pressResult: pressResult,
            onRead: onRead,
            onPress: onPress
        )
    }

    static func failingRead(onRead: (@Sendable () -> Void)? = nil) -> FakeAXMenuNode {
        FakeAXMenuNode(attributes: nil, pressResult: false, onRead: onRead, onPress: nil)
    }

    var readCount: Int { state.withLock(\.readCount) }
    var pressCount: Int { state.withLock(\.pressCount) }
    var lastPressTimeout: Float? { state.withLock(\.lastPressTimeout) }

    func readAttributes(timeout: Float) -> LauncherAXMenuAttributes? {
        state.withLock { $0.readCount += 1 }
        onRead?()
        return attributes
    }

    func press(timeout: Float) -> Bool {
        state.withLock {
            $0.pressCount += 1
            $0.lastPressTimeout = timeout
        }
        onPress?()
        return pressResult
    }
}

final class FakeMenuBarAccessibility: LauncherMenuBarAccessibility {
    private struct State {
        var isTrusted: Bool
        var trustCheckCount = 0
        var rootRequestCount = 0
        var requestedPIDs: [pid_t] = []
    }

    private let state: OSAllocatedUnfairLock<State>
    private let rootProvider: @Sendable (pid_t, Float) -> (any LauncherAXMenuNode)?

    init(
        isTrusted: Bool = true,
        root: FakeAXMenuNode? = nil
    ) {
        self.state = OSAllocatedUnfairLock(initialState: State(isTrusted: isTrusted))
        self.rootProvider = { _, _ in root }
    }

    init(
        isTrusted: Bool = true,
        rootProvider: @escaping @Sendable (pid_t, Float) -> (any LauncherAXMenuNode)?
    ) {
        self.state = OSAllocatedUnfairLock(initialState: State(isTrusted: isTrusted))
        self.rootProvider = rootProvider
    }

    var isTrusted: Bool {
        state.withLock {
            $0.trustCheckCount += 1
            return $0.isTrusted
        }
    }

    func setTrusted(_ trusted: Bool) {
        state.withLock { $0.isTrusted = trusted }
    }

    var trustCheckCount: Int { state.withLock(\.trustCheckCount) }
    var rootRequestCount: Int { state.withLock(\.rootRequestCount) }
    var requestedPIDs: [pid_t] { state.withLock(\.requestedPIDs) }

    func menuBarRoot(for pid: pid_t, timeout: Float) -> (any LauncherAXMenuNode)? {
        state.withLock {
            $0.rootRequestCount += 1
            $0.requestedPIDs.append(pid)
        }
        return rootProvider(pid, timeout)
    }
}

enum LauncherMenuFixtures {
    static let xcodeApp = LauncherFrontApp(
        pid: 5150,
        localizedName: "Xcode"
    )

    struct SampleTree {
        let root: FakeAXMenuNode
        let exportLeaf: FakeAXMenuNode
        let pdfLeaf: FakeAXMenuNode
        let buildLeaf: FakeAXMenuNode
        let reindentLeaf: FakeAXMenuNode
    }

    static func makeSampleTree(
        onPressExport: (@Sendable () -> Void)? = nil,
        onPressPDF: (@Sendable () -> Void)? = nil,
        onPressBuild: (@Sendable () -> Void)? = nil
    ) -> SampleTree {
        let exportLeaf = FakeAXMenuNode(
            role: "AXMenuItem",
            title: "Export…",
            commandChar: "e",
            commandModifiers: 1,
            onPress: onPressExport
        )
        let pdfLeaf = FakeAXMenuNode(
            role: "AXMenuItem",
            title: "PDF…",
            commandChar: "p",
            commandModifiers: 1,
            onPress: onPressPDF
        )
        let exportSubmenu = FakeAXMenuNode(role: "AXMenu", children: [pdfLeaf])
        let exportAs = FakeAXMenuNode(role: "AXMenuItem", title: "Export As", children: [exportSubmenu])
        let fileMenu = FakeAXMenuNode(role: "AXMenu", children: [exportLeaf, exportAs])
        let fileTop = FakeAXMenuNode(role: "AXMenuBarItem", title: "File", children: [fileMenu])

        let buildLeaf = FakeAXMenuNode(
            role: "AXMenuItem",
            title: "Build",
            commandChar: "b",
            commandModifiers: 0,
            onPress: onPressBuild
        )
        let productMenu = FakeAXMenuNode(role: "AXMenu", children: [buildLeaf])
        let productTop = FakeAXMenuNode(role: "AXMenuBarItem", title: "Product", children: [productMenu])

        let reindentLeaf = FakeAXMenuNode(
            role: "AXMenuItem",
            title: "Re-Indent",
            commandChar: "i",
            commandModifiers: 4 | 8
        )
        let structureMenu = FakeAXMenuNode(role: "AXMenu", children: [reindentLeaf])
        let structureItem = FakeAXMenuNode(role: "AXMenuItem", title: "Structure", children: [structureMenu])
        let editorMenu = FakeAXMenuNode(role: "AXMenu", children: [structureItem])
        let editorTop = FakeAXMenuNode(role: "AXMenuBarItem", title: "Editor", children: [editorMenu])

        let appleTop = FakeAXMenuNode(
            role: "AXMenuBarItem",
            title: "Apple",
            children: [FakeAXMenuNode(role: "AXMenu", children: [FakeAXMenuNode(role: "AXMenuItem", title: "About This Mac")])]
        )
        let root = FakeAXMenuNode(role: "AXMenuBar", children: [appleTop, fileTop, productTop, editorTop])
        return SampleTree(
            root: root,
            exportLeaf: exportLeaf,
            pdfLeaf: pdfLeaf,
            buildLeaf: buildLeaf,
            reindentLeaf: reindentLeaf
        )
    }

    static func sampleSnapshot(frontApp: LauncherFrontApp = xcodeApp) -> LauncherMenuBarSnapshot {
        LauncherMenuBarSnapshot.preview(
            frontApp: frontApp,
            items: [
                LauncherMenuBarItem(id: "menu.0", title: "Export…", path: ["File"], shortcutHint: "⇧⌘E"),
                LauncherMenuBarItem(id: "menu.1", title: "PDF…", path: ["File", "Export As"], shortcutHint: "⇧⌘P"),
                LauncherMenuBarItem(id: "menu.2", title: "Export Localizations…", path: ["Product"], shortcutHint: nil),
                LauncherMenuBarItem(id: "menu.3", title: "Build", path: ["Product"], shortcutHint: "⌘B"),
                LauncherMenuBarItem(id: "menu.4", title: "Test", path: ["Product"], shortcutHint: "⌘U"),
                LauncherMenuBarItem(id: "menu.5", title: "Re-Indent", path: ["Editor", "Structure"], shortcutHint: "⌃I"),
            ]
        )
    }
}

final class FakeLauncherFileIndex: LauncherFileIndexing {
    private struct State {
        var indexState: LauncherFileIndexState = .ready(entryCount: 4)
        var searchResultsByQuery: [String: [LauncherFileMatch]] = [:]
        var defaultSearchResults: [LauncherFileMatch] = []
        var recentResults: [LauncherFileMetadata] = []
        var searchRequests: [LauncherFileSearchQuery] = []
        var recentFrecencyInputs: [[String]] = []
        var excludedFolders: [URL] = []
        var startCount = 0
        var stopCount = 0
        var suspendedContinuations: [CheckedContinuation<[LauncherFileMatch], Never>] = []
        var suspendNextSearch = false
        var readyWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var hasReadyWaiter: Bool { lock.withLock { !$0.readyWaiters.isEmpty } }

    func waitUntilReady() async {
        await withCheckedContinuation { waiter in
            let waits = lock.withLock { state -> Bool in
                guard state.indexState == .indexing else { return false }
                state.readyWaiters.append(waiter)
                return true
            }
            if !waits { waiter.resume() }
        }
    }

    func finishIndexing(entryCount: Int) {
        let waiters = lock.withLock { state in
            state.indexState = .ready(entryCount: entryCount)
            defer { state.readyWaiters = [] }
            return state.readyWaiters
        }
        waiters.forEach { $0.resume() }
    }

    var indexState: LauncherFileIndexState {
        get { lock.withLock(\.indexState) }
        set { lock.withLock { $0.indexState = newValue } }
    }

    var defaultSearchResults: [LauncherFileMatch] {
        get { lock.withLock(\.defaultSearchResults) }
        set { lock.withLock { $0.defaultSearchResults = newValue } }
    }

    var recentResults: [LauncherFileMetadata] {
        get { lock.withLock(\.recentResults) }
        set { lock.withLock { $0.recentResults = newValue } }
    }

    var suspendNextSearch: Bool {
        get { lock.withLock(\.suspendNextSearch) }
        set { lock.withLock { $0.suspendNextSearch = newValue } }
    }

    var searchRequests: [LauncherFileSearchQuery] { lock.withLock(\.searchRequests) }
    var searchQueries: [String] { lock.withLock { $0.searchRequests.map(\.raw) } }
    var recentFrecencyInputs: [[String]] { lock.withLock(\.recentFrecencyInputs) }
    var excludedFolders: [URL] { lock.withLock(\.excludedFolders) }
    var startCount: Int { lock.withLock(\.startCount) }
    var stopCount: Int { lock.withLock(\.stopCount) }
    var hasSuspendedSearch: Bool { lock.withLock { !$0.suspendedContinuations.isEmpty } }

    func setResults(_ matches: [LauncherFileMatch], forQuery query: String) {
        lock.withLock { $0.searchResultsByQuery[query] = matches }
    }

    func resumeSuspendedSearch(with matches: [LauncherFileMatch]) {
        let cont: CheckedContinuation<[LauncherFileMatch], Never>? = lock.withLock { state in
            guard !state.suspendedContinuations.isEmpty else { return nil }
            return state.suspendedContinuations.removeFirst()
        }
        cont?.resume(returning: matches)
    }

    func start() { lock.withLock { $0.startCount += 1 } }
    func stop() { lock.withLock { $0.stopCount += 1 } }
    func updateExcludedFolder(_ url: URL) { lock.withLock { $0.excludedFolders.append(url) } }

    func search(query: LauncherFileSearchQuery, limit: Int) async -> [LauncherFileMatch] {
        let shouldSuspend: Bool = lock.withLock { state in
            state.searchRequests.append(query)
            if state.suspendNextSearch {
                state.suspendNextSearch = false
                return true
            }
            return false
        }
        if shouldSuspend {
            let resumed: [LauncherFileMatch] = await withCheckedContinuation { cont in
                lock.withLock { $0.suspendedContinuations.append(cont) }
            }
            return Array(resumed.prefix(limit))
        }
        let matches = lock.withLock { state in
            state.searchResultsByQuery[query.raw] ?? state.defaultSearchResults
        }
        return Array(matches.prefix(limit))
    }

    func recentFiles(frecencyPaths: [String], limit: Int) async -> [LauncherFileMetadata] {
        let results = lock.withLock { state -> [LauncherFileMetadata] in
            state.recentFrecencyInputs.append(frecencyPaths)
            return state.recentResults
        }
        return Array(results.prefix(limit))
    }

    func state() async -> LauncherFileIndexState {
        lock.withLock(\.indexState)
    }
}

@MainActor
final class FakeFileThumbnailLoader: LauncherFileThumbnailLoading {
    final class Token {}

    var requestedPaths: [String] = []
    var cancelledCount = 0
    var clearCacheCount = 0
    var automaticResult: LauncherFileThumbnailResult? = .unavailable
    private var pendingCompletions: [(path: String, completion: @MainActor (LauncherFileThumbnailResult) -> Void)] = []

    func loadThumbnail(
        for file: LauncherFileMetadata,
        size: CGSize,
        scale: CGFloat,
        completion: @escaping @MainActor (LauncherFileThumbnailResult) -> Void
    ) -> AnyObject? {
        requestedPaths.append(file.path)
        if let result = automaticResult {
            completion(result)
            return nil
        }
        let token = Token()
        pendingCompletions.append((file.path, completion))
        return token
    }

    func finishNext(with result: LauncherFileThumbnailResult) {
        guard !pendingCompletions.isEmpty else { return }
        let next = pendingCompletions.removeFirst()
        next.completion(result)
    }

    func cancel(_ token: AnyObject) {
        cancelledCount += 1
    }

    func clearCache() {
        clearCacheCount += 1
    }
}

@MainActor
final class FakeFileContentLoader: LauncherFileContentLoading {
    struct Request: Equatable {
        let path: String
        let scope: LauncherPreviewScope
    }

    final class Token {}

    var requests: [Request] = []
    var cancelledCount = 0
    var clearCacheCount = 0
    var automaticResult: LauncherFileContentResult? = .unavailable
    var resultsByPath: [String: LauncherFileContentResult] = [:]
    private var pendingCompletions: [(request: Request, completion: @MainActor (LauncherFileContentResult) -> Void)] = []

    func loadContent(
        for file: LauncherFileMetadata,
        scope: LauncherPreviewScope,
        completion: @escaping @MainActor (LauncherFileContentResult) -> Void
    ) -> AnyObject? {
        let req = Request(path: file.path, scope: scope)
        requests.append(req)
        if let mapped = resultsByPath[file.path] {
            completion(mapped)
            return nil
        }
        if let result = automaticResult {
            completion(result)
            return nil
        }
        let token = Token()
        pendingCompletions.append((req, completion))
        return token
    }

    func finishNext(with result: LauncherFileContentResult) {
        guard !pendingCompletions.isEmpty else { return }
        let next = pendingCompletions.removeFirst()
        next.completion(result)
    }

    func cancel(_ token: AnyObject) {
        cancelledCount += 1
    }

    func clearCache() {
        clearCacheCount += 1
    }
}

enum LauncherFileFixtures {
    static let modifiedDate = Date(timeIntervalSince1970: 1_765_800_000)

    static let launcherDoc = LauncherFileMetadata(
        url: URL(fileURLWithPath: "/Users/test/work/mysli/docs/launcher.md"),
        name: "launcher.md",
        parentPath: "~/work/mysli/docs",
        isDirectory: false,
        isDataless: false,
        size: 18_420,
        modifiedAt: modifiedDate
    )

    static let panelSwift = LauncherFileMetadata(
        url: URL(fileURLWithPath: "/Users/test/work/mysli/Mysli/LauncherPanel.swift"),
        name: "LauncherPanel.swift",
        parentPath: "~/work/mysli/Mysli",
        isDirectory: false,
        isDataless: false,
        size: 29_104,
        modifiedAt: modifiedDate.addingTimeInterval(-3600)
    )

    static let designPDF = LauncherFileMetadata(
        url: URL(fileURLWithPath: "/Users/test/Documents/Architecture.pdf"),
        name: "Architecture.pdf",
        parentPath: "~/Documents",
        isDirectory: false,
        isDataless: false,
        size: 245_000,
        modifiedAt: modifiedDate.addingTimeInterval(-5400)
    )

    static let docsFolder = LauncherFileMetadata(
        url: URL(fileURLWithPath: "/Users/test/work/mysli/docs"),
        name: "docs",
        parentPath: "~/work/mysli",
        isDirectory: true,
        isDataless: false,
        size: 0,
        modifiedAt: modifiedDate.addingTimeInterval(-7200)
    )

    static let iCloudArchive = LauncherFileMetadata(
        url: URL(fileURLWithPath: "/Users/test/Documents/Q4-Archive.zip"),
        name: "Q4-Archive.zip",
        parentPath: "~/Documents",
        isDirectory: false,
        isDataless: true,
        size: 482_100_000,
        modifiedAt: modifiedDate.addingTimeInterval(-86_400)
    )

    static func sampleMatches() -> [LauncherFileMatch] {
        [
            LauncherFileMatch(file: launcherDoc, score: 240, matchedUTF16Ranges: [NSRange(location: 0, length: 8)]),
            LauncherFileMatch(file: panelSwift, score: 210, matchedUTF16Ranges: [NSRange(location: 0, length: 8)]),
            LauncherFileMatch(file: docsFolder, score: 160, matchedUTF16Ranges: []),
        ]
    }
}
