import Cocoa
import UniformTypeIdentifiers

/// Owns asynchronous local file search state, content-aware inline previews, and in-drawer
/// expanded preview (`⌘Y`) loading for `LauncherController` (mirroring `LauncherMenuSession`).
@MainActor
final class LauncherFileSession {
    static let maxRootFileResults = 5
    static let maxFilesModeResults = 50
    static let maxRecentFrecencyLookup = 20
    static let maxRecentFileResults = 30
    static let previewThumbnailSize = CGSize(width: 256, height: 180)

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
    private let contentLoader: any LauncherFileContentLoading
    private let now: () -> Date
    private let calendar: Calendar

    private var searchTask: Task<Void, Never>?
    private var searchGeneration = 0
    private var isSearching = false

    // Inline preview state
    private var thumbnailToken: AnyObject?
    private var inlineContentToken: AnyObject?
    private var previewGeneration = 0
    private var previewedFilePath: String?
    private var previewUsesFallbackVisual = false
    private var previewImageDimensions: LauncherImageDimensions?
    private var isPreviewSeeded = false

    // Expanded (⌘Y) in-drawer preview state
    private var expandedContentToken: AnyObject?
    private var expandedGeneration = 0
    private var expandedFilePath: String?

    private var discoveredDatalessPaths: Set<String> = []

    private(set) var indexState: LauncherFileIndexState = .idle
    private(set) var currentMatches: [LauncherFileMatch] = []
    private var currentMatchesHaveStructuredQuery = false
    private(set) var recentFiles: [LauncherFileMetadata] = []
    private(set) var previewModel: LauncherFilePreviewModel?
    private(set) var isExpandedPreviewOpen = false
    private(set) var expandedPreviewModel: LauncherFilePreviewModel?

    init(
        fileIndex: any LauncherFileIndexing = InertLauncherFileIndex(),
        thumbnailLoader: any LauncherFileThumbnailLoading = InertFileThumbnailLoader(),
        contentLoader: any LauncherFileContentLoading = InertFileContentLoader(),
        now: @escaping () -> Date = Date.init,
        calendar: Calendar = .autoupdatingCurrent
    ) {
        self.fileIndex = fileIndex
        self.thumbnailLoader = thumbnailLoader
        self.contentLoader = contentLoader
        self.now = now
        self.calendar = calendar
    }

    isolated deinit {
        cancelSearch()
        cancelInlinePreviewLoads()
        cancelExpandedPreviewLoad()
    }

    // MARK: - Search Lifecycle

    func clearMatchesForNewQuery() {
        currentMatches = []
        currentMatchesHaveStructuredQuery = false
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
            currentMatchesHaveStructuredQuery = false
            recentFiles = []
            return
        }

        if mode == .all && trimmedQuery.isEmpty {
            currentMatches = []
            currentMatchesHaveStructuredQuery = false
            return
        }

        isSearching = true
        let generation = searchGeneration
        let index = fileIndex
        let searchAgainWhenIndexIsReady = { [weak self] in
            guard let self, self.indexState == .indexing, self.searchGeneration == generation else { return }
            self.searchTask = Task { @MainActor [weak self] in
                await index.waitUntilReady()
                guard let self, !Task.isCancelled, self.searchGeneration == generation else { return }
                self.scheduleSearch(mode: mode, trimmedQuery: trimmedQuery,
                                    frecencyStore: frecencyStore, onUpdate: onUpdate)
            }
        }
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
                self.currentMatchesHaveStructuredQuery = false
                self.recentFiles = loadedRecents.map { self.applyingDiscoveredDataless($0) }
                onUpdate()
                searchAgainWhenIndexIsReady()
            }
            return
        }

        let parsed = LauncherFileQueryParser.parse(trimmedQuery, now: now, calendar: calendar)
        let searchQuery = LauncherFileSearchQuery(raw: trimmedQuery, parsed: parsed)

        searchTask = Task { @MainActor [weak self] in
            async let matches = index.search(query: searchQuery, limit: limit)
            async let currentState = index.state()
            let (loadedMatches, loadedState) = await (matches, currentState)
            guard let self, !Task.isCancelled, self.searchGeneration == generation else { return }
            self.searchTask = nil
            self.isSearching = false
            self.indexState = loadedState
            self.currentMatchesHaveStructuredQuery = parsed != nil
            self.currentMatches = loadedMatches.map { match in
                LauncherFileMatch(
                    file: self.applyingDiscoveredDataless(match.file),
                    score: match.score,
                    matchedUTF16Ranges: match.matchedUTF16Ranges
                )
            }
            onUpdate()
            searchAgainWhenIndexIsReady()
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
        cancelInlinePreviewLoads()
        cancelExpandedPreviewLoad()
        currentMatches = []
        currentMatchesHaveStructuredQuery = false
        recentFiles = []
        discoveredDatalessPaths.removeAll()
        previewedFilePath = nil
        previewUsesFallbackVisual = false
        previewImageDimensions = nil
        previewModel = nil
        isExpandedPreviewOpen = false
        expandedFilePath = nil
        expandedPreviewModel = nil
        isPreviewSeeded = false
    }

    // MARK: - Row Builders

    func rootFileRows(frecencyBoost: (String, String) -> Double, query: String) -> [LauncherRow] {
        rankedFileRows(
            from: currentMatches.prefix(Self.maxRootFileResults),
            query: query,
            frecencyBoost: frecencyBoost
        )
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

        return rankedFileRows(
            from: currentMatches[...],
            query: trimmedQuery,
            frecencyBoost: frecencyBoost
        )
    }

    private func rankedFileRows(
        from matches: ArraySlice<LauncherFileMatch>,
        query: String,
        frecencyBoost: (String, String) -> Double
    ) -> [LauncherRow] {
        guard !matches.isEmpty else { return [] }
        let preserveIndexOrder = currentMatchesHaveStructuredQuery
        let items = matches.enumerated().map { offset, match -> (Int, LauncherMatchedItem) in
            let item = Self.makeFileItem(from: match.file)
            let boost = frecencyBoost(item.id, query)
            return (offset, LauncherMatchedItem(
                item: item,
                matchedUTF16Ranges: match.matchedUTF16Ranges,
                score: Double(match.score) + boost
            ))
        }.sorted { lhs, rhs in
            if lhs.1.score != rhs.1.score { return lhs.1.score > rhs.1.score }
            if preserveIndexOrder { return lhs.0 < rhs.0 }
            return LauncherRanker.tieBreak(lhs.1.item, rhs.1.item)
        }.map(\.1)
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
        return "No matching files or folders.\nCloud drives are not searched."
    }

    // MARK: - Inline & Expanded Preview

    func updatePreview(
        for selectedFile: LauncherFileMetadata?,
        mode: LauncherMode,
        iconProvider: @escaping @MainActor (String) -> NSImage?,
        scale: CGFloat,
        onPreviewChanged: @escaping @MainActor () -> Void,
        onExpandedCollapsed: @escaping @MainActor () -> Void = {},
        onDatalessDiscovered: @escaping @MainActor () -> Void = {}
    ) {
        let effectiveFile = selectedFile.map { applyingDiscoveredDataless($0) }

        if isExpandedPreviewOpen {
            if let file = effectiveFile {
                loadExpandedPreview(
                    for: file,
                    iconProvider: iconProvider,
                    onPreviewChanged: onPreviewChanged,
                    onDatalessDiscovered: onDatalessDiscovered
                )
            } else {
                closeExpandedPreview()
                onExpandedCollapsed()
            }
        }

        guard mode == .files else {
            cancelInlinePreviewLoads()
            previewedFilePath = nil
            previewUsesFallbackVisual = false
            previewImageDimensions = nil
            isPreviewSeeded = false
            previewModel = nil
            return
        }

        guard let file = effectiveFile else {
            cancelInlinePreviewLoads()
            previewedFilePath = nil
            previewUsesFallbackVisual = false
            previewImageDimensions = nil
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

        if previewedFilePath == file.path, let existing = previewModel, existing.isDataless == file.isDataless {
            let liveIcon = iconProvider(file.path)
            // Upgrade loading or generic fallback visual once LauncherIconCache delivers the real icon,
            // or fill in the compact header icon once ready.
            if previewUsesFallbackVisual, let liveIcon {
                previewUsesFallbackVisual = false
                previewModel = Self.makePreviewModel(
                    for: file,
                    icon: liveIcon,
                    dimensions: previewImageDimensions,
                    visual: .icon(liveIcon)
                )
                onPreviewChanged()
            } else if existing.icon == nil, let liveIcon {
                previewModel = Self.makePreviewModel(
                    for: file,
                    icon: liveIcon,
                    dimensions: previewImageDimensions,
                    visual: existing.visual
                )
                onPreviewChanged()
            }
            return
        }

        cancelInlinePreviewLoads()
        isPreviewSeeded = false
        previewedFilePath = file.path
        previewImageDimensions = nil
        previewGeneration += 1
        let generation = previewGeneration
        let initialIcon = iconProvider(file.path)

        if file.isDataless {
            previewUsesFallbackVisual = false
            previewModel = Self.makePreviewModel(for: file, icon: initialIcon, visual: .iCloudPlaceholder)
            onPreviewChanged()
            return
        }

        // Package directories (.app, .xcodeproj, etc.) show their icon directly.
        if LauncherCodeLanguage.isPackageDirectory(file) {
            if let initialIcon {
                previewUsesFallbackVisual = false
                previewModel = Self.makePreviewModel(for: file, icon: initialIcon, visual: .icon(initialIcon))
            } else {
                previewUsesFallbackVisual = true
                previewModel = Self.makePreviewModel(for: file, icon: nil, visual: .icon(Self.fallbackSymbolImage(for: file)))
            }
            onPreviewChanged()
            return
        }

        // Regular folders: peek bounded contents off-main-thread.
        if file.isDirectory {
            previewUsesFallbackVisual = initialIcon == nil
            previewModel = Self.makePreviewModel(
                for: file,
                icon: initialIcon,
                visual: initialIcon.map(LauncherFilePreviewModel.Visual.icon) ?? .loading
            )
            onPreviewChanged()

            inlineContentToken = contentLoader.loadContent(for: file, scope: .inline) { [weak self] result in
                guard let self, self.previewGeneration == generation, self.previewedFilePath == file.path else { return }
                self.inlineContentToken = nil
                self.handleInlineContentResult(
                    result,
                    for: file,
                    generation: generation,
                    iconProvider: iconProvider,
                    scale: scale,
                    fallbackToThumbnail: false,
                    onPreviewChanged: onPreviewChanged,
                    onDatalessDiscovered: onDatalessDiscovered
                )
            }
            return
        }

        // Code / text / markdown files: read bounded UTF-8 text natively (no ThumbnailsAgent needed).
        if LauncherCodeLanguage.detect(for: file) != nil {
            previewUsesFallbackVisual = initialIcon == nil
            previewModel = Self.makePreviewModel(
                for: file,
                icon: initialIcon,
                visual: initialIcon.map(LauncherFilePreviewModel.Visual.icon) ?? .loading
            )
            onPreviewChanged()

            inlineContentToken = contentLoader.loadContent(for: file, scope: .inline) { [weak self] result in
                guard let self, self.previewGeneration == generation, self.previewedFilePath == file.path else { return }
                self.inlineContentToken = nil
                self.handleInlineContentResult(
                    result,
                    for: file,
                    generation: generation,
                    iconProvider: iconProvider,
                    scale: scale,
                    fallbackToThumbnail: true,
                    onPreviewChanged: onPreviewChanged,
                    onDatalessDiscovered: onDatalessDiscovered
                )
            }
            return
        }

        // Images, PDFs, media, Office docs, and other files: load thumbnail (+ image dimensions when applicable).
        let initialVisual: LauncherFilePreviewModel.Visual
        if let initialIcon {
            previewUsesFallbackVisual = false
            initialVisual = .icon(initialIcon)
        } else {
            previewUsesFallbackVisual = true
            initialVisual = .loading
        }
        previewModel = Self.makePreviewModel(for: file, icon: initialIcon, visual: initialVisual)
        onPreviewChanged()

        startThumbnailLoad(
            for: file,
            generation: generation,
            iconProvider: iconProvider,
            scale: scale,
            onPreviewChanged: onPreviewChanged,
            onDatalessDiscovered: onDatalessDiscovered
        )

        if LauncherCodeLanguage.isImage(file) {
            inlineContentToken = contentLoader.loadContent(for: file, scope: .inline) { [weak self] result in
                guard let self, self.previewGeneration == generation, self.previewedFilePath == file.path else { return }
                self.inlineContentToken = nil
                switch result {
                case .dataless:
                    if let thumbToken = self.thumbnailToken {
                        self.thumbnailLoader.cancel(thumbToken)
                        self.thumbnailToken = nil
                    }
                    self.previewUsesFallbackVisual = false
                    let newlyDiscovered = self.markPathDataless(file.path)
                    let datalessFile = self.applyingDiscoveredDataless(file)
                    let liveIcon = iconProvider(file.path) ?? self.previewModel?.icon
                    self.previewModel = Self.makePreviewModel(for: datalessFile, icon: liveIcon, visual: .iCloudPlaceholder)
                    if self.expandedFilePath == file.path {
                        self.expandedPreviewModel = Self.makePreviewModel(for: datalessFile, icon: liveIcon, visual: .iCloudPlaceholder)
                    }
                    onPreviewChanged()
                    if newlyDiscovered {
                        onDatalessDiscovered()
                    }
                case .imageDimensions(let dimensions):
                    guard let existing = self.previewModel,
                          !existing.isDataless,
                          existing.visual != .iCloudPlaceholder else {
                        return
                    }
                    let effective = self.applyingDiscoveredDataless(file)
                    guard !effective.isDataless else { return }
                    self.previewImageDimensions = dimensions
                    let liveIcon = iconProvider(file.path) ?? existing.icon
                    self.previewModel = Self.makePreviewModel(
                        for: effective,
                        icon: liveIcon,
                        dimensions: dimensions,
                        visual: existing.visual
                    )
                    if self.expandedFilePath == file.path,
                       let expanded = self.expandedPreviewModel,
                       !expanded.isDataless,
                       expanded.visual != .iCloudPlaceholder {
                        self.expandedPreviewModel = Self.makePreviewModel(
                            for: effective,
                            icon: liveIcon ?? expanded.icon,
                            dimensions: dimensions,
                            visual: expanded.visual
                        )
                    }
                    onPreviewChanged()
                case .text, .folder, .quickLookReady, .unavailable:
                    break
                }
            }
        }
    }

    func toggleExpandedPreview(
        for file: LauncherFileMetadata?,
        iconProvider: @escaping @MainActor (String) -> NSImage?,
        onStateChanged: @escaping @MainActor () -> Void,
        onPreviewChanged: @escaping @MainActor () -> Void,
        onDatalessDiscovered: @escaping @MainActor () -> Void
    ) {
        if isExpandedPreviewOpen {
            closeExpandedPreview()
            onStateChanged()
            return
        }

        guard let rawFile = file else { return }
        let effective = applyingDiscoveredDataless(rawFile)
        guard !effective.isDataless else { return }

        isExpandedPreviewOpen = true
        let startAsyncLoad = prepareExpandedPreview(
            for: effective,
            iconProvider: iconProvider,
            notifyImmediately: false,
            onPreviewChanged: onPreviewChanged,
            onDatalessDiscovered: onDatalessDiscovered
        )
        // Notify state change first so LauncherPanel unhides and lays out expandedFilePreviewView
        // before async (or synchronous fake) content delivery calls onPreviewChanged().
        onStateChanged()
        startAsyncLoad?()
    }

    @discardableResult
    func closeExpandedPreview() -> Bool {
        let wasOpen = isExpandedPreviewOpen
        cancelExpandedPreviewLoad()
        isExpandedPreviewOpen = false
        expandedFilePath = nil
        expandedPreviewModel = nil
        return wasOpen
    }

    private func loadExpandedPreview(
        for file: LauncherFileMetadata,
        iconProvider: @escaping @MainActor (String) -> NSImage?,
        onPreviewChanged: @escaping @MainActor () -> Void,
        onDatalessDiscovered: @escaping @MainActor () -> Void
    ) {
        let startAsyncLoad = prepareExpandedPreview(
            for: file,
            iconProvider: iconProvider,
            notifyImmediately: true,
            onPreviewChanged: onPreviewChanged,
            onDatalessDiscovered: onDatalessDiscovered
        )
        startAsyncLoad?()
    }

    private func prepareExpandedPreview(
        for file: LauncherFileMetadata,
        iconProvider: @escaping @MainActor (String) -> NSImage?,
        notifyImmediately: Bool,
        onPreviewChanged: @escaping @MainActor () -> Void,
        onDatalessDiscovered: @escaping @MainActor () -> Void
    ) -> (() -> Void)? {
        if expandedFilePath == file.path, let existing = expandedPreviewModel, existing.isDataless == file.isDataless {
            let liveIcon = iconProvider(file.path)
            if existing.icon == nil, let liveIcon {
                expandedPreviewModel = Self.makePreviewModel(
                    for: file,
                    icon: liveIcon,
                    dimensions: previewedFilePath == file.path ? previewImageDimensions : nil,
                    visual: existing.visual
                )
                if notifyImmediately { onPreviewChanged() }
            }
            return nil
        }

        cancelExpandedPreviewLoad()
        expandedFilePath = file.path
        expandedGeneration += 1
        let generation = expandedGeneration
        let liveIcon = iconProvider(file.path)
        let knownDimensions = previewedFilePath == file.path ? previewImageDimensions : nil

        if file.isDataless {
            expandedPreviewModel = Self.makePreviewModel(
                for: file,
                icon: liveIcon,
                dimensions: knownDimensions,
                visual: .iCloudPlaceholder
            )
            if notifyImmediately { onPreviewChanged() }
            return nil
        }

        // Seed immediately with already-loaded inline visual when opening the same file so there is zero flash.
        let seededVisual: LauncherFilePreviewModel.Visual
        if previewedFilePath == file.path, let inlineVisual = previewModel?.visual {
            switch inlineVisual {
            case .text, .folder, .thumbnail:
                seededVisual = inlineVisual
            case .icon, .loading, .iCloudPlaceholder, .quickLook:
                seededVisual = .loading
            }
        } else {
            seededVisual = .loading
        }
        expandedPreviewModel = Self.makePreviewModel(
            for: file,
            icon: liveIcon,
            dimensions: knownDimensions,
            visual: seededVisual
        )
        if notifyImmediately { onPreviewChanged() }

        return { [weak self] in
            guard let self,
                  self.isExpandedPreviewOpen,
                  self.expandedGeneration == generation,
                  self.expandedFilePath == file.path else {
                return
            }
            self.expandedContentToken = self.contentLoader.loadContent(for: file, scope: .expanded) { [weak self] result in
                guard let self,
                      self.isExpandedPreviewOpen,
                      self.expandedGeneration == generation,
                      self.expandedFilePath == file.path else {
                    return
                }
                self.expandedContentToken = nil
                let resolvedIcon = iconProvider(file.path) ?? self.expandedPreviewModel?.icon
                let dims = self.previewedFilePath == file.path ? self.previewImageDimensions : nil
                switch result {
                case .text(let content, let language, let truncated):
                    self.expandedPreviewModel = Self.makePreviewModel(
                        for: file,
                        icon: resolvedIcon,
                        dimensions: dims,
                        visual: .text(content, language: language, truncated: truncated)
                    )
                    onPreviewChanged()
                case .folder(let entries, let totalCount):
                    self.expandedPreviewModel = Self.makePreviewModel(
                        for: file,
                        icon: resolvedIcon,
                        dimensions: dims,
                        visual: .folder(entries: entries, totalCount: totalCount)
                    )
                    onPreviewChanged()
                case .quickLookReady(let url, let loadedDimensions):
                    let effectiveDims = loadedDimensions ?? dims
                    if let loadedDimensions, self.previewedFilePath == file.path {
                        self.previewImageDimensions = loadedDimensions
                    }
                    self.expandedPreviewModel = Self.makePreviewModel(
                        for: file,
                        icon: resolvedIcon,
                        dimensions: effectiveDims,
                        visual: .quickLook(url)
                    )
                    onPreviewChanged()
                case .imageDimensions(let dimensions):
                    if self.previewedFilePath == file.path {
                        self.previewImageDimensions = dimensions
                    }
                    self.expandedPreviewModel = Self.makePreviewModel(
                        for: file,
                        icon: resolvedIcon,
                        dimensions: dimensions,
                        visual: .icon(resolvedIcon ?? Self.fallbackSymbolImage(for: file))
                    )
                    onPreviewChanged()
                case .dataless:
                    let newlyDiscovered = self.markPathDataless(file.path)
                    let datalessFile = self.applyingDiscoveredDataless(file)
                    self.expandedPreviewModel = Self.makePreviewModel(
                        for: datalessFile,
                        icon: resolvedIcon,
                        visual: .iCloudPlaceholder
                    )
                    if self.previewedFilePath == file.path {
                        self.previewModel = Self.makePreviewModel(
                            for: datalessFile,
                            icon: resolvedIcon,
                            visual: .iCloudPlaceholder
                        )
                    }
                    onPreviewChanged()
                    if newlyDiscovered {
                        onDatalessDiscovered()
                    }
                case .unavailable:
                    self.expandedPreviewModel = Self.makePreviewModel(
                        for: file,
                        icon: resolvedIcon,
                        dimensions: dims,
                        visual: .icon(resolvedIcon ?? Self.fallbackSymbolImage(for: file))
                    )
                    onPreviewChanged()
                }
            }
        }
    }

    private func handleInlineContentResult(
        _ result: LauncherFileContentResult,
        for file: LauncherFileMetadata,
        generation: Int,
        iconProvider: @escaping @MainActor (String) -> NSImage?,
        scale: CGFloat,
        fallbackToThumbnail: Bool,
        onPreviewChanged: @escaping @MainActor () -> Void,
        onDatalessDiscovered: @escaping @MainActor () -> Void
    ) {
        let liveIcon = iconProvider(file.path) ?? previewModel?.icon
        switch result {
        case .text(let snippet, let language, let truncated):
            previewUsesFallbackVisual = false
            previewModel = Self.makePreviewModel(
                for: file,
                icon: liveIcon,
                visual: .text(snippet, language: language, truncated: truncated)
            )
            onPreviewChanged()
        case .folder(let entries, let totalCount):
            previewUsesFallbackVisual = false
            previewModel = Self.makePreviewModel(
                for: file,
                icon: liveIcon,
                visual: .folder(entries: entries, totalCount: totalCount)
            )
            onPreviewChanged()
        case .dataless:
            previewUsesFallbackVisual = false
            let newlyDiscovered = markPathDataless(file.path)
            let datalessFile = applyingDiscoveredDataless(file)
            previewModel = Self.makePreviewModel(for: datalessFile, icon: liveIcon, visual: .iCloudPlaceholder)
            if expandedFilePath == file.path {
                expandedPreviewModel = Self.makePreviewModel(for: datalessFile, icon: liveIcon, visual: .iCloudPlaceholder)
            }
            onPreviewChanged()
            if newlyDiscovered {
                onDatalessDiscovered()
            }
        case .imageDimensions(let dimensions):
            previewImageDimensions = dimensions
            if let existing = previewModel {
                previewModel = Self.makePreviewModel(for: file, icon: liveIcon, dimensions: dimensions, visual: existing.visual)
                onPreviewChanged()
            }
        case .quickLookReady, .unavailable:
            if fallbackToThumbnail {
                startThumbnailLoad(
                    for: file,
                    generation: generation,
                    iconProvider: iconProvider,
                    scale: scale,
                    onPreviewChanged: onPreviewChanged,
                    onDatalessDiscovered: onDatalessDiscovered
                )
            } else {
                if let liveIcon {
                    previewUsesFallbackVisual = false
                    previewModel = Self.makePreviewModel(for: file, icon: liveIcon, visual: .icon(liveIcon))
                } else {
                    previewUsesFallbackVisual = true
                    previewModel = Self.makePreviewModel(for: file, icon: nil, visual: .icon(Self.fallbackSymbolImage(for: file)))
                }
                onPreviewChanged()
            }
        }
    }

    private func startThumbnailLoad(
        for file: LauncherFileMetadata,
        generation: Int,
        iconProvider: @escaping @MainActor (String) -> NSImage?,
        scale: CGFloat,
        onPreviewChanged: @escaping @MainActor () -> Void,
        onDatalessDiscovered: @escaping @MainActor () -> Void
    ) {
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
            let liveIcon = iconProvider(file.path) ?? self.previewModel?.icon
            switch result {
            case .thumbnail(let image):
                self.previewUsesFallbackVisual = false
                self.previewModel = Self.makePreviewModel(
                    for: file,
                    icon: liveIcon,
                    dimensions: self.previewImageDimensions,
                    visual: .thumbnail(image)
                )
                onPreviewChanged()
            case .placeholder:
                if let contentToken = self.inlineContentToken {
                    self.contentLoader.cancel(contentToken)
                    self.inlineContentToken = nil
                }
                self.previewUsesFallbackVisual = false
                let newlyDiscovered = self.markPathDataless(file.path)
                let datalessFile = self.applyingDiscoveredDataless(file)
                self.previewModel = Self.makePreviewModel(for: datalessFile, icon: liveIcon, visual: .iCloudPlaceholder)
                if self.expandedFilePath == file.path {
                    self.expandedPreviewModel = Self.makePreviewModel(for: datalessFile, icon: liveIcon, visual: .iCloudPlaceholder)
                }
                onPreviewChanged()
                if newlyDiscovered {
                    onDatalessDiscovered()
                }
            case .unavailable:
                // Never overwrite a real icon that arrived while thumbnail generation was in flight.
                if let liveIcon {
                    self.previewUsesFallbackVisual = false
                    self.previewModel = Self.makePreviewModel(
                        for: file,
                        icon: liveIcon,
                        dimensions: self.previewImageDimensions,
                        visual: .icon(liveIcon)
                    )
                } else if self.previewUsesFallbackVisual {
                    self.previewModel = Self.makePreviewModel(
                        for: file,
                        icon: nil,
                        dimensions: self.previewImageDimensions,
                        visual: .icon(Self.fallbackSymbolImage(for: file))
                    )
                }
                onPreviewChanged()
            }
        }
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
        // Evict cached content/thumbnails so a newly-evicted iCloud file is never served from cache.
        contentLoader.clearCache()
        thumbnailLoader.clearCache()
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
        previewVisual: LauncherFilePreviewModel.Visual? = nil,
        expandedPreviewVisual: LauncherFilePreviewModel.Visual? = nil
    ) {
        cancelSearch()
        cancelInlinePreviewLoads()
        cancelExpandedPreviewLoad()
        self.indexState = indexState
        self.currentMatches = matches
        self.recentFiles = recent
        if let firstFile = matches.first?.file ?? recent.first {
            let visual = previewVisual ?? (firstFile.isDataless ? .iCloudPlaceholder : .icon(Self.fallbackSymbolImage(for: firstFile)))
            self.previewedFilePath = firstFile.path
            self.previewModel = Self.makePreviewModel(for: firstFile, icon: Self.fallbackSymbolImage(for: firstFile), visual: visual)
            self.isPreviewSeeded = true
            if let expandedPreviewVisual {
                self.isExpandedPreviewOpen = true
                self.expandedFilePath = firstFile.path
                self.expandedPreviewModel = Self.makePreviewModel(
                    for: firstFile,
                    icon: Self.fallbackSymbolImage(for: firstFile),
                    visual: expandedPreviewVisual
                )
            } else {
                self.isExpandedPreviewOpen = false
                self.expandedFilePath = nil
                self.expandedPreviewModel = nil
            }
        } else {
            self.previewedFilePath = nil
            self.previewModel = nil
            self.isExpandedPreviewOpen = false
            self.expandedFilePath = nil
            self.expandedPreviewModel = nil
            self.isPreviewSeeded = false
        }
    }
    #endif

    // MARK: - Helpers

    private func cancelInlinePreviewLoads() {
        if let token = thumbnailToken {
            thumbnailLoader.cancel(token)
            thumbnailToken = nil
        }
        if let token = inlineContentToken {
            contentLoader.cancel(token)
            inlineContentToken = nil
        }
        previewGeneration += 1
    }

    private func cancelExpandedPreviewLoad() {
        if let token = expandedContentToken {
            contentLoader.cancel(token)
            expandedContentToken = nil
        }
        expandedGeneration += 1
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
        icon: NSImage? = nil,
        dimensions: LauncherImageDimensions? = nil,
        visual: LauncherFilePreviewModel.Visual
    ) -> LauncherFilePreviewModel {
        LauncherFilePreviewModel(
            path: file.path,
            name: file.name,
            kindDescription: kindDescription(for: file),
            formattedSize: file.isDirectory ? nil : byteFormatter.string(fromByteCount: Int64(clamping: file.size)),
            formattedDimensions: dimensions?.formatted,
            formattedModifiedDate: file.modifiedAt.map { modifiedDateFormatter.string(from: $0) },
            parentPath: file.parentPath,
            isDirectory: file.isDirectory,
            isDataless: file.isDataless,
            icon: icon,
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
    func search(query: LauncherFileSearchQuery, limit: Int) async -> [LauncherFileMatch] { [] }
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
