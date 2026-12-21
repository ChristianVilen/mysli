import Cocoa

/// Raw application bundle metadata produced by Spotlight or a fallback directory scan
/// before filtering, deduplication, and normalization into `LauncherItem`s.
struct LauncherAppRecord: Sendable, Equatable {
    let url: URL
    let bundleID: String?
    /// Localized user-facing name (e.g., `kMDItemDisplayName` or `FileManager.displayName`).
    let displayName: String?
    /// Bundle name from `CFBundleDisplayName` / `CFBundleName` if available.
    let bundleName: String?
    /// Alternate searchable names (e.g., `kMDItemAlternateNames`).
    let alternateNames: [String]

    init(
        url: URL,
        bundleID: String? = nil,
        displayName: String? = nil,
        bundleName: String? = nil,
        alternateNames: [String] = []
    ) {
        self.url = url
        self.bundleID = bundleID
        self.displayName = displayName
        self.bundleName = bundleName
        self.alternateNames = alternateNames
    }
}

/// Injectable seam for discovering installed macOS applications.
@MainActor
protocol LauncherAppDiscovering: AnyObject {
    /// Starts live application discovery and calls `onUpdate` whenever results arrive or change.
    /// Returns `false` if live discovery could not start so the caller can fall back immediately.
    @discardableResult
    func start(onUpdate: @escaping @MainActor ([LauncherAppRecord]) -> Void) -> Bool
    func stop()
    /// Returns a Sendable closure that scans fixed application directories to supplement Spotlight
    /// (covering apps omitted from a partial index) and serve as a fallback when Spotlight cannot
    /// start. Executed off the main actor by `LauncherAppIndex`.
    func makeFallbackScanner() -> @Sendable () -> [LauncherAppRecord]
}

/// Pure filesystem scanner used alongside Spotlight and as a fallback when Spotlight is unavailable.
enum LauncherAppDirectoryScanner {
    static func defaultDirectories(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/Applications/Utilities", isDirectory: true),
            URL(fileURLWithPath: "/Applications/Setapp", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
            URL(fileURLWithPath: "/System/Library/CoreServices", isDirectory: true),
            URL(fileURLWithPath: "/System/Library/CoreServices/Applications", isDirectory: true),
            homeDirectory.appendingPathComponent("Applications", isDirectory: true),
            homeDirectory.appendingPathComponent("Applications/Setapp", isDirectory: true),
        ]
    }

    static let defaultMaxSubdirectoryDepth = 2

    static func scan(
        directories: [URL],
        maxSubdirectoryDepth: Int = defaultMaxSubdirectoryDepth,
        fileManager: FileManager = FileManager()
    ) -> [LauncherAppRecord] {
        var records: [LauncherAppRecord] = []
        var visitedDirectories: Set<String> = []
        for directory in directories {
            let depth = directory.standardizedFileURL.path.hasPrefix("/System/Library/CoreServices")
                ? 0
                : max(0, maxSubdirectoryDepth)
            scanDirectory(
                directory,
                remainingDepth: depth,
                visitedDirectories: &visitedDirectories,
                fileManager: fileManager,
                into: &records
            )
        }
        return records
    }

    private static func scanDirectory(
        _ directory: URL,
        remainingDepth: Int,
        visitedDirectories: inout Set<String>,
        fileManager: FileManager,
        into records: inout [LauncherAppRecord]
    ) {
        let canonicalKey = directory.standardizedFileURL.resolvingSymlinksInPath().path
        guard visitedDirectories.insert(canonicalKey).inserted else { return }

        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for url in entries {
            if url.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
                records.append(record(for: url, fileManager: fileManager))

                if LauncherAppIndex.isXcodeBundleName(url.lastPathComponent) {
                    let nestedDirs = [
                        url.appendingPathComponent("Contents/Developer/Applications", isDirectory: true),
                        url.appendingPathComponent("Contents/Applications", isDirectory: true),
                    ]
                    for nestedDir in nestedDirs {
                        guard let nestedEntries = try? fileManager.contentsOfDirectory(
                            at: nestedDir,
                            includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
                            options: [.skipsHiddenFiles]
                        ) else { continue }
                        for nestedURL in nestedEntries
                            where nestedURL.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
                            records.append(record(for: nestedURL, fileManager: fileManager))
                        }
                    }
                }
            } else if remainingDepth > 0, isTraversableAppSubdirectory(url) {
                scanDirectory(
                    url,
                    remainingDepth: remainingDepth - 1,
                    visitedDirectories: &visitedDirectories,
                    fileManager: fileManager,
                    into: &records
                )
            }
        }
    }

    /// Plain folders (like `/Applications/Cisco` or `Chrome Apps.localized`), never symlinks or
    /// packages (`.bundle`, `.framework`, etc.).
    private static func isTraversableAppSubdirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]),
              values.isDirectory == true,
              values.isPackage != true,
              values.isSymbolicLink != true else {
            return false
        }
        let ext = url.pathExtension
        return ext.isEmpty || ext.caseInsensitiveCompare("localized") == .orderedSame
    }

    private static func record(for url: URL, fileManager: FileManager) -> LauncherAppRecord {
        let bundle = Bundle(url: url)
        let bundleID = bundle?.bundleIdentifier
        let info = bundle?.infoDictionary
        let localizedInfo = bundle?.localizedInfoDictionary
        let localizedName = (localizedInfo?["CFBundleDisplayName"] as? String)
            ?? (localizedInfo?["CFBundleName"] as? String)
            ?? fileManager.displayName(atPath: url.path)
        let bundleName = (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String)
        return LauncherAppRecord(
            url: url,
            bundleID: bundleID,
            displayName: localizedName,
            bundleName: bundleName
        )
    }
}

/// Live Spotlight (`NSMetadataQuery`) application discoverer with a fixed-directory fallback.
@MainActor
final class SpotlightAppDiscoverer: LauncherAppDiscovering {
    nonisolated static func defaultSearchScopes(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Library/CoreServices", isDirectory: true),
            homeDirectory.appendingPathComponent("Applications", isDirectory: true),
        ]
    }

    let searchScopes: [URL]
    private let fallbackDirectories: [URL]
    private let fileManager: FileManager

    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var onUpdate: (@MainActor ([LauncherAppRecord]) -> Void)?

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        searchScopes: [URL]? = nil,
        fallbackDirectories: [URL]? = nil,
        fileManager: FileManager = .default
    ) {
        self.searchScopes = searchScopes ?? Self.defaultSearchScopes(homeDirectory: homeDirectory)
        self.fallbackDirectories = fallbackDirectories
            ?? LauncherAppDirectoryScanner.defaultDirectories(homeDirectory: homeDirectory)
        self.fileManager = fileManager
    }

    isolated deinit {
        stop()
    }

    @discardableResult
    func start(onUpdate: @escaping @MainActor ([LauncherAppRecord]) -> Void) -> Bool {
        stop()
        self.onUpdate = onUpdate

        let existingScopes = searchScopes.filter { fileManager.fileExists(atPath: $0.path) }
        guard !existingScopes.isEmpty else { return false }

        let metadataQuery = NSMetadataQuery()
        metadataQuery.predicate = NSPredicate(format: "kMDItemContentType == %@", "com.apple.application-bundle")
        metadataQuery.searchScopes = existingScopes
        metadataQuery.notificationBatchingInterval = 0.25

        let center = NotificationCenter.default
        let names: [NSNotification.Name] = [
            .NSMetadataQueryDidFinishGathering,
            .NSMetadataQueryDidUpdate,
        ]
        observers = names.map { name in
            center.addObserver(forName: name, object: metadataQuery, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.deliverCurrentResults()
                }
            }
        }

        query = metadataQuery
        guard metadataQuery.start() else {
            stop()
            return false
        }
        return true
    }

    func stop() {
        let center = NotificationCenter.default
        for observer in observers {
            center.removeObserver(observer)
        }
        observers = []
        query?.stop()
        query = nil
        onUpdate = nil
    }

    func makeFallbackScanner() -> @Sendable () -> [LauncherAppRecord] {
        let directories = fallbackDirectories
        return { LauncherAppDirectoryScanner.scan(directories: directories) }
    }

    private func deliverCurrentResults() {
        guard let query, let onUpdate else { return }
        query.disableUpdates()
        defer { query.enableUpdates() }

        var records: [LauncherAppRecord] = []
        records.reserveCapacity(query.resultCount)
        for index in 0..<query.resultCount {
            guard let item = query.result(at: index) as? NSMetadataItem,
                  let path = item.value(forAttribute: NSMetadataItemPathKey as String) as? String else {
                continue
            }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let bundleID = item.value(forAttribute: "kMDItemCFBundleIdentifier") as? String
            let displayName = item.value(forAttribute: NSMetadataItemDisplayNameKey as String) as? String
            let fsName = item.value(forAttribute: NSMetadataItemFSNameKey as String) as? String
            var alternateNames = (item.value(forAttribute: "kMDItemAlternateNames") as? [String]) ?? []
            if let fsName, !fsName.isEmpty {
                alternateNames.append(fsName)
            }
            records.append(LauncherAppRecord(
                url: url,
                bundleID: bundleID,
                displayName: displayName,
                bundleName: nil,
                alternateNames: alternateNames
            ))
        }
        onUpdate(records)
    }
}

/// Maintains the normalized, deduplicated list of launchable macOS applications.
@MainActor
final class LauncherAppIndex {
    typealias WorkRunner = @MainActor (
        _ work: @escaping @Sendable () -> [LauncherItem],
        _ finish: @escaping @MainActor ([LauncherItem]) -> Void
    ) -> Task<Void, Never>?

    nonisolated static var defaultExcludedBundleIDs: Set<String> {
        var ids: Set<String> = [
            "io.github.christianvilen.mysli",
            "io.github.christianvilen.mysli.rc",
        ]
        if let mainID = Bundle.main.bundleIdentifier, !mainID.isEmpty {
            ids.insert(mainID)
        }
        return ids
    }

    /// User-facing utilities in `/System/Library/CoreServices/Applications/` allowed alongside `Finder.app`.
    private nonisolated static let allowedCoreServicesApplications: Set<String> = [
        "Archive Utility.app",
        "Directory Utility.app",
        "Feedback Assistant.app",
        "Screen Sharing.app",
        "Ticket Viewer.app",
        "Wireless Diagnostics.app",
    ]

    private let discoverer: LauncherAppDiscovering
    private let excludedBundleIDs: Set<String>
    private let canonicalURL: @Sendable (URL) -> URL
    private let runWork: WorkRunner

    private var activeTask: Task<Void, Never>?
    private var updateGeneration = 0

    private(set) var isStarted = false
    private(set) var items: [LauncherItem] = []
    var onChange: (([LauncherItem]) -> Void)?

    init(
        discoverer: LauncherAppDiscovering = SpotlightAppDiscoverer(),
        excludedBundleIDs: Set<String> = LauncherAppIndex.defaultExcludedBundleIDs,
        canonicalURL: @escaping @Sendable (URL) -> URL = { LauncherAppIndex.defaultCanonicalURL($0) },
        runWork: @escaping WorkRunner = LauncherAppIndex.runOffMainThread
    ) {
        self.discoverer = discoverer
        self.excludedBundleIDs = excludedBundleIDs
        self.canonicalURL = canonicalURL
        self.runWork = runWork
    }

    isolated deinit {
        stop()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        let started = discoverer.start { [weak self] records in
            self?.applyDiscoveredRecords(records)
        }
        if !started {
            refreshFromFallback()
        }
    }

    func stop() {
        activeTask?.cancel()
        activeTask = nil
        updateGeneration += 1
        guard isStarted else { return }
        isStarted = false
        discoverer.stop()
    }

    func refreshFromFallback() {
        let fallbackScan = discoverer.makeFallbackScanner()
        let excluded = excludedBundleIDs
        let canonicalize = canonicalURL
        scheduleBuild {
            Self.buildItems(from: fallbackScan(), excludedBundleIDs: excluded, canonicalURL: canonicalize)
        }
    }

    func waitForPendingWork() async {
        await activeTask?.value
    }

    static func runOffMainThread(
        _ work: @escaping @Sendable () -> [LauncherItem],
        finish: @escaping @MainActor ([LauncherItem]) -> Void
    ) -> Task<Void, Never>? {
        Task { @MainActor in
            let built = await runConcurrent(work)
            guard !Task.isCancelled else { return }
            finish(built)
        }
    }

    /// Synchronous runner for deterministic unit tests.
    static func runSynchronously(
        _ work: @escaping @Sendable () -> [LauncherItem],
        finish: @escaping @MainActor ([LauncherItem]) -> Void
    ) -> Task<Void, Never>? {
        finish(work())
        return nil
    }

    @concurrent
    private nonisolated static func runConcurrent(_ work: @Sendable () -> [LauncherItem]) async -> [LauncherItem] {
        work()
    }

    private func applyDiscoveredRecords(_ records: [LauncherAppRecord]) {
        let fallbackScan = discoverer.makeFallbackScanner()
        let excluded = excludedBundleIDs
        let canonicalize = canonicalURL
        scheduleBuild {
            // Merge the directory scan with Spotlight results so apps omitted from a partial
            // Spotlight index (for example Xcode.app) still appear, while Spotlight's richer
            // metadata wins deduplication ties for apps indexed by both.
            Self.buildItems(
                from: records + fallbackScan(),
                excludedBundleIDs: excluded,
                canonicalURL: canonicalize
            )
        }
    }

    private func scheduleBuild(_ work: @escaping @Sendable () -> [LauncherItem]) {
        activeTask?.cancel()
        updateGeneration += 1
        let generation = updateGeneration
        activeTask = runWork(work) { [weak self] built in
            guard let self, self.updateGeneration == generation else { return }
            self.activeTask = nil
            self.updateItems(built)
        }
    }

    private func updateItems(_ newItems: [LauncherItem]) {
        guard newItems != items else { return }
        items = newItems
        onChange?(newItems)
    }

    // MARK: - Pure normalization, filtering, and deduplication

    private struct Candidate {
        let record: LauncherAppRecord
        let canonical: URL
        let normalizedPath: String
        let bundleID: String?
        let priority: Int
    }

    nonisolated static func defaultCanonicalURL(_ url: URL) -> URL {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let stripped = stripDataVolumePrefix(resolved.path)
        if stripped != resolved.path {
            return URL(fileURLWithPath: stripped, isDirectory: resolved.hasDirectoryPath)
        }
        return resolved
    }

    nonisolated static func buildItems(
        from records: [LauncherAppRecord],
        excludedBundleIDs: Set<String> = defaultExcludedBundleIDs,
        canonicalURL: (URL) -> URL = defaultCanonicalURL
    ) -> [LauncherItem] {
        let excluded = Set(excludedBundleIDs.map { $0.lowercased() })

        // 1. Filter invalid/excluded bundles and deduplicate by canonical URL path.
        var byPath: [String: Candidate] = [:]
        for record in records {
            let canonical = canonicalURL(record.url)
            let normalizedPath = stripDataVolumePrefix(canonical.path)
            let bundleID = trimmedNonEmpty(record.bundleID)

            guard isEligibleBundle(url: canonical, normalizedPath: normalizedPath, bundleID: bundleID, excludedBundleIDs: excluded) else {
                continue
            }

            let candidate = Candidate(
                record: record,
                canonical: canonical,
                normalizedPath: normalizedPath,
                bundleID: bundleID,
                priority: locationPriority(for: normalizedPath)
            )
            let pathKey = normalizedPath.lowercased()
            if let existing = byPath[pathKey] {
                if isBetter(candidate, than: existing) {
                    byPath[pathKey] = candidate
                }
            } else {
                byPath[pathKey] = candidate
            }
        }

        // 2. Deduplicate by bundle identifier (keeping the highest-priority install location).
        var byBundleID: [String: Candidate] = [:]
        var withoutBundleID: [Candidate] = []
        for candidate in byPath.values {
            if let bundleID = candidate.bundleID {
                let key = bundleID.lowercased()
                if let existing = byBundleID[key] {
                    if isBetter(candidate, than: existing) {
                        byBundleID[key] = candidate
                    }
                } else {
                    byBundleID[key] = candidate
                }
            } else {
                withoutBundleID.append(candidate)
            }
        }

        let winners = Array(byBundleID.values) + withoutBundleID
        return winners
            .map { makeItem(from: $0.record, canonicalURL: $0.canonical, normalizedPath: $0.normalizedPath, bundleID: $0.bundleID) }
            .sorted { lhs, rhs in
                let order = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
                if order != .orderedSame { return order == .orderedAscending }
                return lhs.id < rhs.id
            }
    }

    nonisolated static func isXcodeBundleName(_ lastPathComponent: String) -> Bool {
        let lower = lastPathComponent.lowercased()
        return lower.hasPrefix("xcode") && lower.hasSuffix(".app")
    }

    private nonisolated static func isEligibleBundle(
        url: URL,
        normalizedPath: String,
        bundleID: String?,
        excludedBundleIDs: Set<String>
    ) -> Bool {
        guard url.pathExtension.caseInsensitiveCompare("app") == .orderedSame else { return false }
        let stem = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stem.isEmpty else { return false }

        if let bundleID, excludedBundleIDs.contains(bundleID.lowercased()) {
            return false
        }

        let components = normalizedPath.split(separator: "/").map(String.init)
        if components.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }) {
            return false
        }

        // Exclude `/System/Library/` helpers and daemons except Finder and allowlisted CoreServices apps.
        if normalizedPath.hasPrefix("/System/Library/") {
            if normalizedPath == "/System/Library/CoreServices/Finder.app" {
                return true
            }
            if components.count == 5,
               components[0] == "System",
               components[1] == "Library",
               components[2] == "CoreServices",
               components[3] == "Applications",
               allowedCoreServicesApplications.contains(components[4]) {
                return true
            }
            return false
        }

        // Exclude `.app` bundles nested inside another `.app` unless explicitly allowlisted under Xcode.
        let ancestors = components.dropLast()
        if let enclosingIndex = ancestors.firstIndex(where: { $0.lowercased().hasSuffix(".app") }) {
            guard isXcodeBundleName(components[enclosingIndex]) else { return false }
            let relative = Array(components[(enclosingIndex + 1)...])
            let isDeveloperApp = relative.count == 4
                && relative[0] == "Contents"
                && relative[1] == "Developer"
                && relative[2] == "Applications"
            let isLegacyXcodeApp = relative.count == 3
                && relative[0] == "Contents"
                && relative[1] == "Applications"
            guard isDeveloperApp || isLegacyXcodeApp else { return false }
        }

        return true
    }

    private nonisolated static func makeItem(
        from record: LauncherAppRecord,
        canonicalURL: URL,
        normalizedPath: String,
        bundleID: String?
    ) -> LauncherItem {
        let filenameStem = canonicalURL.deletingPathExtension().lastPathComponent
        let displayName = stripAppSuffix(record.displayName)
        let bundleName = stripAppSuffix(record.bundleName)
        let title = displayName ?? bundleName ?? filenameStem

        var aliases: [String] = []
        var seen: Set<String> = [title.lowercased()]
        func appendAlias(_ candidate: String?) {
            guard let clean = stripAppSuffix(candidate) else { return }
            let key = clean.lowercased()
            guard !seen.contains(key) else { return }
            seen.insert(key)
            aliases.append(clean)
        }

        appendAlias(filenameStem)
        appendAlias(bundleName)
        appendAlias(displayName)
        for alternate in record.alternateNames {
            appendAlias(alternate)
        }
        if bundleID?.lowercased() == "com.apple.systempreferences" {
            for alias in ["prefs", "preferences", "settings", "System Preferences"] {
                appendAlias(alias)
            }
        }

        let itemID = bundleID ?? canonicalURL.path
        return LauncherItem(
            id: itemID,
            category: .app,
            title: title,
            subtitle: subtitle(for: normalizedPath),
            searchAliases: aliases,
            iconPath: canonicalURL.path,
            symbolName: nil,
            isRunning: false,
            primaryAction: .openApp(url: canonicalURL, bundleID: bundleID),
            secondaryActions: [.revealInFinder, .copyPath],
            allowInEmptySuggestions: true
        )
    }

    private nonisolated static func subtitle(for normalizedPath: String) -> String {
        if normalizedPath.hasPrefix("/Applications/Utilities/") || normalizedPath.hasPrefix("/System/Applications/Utilities/") {
            return "Utilities"
        }
        if normalizedPath.contains("/Setapp/") {
            return "Setapp"
        }
        if normalizedPath.contains(".app/Contents/") {
            return "Developer Tool"
        }
        if normalizedPath.hasPrefix("/System/Library/CoreServices/") {
            return "System"
        }
        return "Application"
    }

    private nonisolated static func locationPriority(for normalizedPath: String) -> Int {
        if normalizedPath.hasPrefix("/Applications/") { return 0 }
        if normalizedPath.hasPrefix("/System/Applications/")
            || normalizedPath.hasPrefix("/System/Cryptexes/App/System/Applications/")
            || normalizedPath.hasPrefix("/System/Volumes/Preboot/Cryptexes/App/System/Applications/") {
            return 1
        }
        if normalizedPath.hasPrefix("/System/Library/CoreServices/") { return 2 }
        if normalizedPath.contains("/Applications/") { return 3 }
        return 4
    }

    private nonisolated static func isBetter(_ lhs: Candidate, than rhs: Candidate) -> Bool {
        if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
        let lhsMeta = (lhs.record.displayName != nil ? 1 : 0) + (lhs.bundleID != nil ? 1 : 0) + lhs.record.alternateNames.count
        let rhsMeta = (rhs.record.displayName != nil ? 1 : 0) + (rhs.bundleID != nil ? 1 : 0) + rhs.record.alternateNames.count
        if lhsMeta != rhsMeta { return lhsMeta > rhsMeta }
        return lhs.normalizedPath < rhs.normalizedPath
    }

    private nonisolated static func stripDataVolumePrefix(_ path: String) -> String {
        let prefix = "/System/Volumes/Data"
        if path.hasPrefix(prefix + "/") {
            return String(path.dropFirst(prefix.count))
        }
        return path
    }

    private nonisolated static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private nonisolated static func stripAppSuffix(_ value: String?) -> String? {
        guard let trimmed = trimmedNonEmpty(value) else { return nil }
        if trimmed.lowercased().hasSuffix(".app"), trimmed.count > 4 {
            return String(trimmed.dropLast(4))
        }
        return trimmed
    }
}
