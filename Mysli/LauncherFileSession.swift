import Cocoa
import QuickLookUI
import UniformTypeIdentifiers

/// Owns asynchronous local file search state, preview-pane thumbnail loading, and Quick Look
/// coordination for `LauncherController` (mirroring `LauncherMenuSession`).
@MainActor
final class LauncherFileSession {
    static let maxRootFileResults = 5
    static let maxFilesModeResults = 50
    static let maxRecentFrecencyLookup = 20
    static let maxRecentFileResults = 30
    static let previewThumbnailSize = CGSize(width: 232, height: 132)

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
        return formatter
    }()

    private static let modifiedDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    private let fileIndex: any LauncherFileIndexing
    private let thumbnailLoader: any LauncherFileThumbnailLoading
    private let quickLook: any LauncherQuickLookPresenting

    private var searchTask: Task<Void, Never>?
    private var searchGeneration = 0
    private var isSearching = false
    private var thumbnailToken: AnyObject?
    private var previewGeneration = 0
    private var previewedFilePath: String?
    private var previewUsesFallbackVisual = false
    private var isPreviewSeeded = false
    private var discoveredDatalessPaths: Set<String> = []

    private(set) var indexState: LauncherFileIndexState = .idle
    private(set) var currentMatches: [LauncherFileMatch] = []
    private(set) var recentFiles: [LauncherFileMetadata] = []
    private(set) var previewModel: LauncherFilePreviewModel?

    var isQuickLookVisible: Bool { quickLook.isVisible }
    var isQuickLookKeyWindow: Bool { quickLook.isKeyWindow }
    var onQuickLookDidResignKey: (() -> Void)? {
        get { quickLook.onDidResignKey }
        set { quickLook.onDidResignKey = newValue }
    }
    var onQuickLookWillClose: ((_ wasKey: Bool) -> Void)? {
        get { quickLook.onWillClose }
        set { quickLook.onWillClose = newValue }
    }

    init(
        fileIndex: any LauncherFileIndexing = InertLauncherFileIndex(),
        thumbnailLoader: any LauncherFileThumbnailLoading = InertFileThumbnailLoader(),
        quickLook: any LauncherQuickLookPresenting = InertQuickLookPresenter()
    ) {
        self.fileIndex = fileIndex
        self.thumbnailLoader = thumbnailLoader
        self.quickLook = quickLook
    }

    isolated deinit {
        cancelSearch()
        cancelThumbnail()
    }

    // MARK: - Search Lifecycle

    func clearMatchesForNewQuery() {
        currentMatches = []
    }

    func clearRecentFiles() {
        recentFiles = []
    }

    func scheduleSearch(
        mode: LauncherMode,
        trimmedQuery: String,
        frecencyStore: LauncherFrecencyStore,
        onUpdate: @escaping @MainActor () -> Void
    ) {
        cancelSearch()
        isPreviewSeeded = false

        guard mode == .all || mode == .files else {
            currentMatches = []
            recentFiles = []
            return
        }

        if mode == .all && trimmedQuery.isEmpty {
            currentMatches = []
            return
        }

        isSearching = true
        let generation = searchGeneration
        let index = fileIndex
        let limit = mode == .files ? Self.maxFilesModeResults : Self.maxRootFileResults

        if mode == .files && trimmedQuery.isEmpty {
            let frecencyPaths = frecencyStore.topItemIDs(for: .file, limit: Self.maxRecentFrecencyLookup)
            searchTask = Task { @MainActor [weak self] in
                async let recents = index.recentFiles(frecencyPaths: frecencyPaths, limit: Self.maxRecentFileResults)
                async let currentState = index.state()
                let (loadedRecents, loadedState) = await (recents, currentState)
                guard let self, !Task.isCancelled, self.searchGeneration == generation else { return }
                self.searchTask = nil
                self.isSearching = false
                self.indexState = loadedState
                self.currentMatches = []
                self.recentFiles = loadedRecents.map { self.applyingDiscoveredDataless($0) }
                onUpdate()
            }
            return
        }

        searchTask = Task { @MainActor [weak self] in
            async let matches = index.search(query: trimmedQuery, limit: limit)
            async let currentState = index.state()
            let (loadedMatches, loadedState) = await (matches, currentState)
            guard let self, !Task.isCancelled, self.searchGeneration == generation else { return }
            self.searchTask = nil
            self.isSearching = false
            self.indexState = loadedState
            self.currentMatches = loadedMatches.map { match in
                LauncherFileMatch(
                    file: self.applyingDiscoveredDataless(match.file),
                    score: match.score,
                    matchedUTF16Ranges: match.matchedUTF16Ranges
                )
            }
            onUpdate()
        }
    }

    func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
        searchGeneration += 1
    }

    func reset() {
        cancelSearch()
        cancelThumbnail()
        quickLook.close()
        currentMatches = []
        recentFiles = []
        discoveredDatalessPaths.removeAll()
        previewedFilePath = nil
        previewUsesFallbackVisual = false
        previewModel = nil
        isPreviewSeeded = false
    }

    // MARK: - Row Builders

    func rootFileRows(frecencyBoost: (String, String) -> Double, query: String) -> [LauncherRow] {
        guard !currentMatches.isEmpty else { return [] }
        let items = currentMatches.prefix(Self.maxRootFileResults).map { match -> LauncherMatchedItem in
            let item = Self.makeFileItem(from: match.file)
            let boost = frecencyBoost(item.id, query)
            return LauncherMatchedItem(
                item: item,
                matchedUTF16Ranges: match.matchedUTF16Ranges,
                score: Double(match.score) + boost
            )
        }.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return LauncherRanker.tieBreak(lhs.item, rhs.item)
        }
        return [.sectionHeader("Files")] + items.map(LauncherRow.item)
    }

    func filesModeRows(trimmedQuery: String, frecencyBoost: (String, String) -> Double) -> [LauncherRow] {
        if trimmedQuery.isEmpty {
            guard !recentFiles.isEmpty else { return [] }
            let items = recentFiles.map { file in
                LauncherMatchedItem(
                    item: Self.makeFileItem(from: file),
                    matchedUTF16Ranges: [],
                    score: frecencyBoost(file.path, "")
                )
            }
            return [.sectionHeader("Recent Files")] + items.map(LauncherRow.item)
        }

        guard !currentMatches.isEmpty else { return [] }
        let items = currentMatches.map { match -> LauncherMatchedItem in
            let item = Self.makeFileItem(from: match.file)
            let boost = frecencyBoost(item.id, trimmedQuery)
            return LauncherMatchedItem(
                item: item,
                matchedUTF16Ranges: match.matchedUTF16Ranges,
                score: Double(match.score) + boost
            )
        }.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return LauncherRanker.tieBreak(lhs.item, rhs.item)
        }
        return [.sectionHeader("Files")] + items.map(LauncherRow.item)
    }

    func emptyStateMessage(trimmedQuery: String) -> String {
        if indexState == .indexing {
            return "Indexing files…"
        }
        if isSearching {
            return "Searching…"
        }
        if trimmedQuery.isEmpty {
            return "Type to search local files and folders"
        }
        return "No matching files or folders"
    }

    // MARK: - Preview & Quick Look

    func updatePreview(
        for selectedFile: LauncherFileMetadata?,
        mode: LauncherMode,
        iconProvider: @escaping @MainActor (String) -> NSImage?,
        scale: CGFloat,
        onPreviewChanged: @escaping @MainActor () -> Void,
        onDatalessDiscovered: @escaping @MainActor () -> Void = {}
    ) {
        let effectiveFile = selectedFile.map { applyingDiscoveredDataless($0) }
        quickLook.updatePreviewIfVisible(for: effectiveFile)

        guard mode == .files else {
            cancelThumbnail()
            previewedFilePath = nil
            previewUsesFallbackVisual = false
            isPreviewSeeded = false
            previewModel = nil
            return
        }

        guard let file = effectiveFile else {
            cancelThumbnail()
            previewedFilePath = nil
            previewUsesFallbackVisual = false
            isPreviewSeeded = false
            if previewModel != nil {
                previewModel = nil
                onPreviewChanged()
            }
            return
        }

        if isPreviewSeeded, previewedFilePath == file.path, previewModel != nil {
            return
        }

        if previewedFilePath == file.path, previewModel != nil {
            // Upgrade loading or generic fallback symbol once LauncherIconCache delivers the real icon.
            if previewUsesFallbackVisual, let icon = iconProvider(file.path) {
                previewUsesFallbackVisual = false
                previewModel = Self.makePreviewModel(for: file, visual: .icon(icon))
                onPreviewChanged()
            }
            return
        }

        cancelThumbnail()
        isPreviewSeeded = false
        previewedFilePath = file.path
        previewGeneration += 1
        let generation = previewGeneration

        if file.isDataless {
            previewUsesFallbackVisual = false
            previewModel = Self.makePreviewModel(for: file, visual: .iCloudPlaceholder)
            onPreviewChanged()
            return
        }

        if file.isDirectory {
            if let icon = iconProvider(file.path) {
                previewUsesFallbackVisual = false
                previewModel = Self.makePreviewModel(for: file, visual: .icon(icon))
            } else {
                previewUsesFallbackVisual = true
                previewModel = Self.makePreviewModel(for: file, visual: .icon(Self.fallbackSymbolImage(for: file)))
            }
            onPreviewChanged()
            return
        }

        let initialVisual: LauncherFilePreviewModel.Visual
        if let icon = iconProvider(file.path) {
            previewUsesFallbackVisual = false
            initialVisual = .icon(icon)
        } else {
            previewUsesFallbackVisual = true
            initialVisual = .loading
        }
        previewModel = Self.makePreviewModel(for: file, visual: initialVisual)
        onPreviewChanged()

        let resolvedScale = max(scale, 1)
        thumbnailToken = thumbnailLoader.loadThumbnail(
            for: file,
            size: Self.previewThumbnailSize,
            scale: resolvedScale
        ) { [weak self] result in
            guard let self,
                  self.previewGeneration == generation,
                  self.previewedFilePath == file.path else {
                return
            }
            self.thumbnailToken = nil
            switch result {
            case .thumbnail(let image):
                self.previewUsesFallbackVisual = false
                self.previewModel = Self.makePreviewModel(for: file, visual: .thumbnail(image))
                onPreviewChanged()
            case .placeholder:
                self.previewUsesFallbackVisual = false
                let newlyDiscovered = self.markPathDataless(file.path)
                let datalessFile = self.applyingDiscoveredDataless(file)
                self.previewModel = Self.makePreviewModel(for: datalessFile, visual: .iCloudPlaceholder)
                onPreviewChanged()
                if newlyDiscovered {
                    onDatalessDiscovered()
                }
            case .unavailable:
                // Never overwrite a real icon that arrived while thumbnail generation was in flight.
                if let liveIcon = iconProvider(file.path) {
                    self.previewUsesFallbackVisual = false
                    self.previewModel = Self.makePreviewModel(for: file, visual: .icon(liveIcon))
                } else if self.previewUsesFallbackVisual {
                    self.previewModel = Self.makePreviewModel(for: file, visual: .icon(Self.fallbackSymbolImage(for: file)))
                }
                onPreviewChanged()
            }
        }
    }

    func toggleQuickLook(for file: LauncherFileMetadata?) {
        guard let rawFile = file else { return }
        let effective = applyingDiscoveredDataless(rawFile)
        guard !effective.isDataless else { return }
        quickLook.togglePreview(for: effective)
    }

    func beginQuickLookControl(_ panel: QLPreviewPanel) {
        quickLook.attachPreviewPanelControl(panel)
    }

    func endQuickLookControl(_ panel: QLPreviewPanel) {
        quickLook.detachPreviewPanelControl(panel)
    }

    func closeQuickLook() {
        quickLook.close()
    }

    private func applyingDiscoveredDataless(_ file: LauncherFileMetadata) -> LauncherFileMetadata {
        guard !file.isDataless, discoveredDatalessPaths.contains(file.path) else { return file }
        return LauncherFileMetadata(
            url: file.url,
            name: file.name,
            parentPath: file.parentPath,
            isDirectory: file.isDirectory,
            isDataless: true,
            size: file.size,
            modifiedAt: file.modifiedAt
        )
    }

    private func markPathDataless(_ path: String) -> Bool {
        let inserted = discoveredDatalessPaths.insert(path).inserted
        guard inserted else { return false }
        currentMatches = currentMatches.map { match in
            guard match.file.path == path else { return match }
            return LauncherFileMatch(
                file: applyingDiscoveredDataless(match.file),
                score: match.score,
                matchedUTF16Ranges: match.matchedUTF16Ranges
            )
        }
        recentFiles = recentFiles.map { file in
            file.path == path ? applyingDiscoveredDataless(file) : file
        }
        return true
    }

    #if DEBUG
    func seedPreviewState(
        matches: [LauncherFileMatch],
        recent: [LauncherFileMetadata] = [],
        indexState: LauncherFileIndexState = .ready(entryCount: 149_409),
        previewVisual: LauncherFilePreviewModel.Visual? = nil
    ) {
        cancelSearch()
        cancelThumbnail()
        self.indexState = indexState
        self.currentMatches = matches
        self.recentFiles = recent
        if let firstFile = matches.first?.file ?? recent.first {
            let visual = previewVisual ?? (firstFile.isDataless ? .iCloudPlaceholder : .icon(Self.fallbackSymbolImage(for: firstFile)))
            self.previewedFilePath = firstFile.path
            self.previewModel = Self.makePreviewModel(for: firstFile, visual: visual)
            self.isPreviewSeeded = true
        } else {
            self.previewedFilePath = nil
            self.previewModel = nil
            self.isPreviewSeeded = false
        }
    }
    #endif

    // MARK: - Helpers

    private func cancelThumbnail() {
        if let token = thumbnailToken {
            thumbnailLoader.cancel(token)
            thumbnailToken = nil
        }
        previewGeneration += 1
    }

    static func makeFileItem(from file: LauncherFileMetadata) -> LauncherItem {
        var secondary: [LauncherSecondaryAction] = [.revealInFinder, .copyPath, .copyFile]
        if !file.isDataless {
            secondary.append(.quickLook)
        }
        return LauncherItem(
            id: file.path,
            category: .file,
            title: file.name,
            subtitle: file.parentPath,
            iconPath: file.path,
            symbolName: file.isDirectory ? "folder" : "doc",
            primaryAction: .openFile(url: file.url, metadata: file),
            secondaryActions: secondary,
            allowInEmptySuggestions: false,
            recordsFrecency: true
        )
    }

    static func makePreviewModel(
        for file: LauncherFileMetadata,
        visual: LauncherFilePreviewModel.Visual
    ) -> LauncherFilePreviewModel {
        LauncherFilePreviewModel(
            name: file.name,
            kindDescription: kindDescription(for: file),
            formattedSize: file.isDirectory ? nil : byteFormatter.string(fromByteCount: Int64(clamping: file.size)),
            formattedModifiedDate: file.modifiedAt.map { modifiedDateFormatter.string(from: $0) },
            parentPath: file.parentPath,
            isDirectory: file.isDirectory,
            isDataless: file.isDataless,
            visual: visual
        )
    }

    static func kindDescription(for file: LauncherFileMetadata) -> String {
        if file.isDirectory {
            let ext = file.fileExtension.lowercased()
            if ext == "app" { return "Application" }
            if ext == "xcodeproj" { return "Xcode Project" }
            if ext == "xcworkspace" { return "Xcode Workspace" }
            return "Folder"
        }
        let ext = file.fileExtension
        guard !ext.isEmpty else { return "Document" }
        if let type = UTType(filenameExtension: ext),
           let localized = type.localizedDescription,
           !localized.isEmpty {
            return localized.prefix(1).uppercased() + localized.dropFirst()
        }
        return "\(ext.uppercased()) File"
    }

    private static func fallbackSymbolImage(for file: LauncherFileMetadata) -> NSImage {
        let name = file.isDirectory ? "folder.fill" : "doc.fill"
        let config = NSImage.SymbolConfiguration(pointSize: 48, weight: .regular)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) ?? NSImage()
    }
}

// MARK: - Inert Defaults (tests & previews)

final class InertLauncherFileIndex: LauncherFileIndexing {
    func start() {}
    func stop() {}
    func updateExcludedFolder(_ url: URL) {}
    func search(query: String, limit: Int) async -> [LauncherFileMatch] { [] }
    func recentFiles(frecencyPaths: [String], limit: Int) async -> [LauncherFileMetadata] { [] }
    func state() async -> LauncherFileIndexState { .ready(entryCount: 0) }
}

final class InertFileThumbnailLoader: LauncherFileThumbnailLoading {
    @MainActor
    func loadThumbnail(
        for file: LauncherFileMetadata,
        size: CGSize,
        scale: CGFloat,
        completion: @escaping @MainActor (LauncherFileThumbnailResult) -> Void
    ) -> AnyObject? {
        completion(file.isDataless ? .placeholder : .unavailable)
        return nil
    }

    @MainActor func cancel(_ token: AnyObject) {}
    @MainActor func clearCache() {}
}

final class InertQuickLookPresenter: LauncherQuickLookPresenting {
    @MainActor var isVisible: Bool { false }
    @MainActor var isKeyWindow: Bool { false }
    @MainActor var onDidResignKey: (() -> Void)?
    @MainActor var onWillClose: ((_ wasKey: Bool) -> Void)?
    @MainActor func togglePreview(for file: LauncherFileMetadata) {}
    @MainActor func updatePreviewIfVisible(for file: LauncherFileMetadata?) {}
    @MainActor func attachPreviewPanelControl(_ panel: QLPreviewPanel) {}
    @MainActor func detachPreviewPanelControl(_ panel: QLPreviewPanel) {}
    @MainActor func close() {}
}
