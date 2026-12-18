import Cocoa
import Darwin
import ImageIO
import os

// MARK: - Preview Content Types

enum LauncherPreviewScope: String, Hashable, Sendable {
    case inline
    case expanded

    var maxTextBytes: Int {
        switch self {
        case .inline: 16_384
        case .expanded: 131_072
        }
    }

    var maxTextLines: Int {
        switch self {
        case .inline: 120
        case .expanded: 1_500
        }
    }

    var maxFolderEntries: Int {
        switch self {
        case .inline: 10
        case .expanded: 80
        }
    }
}

enum LauncherCodeLanguage: Equatable, Sendable {
    enum SyntaxKind: Equatable, Sendable {
        case swift
        case cLike
        case hashScript
        case json
        case markup
    }

    case code(SyntaxKind)
    case markdown
    case plainText

    private static let swiftExtensions: Set<String> = ["swift"]
    private static let cLikeExtensions: Set<String> = [
        "c", "h", "cc", "cpp", "cxx", "hpp", "hh", "m", "mm",
        "js", "jsx", "mjs", "cjs", "ts", "tsx", "mts", "cts",
        "go", "rs", "java", "kt", "kts", "cs", "dart", "zig",
        "css", "scss", "less", "php", "sql", "graphql", "gql",
        "metal", "glsl", "proto", "scala", "groovy", "gradle",
    ]
    private static let hashScriptExtensions: Set<String> = [
        "py", "pyi", "rb", "sh", "zsh", "bash", "fish", "ksh",
        "yml", "yaml", "toml", "ini", "cfg", "conf", "properties",
        "xcconfig", "pbxproj", "cmake", "makefile", "mk", "just",
        "dockerfile", "tf", "tfvars", "hcl", "r", "pl", "pm",
        "awk", "sed", "env", "gitignore", "gitattributes", "npmrc",
        "editorconfig", "dockerignore", "flake8", "pylintrc",
    ]
    private static let jsonExtensions: Set<String> = ["json", "jsonc", "jsonl", "geojson", "har", "webmanifest", "xcstrings", "resolved"]
    private static let markupExtensions: Set<String> = ["html", "htm", "xml", "plist", "svg", "entitlements", "xcent", "astro", "vue", "svelte", "xhtml", "xsl"]
    private static let markdownExtensions: Set<String> = ["md", "markdown", "mdx", "rst", "adoc", "org"]
    private static let plainTextExtensions: Set<String> = ["txt", "text", "log", "csv", "tsv", "diff", "patch", "strings", "stringsdict", "srt", "vtt", "ics", "vcf", "pem", "pub"]

    private static let knownCodeFilenames: [String: LauncherCodeLanguage] = [
        "makefile": .code(.hashScript),
        "gnumakefile": .code(.hashScript),
        "justfile": .code(.hashScript),
        "dockerfile": .code(.hashScript),
        "podfile": .code(.hashScript),
        "brewfile": .code(.hashScript),
        "gemfile": .code(.hashScript),
        "rakefile": .code(.hashScript),
        "fastfile": .code(.hashScript),
        "appfile": .code(.hashScript),
        "procfile": .code(.hashScript),
        "vagrantfile": .code(.hashScript),
        "cmakelists.txt": .code(.hashScript),
        "package.resolved": .code(.json),
        ".env": .code(.hashScript),
        ".gitignore": .code(.hashScript),
        ".gitattributes": .code(.hashScript),
        ".gitconfig": .code(.hashScript),
        ".zshrc": .code(.hashScript),
        ".zshenv": .code(.hashScript),
        ".zprofile": .code(.hashScript),
        ".bashrc": .code(.hashScript),
        ".bash_profile": .code(.hashScript),
        ".profile": .code(.hashScript),
        ".editorconfig": .code(.hashScript),
        ".npmrc": .code(.hashScript),
        ".prettierrc": .code(.json),
        ".eslintrc": .code(.json),
        "readme": .markdown,
        "license": .plainText,
        "copying": .plainText,
        "changelog": .markdown,
        "authors": .plainText,
        "notice": .plainText,
    ]

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp", "icns", "ico", "avif",
    ]

    static func detect(for file: LauncherFileMetadata) -> LauncherCodeLanguage? {
        guard !file.isDirectory else { return nil }
        let lowerName = file.name.lowercased()
        if let exact = knownCodeFilenames[lowerName] {
            return exact
        }
        let ext = file.fileExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        if swiftExtensions.contains(ext) { return .code(.swift) }
        if cLikeExtensions.contains(ext) { return .code(.cLike) }
        if hashScriptExtensions.contains(ext) { return .code(.hashScript) }
        if jsonExtensions.contains(ext) { return .code(.json) }
        if markupExtensions.contains(ext) { return .code(.markup) }
        if markdownExtensions.contains(ext) { return .markdown }
        if plainTextExtensions.contains(ext) { return .plainText }
        return nil
    }

    static func isImage(_ file: LauncherFileMetadata) -> Bool {
        guard !file.isDirectory else { return false }
        return imageExtensions.contains(file.fileExtension.lowercased())
    }

    static func isPackageDirectory(_ file: LauncherFileMetadata) -> Bool {
        guard file.isDirectory else { return false }
        return LauncherFileExclusionRules.packageExtensions.contains(file.fileExtension.lowercased())
    }
}

struct LauncherFolderPreviewEntry: Equatable, Sendable {
    let name: String
    let isDirectory: Bool
    let size: UInt64?
    let modifiedAt: Date?
}

struct LauncherImageDimensions: Equatable, Sendable {
    let width: Int
    let height: Int

    var formatted: String { "\(width) × \(height)" }
}

enum LauncherFileContentResult: Equatable, Sendable {
    case text(String, language: LauncherCodeLanguage, truncated: Bool)
    case folder(entries: [LauncherFolderPreviewEntry], totalCount: Int)
    case imageDimensions(LauncherImageDimensions)
    case quickLookReady(URL, dimensions: LauncherImageDimensions? = nil)
    case dataless
    case unavailable
}

// MARK: - Content Loader

protocol LauncherFileContentLoading: AnyObject {
    @MainActor
    func loadContent(
        for file: LauncherFileMetadata,
        scope: LauncherPreviewScope,
        completion: @escaping @MainActor (LauncherFileContentResult) -> Void
    ) -> AnyObject?

    @MainActor
    func cancel(_ token: AnyObject)

    @MainActor
    func clearCache()
}

final class SystemFileContentLoader: LauncherFileContentLoading {
    typealias DatalessCheck = @Sendable (URL) -> Bool

    private static let maxInspectedFolderEntries = 2_000
    private static let maxPackageInspectionDepth = 3
    private static let maxPackageInspectedEntries = 256

    private final class CachedResult: NSObject {
        let value: LauncherFileContentResult
        init(_ value: LauncherFileContentResult) { self.value = value }
    }

    private final class RequestToken: Sendable {
        struct State: Sendable {
            var isCancelled = false
            var task: Task<Void, Never>?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func attachTask(_ task: Task<Void, Never>) {
            let shouldCancel = state.withLock { current -> Bool in
                if current.isCancelled { return true }
                current.task = task
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        var isCancelled: Bool {
            state.withLock { $0.isCancelled }
        }

        func cancel() {
            let task = state.withLock { current -> Task<Void, Never>? in
                guard !current.isCancelled else { return nil }
                current.isCancelled = true
                let t = current.task
                current.task = nil
                return t
            }
            task?.cancel()
        }
    }

    private enum SafePathCheck {
        case regularFile(resolvedPath: String, stat: stat)
        case directory(resolvedPath: String)
        case dataless
        case unsupported
    }

    private enum PackageInspection {
        case safe
        case dataless
        case excluded
    }

    private let cache = NSCache<NSString, CachedResult>()
    private let excludedRulesLock: OSAllocatedUnfairLock<LauncherFileExclusionRules?>
    private let isDatalessOnDisk: DatalessCheck

    init(
        countLimit: Int = 80,
        excludedFolder: URL? = nil,
        isDatalessOnDisk: @escaping DatalessCheck = { SystemFileThumbnailLoader.systemIsDatalessOnDisk($0) }
    ) {
        self.isDatalessOnDisk = isDatalessOnDisk
        self.excludedRulesLock = OSAllocatedUnfairLock(
            initialState: excludedFolder.map { LauncherFileExclusionRules(excludedFolder: $0) }
        )
        self.cache.countLimit = countLimit
    }

    @MainActor
    func updateExcludedFolder(_ url: URL?) {
        let next = url.map { LauncherFileExclusionRules(excludedFolder: $0) }
        let changed = excludedRulesLock.withLock { current -> Bool in
            guard current != next else { return false }
            current = next
            return true
        }
        if changed {
            cache.removeAllObjects()
        }
    }

    @MainActor
    func loadContent(
        for file: LauncherFileMetadata,
        scope: LauncherPreviewScope,
        completion: @escaping @MainActor (LauncherFileContentResult) -> Void
    ) -> AnyObject? {
        if file.isDataless {
            completion(.dataless)
            return nil
        }

        let excluded = excludedRulesLock.withLock { $0 }
        if let excluded, excluded.isExcluded(file.path) {
            completion(.unavailable)
            return nil
        }

        let key = Self.cacheKey(for: file, scope: scope)
        if let cached = cache.object(forKey: key as NSString) {
            completion(cached.value)
            return nil
        }

        let token = RequestToken()
        let check = isDatalessOnDisk
        let task = Task { [weak self] in
            let result = await Self.loadOffMainThread(
                file: file,
                scope: scope,
                excluded: excluded,
                isDatalessOnDisk: check
            )
            guard !Task.isCancelled, !token.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard !token.isCancelled else { return }
                switch result {
                case .text, .folder, .imageDimensions:
                    self?.cache.setObject(CachedResult(result), forKey: key as NSString)
                case .quickLookReady, .dataless, .unavailable:
                    break
                }
                completion(result)
            }
        }
        token.attachTask(task)
        return token
    }

    @MainActor
    func cancel(_ token: AnyObject) {
        guard let requestToken = token as? RequestToken else { return }
        requestToken.cancel()
    }

    @MainActor
    func clearCache() {
        cache.removeAllObjects()
    }

    private static func cacheKey(for file: LauncherFileMetadata, scope: LauncherPreviewScope) -> String {
        let mtime = file.modifiedAt.map { Int64($0.timeIntervalSince1970) } ?? -1
        return "\(file.path)|\(file.size)|\(mtime)|\(scope.rawValue)"
    }

    @concurrent
    private static func loadOffMainThread(
        file: LauncherFileMetadata,
        scope: LauncherPreviewScope,
        excluded: LauncherFileExclusionRules?,
        isDatalessOnDisk: DatalessCheck
    ) async -> LauncherFileContentResult {
        if isDatalessOnDisk(file.url) {
            return .dataless
        }

        if file.isDirectory && !LauncherCodeLanguage.isPackageDirectory(file) {
            return loadFolderEntries(at: file.url, maxEntries: scope.maxFolderEntries, excluded: excluded)
        }

        if let language = LauncherCodeLanguage.detect(for: file) {
            if let textResult = readBoundedUTF8Text(
                at: file.url,
                language: language,
                maxBytes: scope.maxTextBytes,
                maxLines: scope.maxTextLines,
                excluded: excluded
            ) {
                return textResult
            }
            if scope == .expanded {
                return quickLookResultIfSafe(for: file, excluded: excluded, isDatalessOnDisk: isDatalessOnDisk)
            }
            return .unavailable
        }

        if scope == .inline {
            if LauncherCodeLanguage.isImage(file), let dimensions = readImageDimensions(at: file.url, excluded: excluded) {
                return .imageDimensions(dimensions)
            }
            return .unavailable
        }

        return quickLookResultIfSafe(for: file, excluded: excluded, isDatalessOnDisk: isDatalessOnDisk)
    }

    private static func quickLookResultIfSafe(
        for file: LauncherFileMetadata,
        excluded: LauncherFileExclusionRules?,
        isDatalessOnDisk: DatalessCheck
    ) -> LauncherFileContentResult {
        switch inspectSafePath(file.url.path, excluded: excluded) {
        case .dataless:
            return .dataless
        case .regularFile:
            let dimensions = LauncherCodeLanguage.isImage(file) ? readImageDimensions(at: file.url, excluded: excluded) : nil
            return .quickLookReady(file.url, dimensions: dimensions)
        case .directory(let resolvedPath):
            switch inspectPackageContents(at: resolvedPath, excluded: excluded, isDatalessOnDisk: isDatalessOnDisk) {
            case .dataless:
                return .dataless
            case .excluded:
                return .unavailable
            case .safe:
                return .quickLookReady(file.url, dimensions: nil)
            }
        case .unsupported:
            return .unavailable
        }
    }

    /// Bounded shallow scan of package directory entries so Quick Look never opens a bundle
    /// containing evicted `SF_DATALESS` iCloud files or symlinks into an excluded folder.
    private static func inspectPackageContents(
        at rootPath: String,
        excluded: LauncherFileExclusionRules?,
        isDatalessOnDisk: DatalessCheck
    ) -> PackageInspection {
        var queue: [(path: String, depth: Int)] = [(rootPath, 0)]
        var cursor = 0
        var visited = 0
        while cursor < queue.count && visited < maxPackageInspectedEntries {
            if Task.isCancelled { return .excluded }
            let (dirPath, depth) = queue[cursor]
            cursor += 1
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dirPath) else { continue }
            for name in names where visited < maxPackageInspectedEntries {
                visited += 1
                let childPath = dirPath == "/" ? "/\(name)" : "\(dirPath)/\(name)"
                if let excluded, excluded.isExcluded(childPath) {
                    return .excluded
                }
                var childStat = stat()
                guard lstat(childPath, &childStat) == 0 else { continue }
                if (childStat.st_flags & LauncherFileCrawler.sfDatalessFlag) != 0 {
                    return .dataless
                }
                if isDatalessOnDisk(URL(fileURLWithPath: childPath)) {
                    return .dataless
                }
                let mode = childStat.st_mode & S_IFMT
                if mode == S_IFLNK {
                    if let resolvedPtr = realpath(childPath, nil) {
                        defer { free(resolvedPtr) }
                        let resolvedChild = String(cString: resolvedPtr)
                        if let excluded, excluded.isExcluded(resolvedChild) {
                            return .excluded
                        }
                        var targetStat = stat()
                        if lstat(resolvedChild, &targetStat) == 0,
                           (targetStat.st_flags & LauncherFileCrawler.sfDatalessFlag) != 0 {
                            return .dataless
                        }
                    }
                } else if mode == S_IFDIR, depth + 1 < maxPackageInspectionDepth {
                    queue.append((childPath, depth + 1))
                }
            }
        }
        return .safe
    }

    /// Inspects `path` using metadata-only `lstat`/`realpath` without opening or materializing
    /// file data. Rejects FIFOs, devices, sockets, broken symlinks, excluded targets, and `SF_DATALESS` placeholders.
    private static func inspectSafePath(
        _ path: String,
        excluded: LauncherFileExclusionRules? = nil
    ) -> SafePathCheck {
        if let excluded, excluded.isExcluded(path) {
            return .unsupported
        }
        var lst = stat()
        guard lstat(path, &lst) == 0 else { return .unsupported }
        if (lst.st_flags & LauncherFileCrawler.sfDatalessFlag) != 0 {
            return .dataless
        }

        guard let resolvedPtr = realpath(path, nil) else { return .unsupported }
        defer { free(resolvedPtr) }
        let targetPath = String(cString: resolvedPtr)
        if let excluded, excluded.isExcluded(targetPath) {
            return .unsupported
        }

        let st: stat
        if (lst.st_mode & S_IFMT) == S_IFLNK || targetPath != path {
            var targetStat = stat()
            guard lstat(targetPath, &targetStat) == 0 else { return .unsupported }
            if (targetStat.st_flags & LauncherFileCrawler.sfDatalessFlag) != 0 {
                return .dataless
            }
            st = targetStat
        } else {
            st = lst
        }

        switch st.st_mode & S_IFMT {
        case S_IFREG:
            return .regularFile(resolvedPath: targetPath, stat: st)
        case S_IFDIR:
            return .directory(resolvedPath: targetPath)
        default:
            return .unsupported
        }
    }

    static func readBoundedUTF8Text(
        at url: URL,
        language: LauncherCodeLanguage,
        maxBytes: Int,
        maxLines: Int,
        excluded: LauncherFileExclusionRules? = nil
    ) -> LauncherFileContentResult? {
        // Verify S_IFREG and !SF_DATALESS BEFORE calling open(2), because open() on an iCloud
        // placeholder triggers silent fileproviderd downloads and open() on FIFOs/devices can
        // block or trigger side effects.
        let resolvedPath: String
        let preStat: stat
        switch inspectSafePath(url.path, excluded: excluded) {
        case .dataless:
            return .dataless
        case .regularFile(let path, let st):
            resolvedPath = path
            preStat = st
        case .directory, .unsupported:
            return nil
        }

        var fd: Int32 = -1
        while true {
            fd = Darwin.open(resolvedPath, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            if fd < 0 && errno == EINTR { continue }
            break
        }
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var f = stat()
        guard fstat(fd, &f) == 0,
              (f.st_mode & S_IFMT) == S_IFREG,
              f.st_dev == preStat.st_dev,
              f.st_ino == preStat.st_ino else {
            return nil
        }
        if (f.st_flags & LauncherFileCrawler.sfDatalessFlag) != 0 {
            return .dataless
        }

        // Read up to maxBytes + 1 so we know whether the file was truncated by byte size.
        let readLimit = maxBytes + 1
        var buffer = [UInt8](repeating: 0, count: readLimit)
        var totalRead = 0
        while totalRead < readLimit {
            let chunk = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: totalRead), readLimit - totalRead)
            }
            if chunk < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if chunk == 0 { break }
            totalRead += chunk
        }

        let hitByteLimit = totalRead > maxBytes
        var sliceEnd = min(totalRead, maxBytes)

        // Guard against misnamed binaries: reject files with NUL bytes in the sampled range.
        for i in 0..<sliceEnd where buffer[i] == 0 {
            return nil
        }

        // Trim any incomplete trailing UTF-8 multibyte sequence when we stopped mid-character.
        if hitByteLimit && sliceEnd > 0 {
            sliceEnd = trimIncompleteTrailingUTF8(buffer, length: sliceEnd)
        }

        let rawSlice = buffer[0..<sliceEnd]
        guard var decoded = String(bytes: rawSlice, encoding: .utf8) else {
            return nil
        }

        // Normalize CRLF / CR line endings cleanly for display (check UTF-8 byte 0x0D because
        // Swift `String.contains("\r")` treats "\r\n" as a distinct extended grapheme cluster).
        if decoded.utf8.contains(0x0D) {
            decoded = decoded.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        }

        var hitLineLimit = false
        var lineCount = 0
        var cutoffIndex = decoded.endIndex
        for idx in decoded.indices {
            if decoded[idx] == "\n" {
                lineCount += 1
                if lineCount >= maxLines {
                    // Only flag truncation when content remains after the maxLines-th newline.
                    if decoded.index(after: idx) < decoded.endIndex {
                        cutoffIndex = idx
                        hitLineLimit = true
                    }
                    break
                }
            }
        }
        if hitLineLimit {
            decoded = String(decoded[..<cutoffIndex])
        }

        return .text(decoded, language: language, truncated: hitByteLimit || hitLineLimit)
    }

    static func trimIncompleteTrailingUTF8(_ bytes: [UInt8], length: Int) -> Int {
        guard length > 0 else { return 0 }
        var i = length - 1
        var continuations = 0
        while i >= 0 && continuations < 3 && (bytes[i] & 0xC0) == 0x80 {
            continuations += 1
            i -= 1
        }
        guard i >= 0 else { return length }
        let lead = bytes[i]
        let expectedLength: Int
        if lead < 0x80 {
            expectedLength = 1
        } else if lead >= 0xC2 && lead <= 0xDF {
            expectedLength = 2
        } else if lead >= 0xE0 && lead <= 0xEF {
            expectedLength = 3
        } else if lead >= 0xF0 && lead <= 0xF4 {
            expectedLength = 4
        } else {
            // Invalid UTF-8 lead byte (0x80..0xBF, 0xC0, 0xC1, 0xF5..0xFF): leave intact so
            // String(bytes:encoding:.utf8) rejects corrupt/binary data instead of stripping it.
            return length
        }

        let actualLength = length - i
        return actualLength < expectedLength ? i : length
    }

    static func loadFolderEntries(
        at url: URL,
        maxEntries: Int,
        excluded: LauncherFileExclusionRules? = nil
    ) -> LauncherFileContentResult {
        switch inspectSafePath(url.path, excluded: excluded) {
        case .dataless:
            return .dataless
        case .directory:
            break
        case .regularFile, .unsupported:
            return .unavailable
        }

        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: keys,
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
        ) else {
            return .unavailable
        }

        let keySet = Set(keys)
        var entries: [LauncherFolderPreviewEntry] = []
        entries.reserveCapacity(min(maxEntries * 2, 128))
        var inspected = 0
        var totalCount = 0

        for case let child as URL in enumerator {
            inspected += 1
            if (inspected & 0x3F) == 0 && Task.isCancelled {
                return .unavailable
            }
            let name = child.lastPathComponent
            guard name != ".DS_Store" else { continue }
            totalCount += 1
            if entries.count < maxInspectedFolderEntries {
                let values = try? child.resourceValues(forKeys: keySet)
                let isDir = (values?.isDirectory ?? false) && !(values?.isPackage ?? false)
                let size: UInt64? = isDir ? nil : values?.fileSize.map { UInt64(max(0, $0)) }
                entries.append(LauncherFolderPreviewEntry(
                    name: name,
                    isDirectory: isDir,
                    size: size,
                    modifiedAt: values?.contentModificationDate
                ))
            }
            if inspected >= maxInspectedFolderEntries {
                // Keep counting remaining entries cheaply without fetching resourceValues.
                while let next = enumerator.nextObject() as? URL {
                    inspected += 1
                    if (inspected & 0xFF) == 0 && Task.isCancelled { return .unavailable }
                    if next.lastPathComponent != ".DS_Store" {
                        totalCount += 1
                    }
                    if inspected >= maxInspectedFolderEntries * 5 {
                        break
                    }
                }
                break
            }
        }

        entries.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        return .folder(entries: Array(entries.prefix(maxEntries)), totalCount: totalCount)
    }

    static func readImageDimensions(
        at url: URL,
        excluded: LauncherFileExclusionRules? = nil
    ) -> LauncherImageDimensions? {
        // Verify S_IFREG and !SF_DATALESS before passing to CGImageSource so FIFOs/devices
        // cannot block the cooperative thread pool and iCloud placeholders never materialize.
        guard case .regularFile(let resolvedPath, _) = inspectSafePath(url.path, excluded: excluded) else {
            return nil
        }
        let resolvedURL = URL(fileURLWithPath: resolvedPath)
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(resolvedURL as CFURL, options),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            return nil
        }
        return LauncherImageDimensions(width: width, height: height)
    }
}

final class InertFileContentLoader: LauncherFileContentLoading {
    @MainActor
    func loadContent(
        for file: LauncherFileMetadata,
        scope: LauncherPreviewScope,
        completion: @escaping @MainActor (LauncherFileContentResult) -> Void
    ) -> AnyObject? {
        completion(file.isDataless ? .dataless : .unavailable)
        return nil
    }

    @MainActor func cancel(_ token: AnyObject) {}
    @MainActor func clearCache() {}
}

// MARK: - Lightweight Native Syntax Highlighter

enum LauncherSyntaxHighlighter {
    /// Fall back to plain monospaced text when a single line exceeds this length (minified JS/JSON)
    /// so main-thread highlighting and TextKit layout stay fast on 128 KB files.
    private static let maxHighlightedLineLength = 2_000
    private static let maxHighlightedUTF16Length = 65_536

    private static let swiftKeywords: Set<String> = [
        "actor", "as", "async", "await", "break", "case", "catch", "class", "continue",
        "default", "defer", "deinit", "do", "else", "enum", "extension", "fallthrough",
        "false", "fileprivate", "final", "for", "func", "guard", "if", "import", "in",
        "init", "inout", "internal", "is", "isolated", "let", "mutating", "nil",
        "nonisolated", "open", "operator", "override", "private", "protocol", "public",
        "repeat", "required", "rethrows", "return", "self", "Self", "some", "static",
        "struct", "subscript", "super", "switch", "throw", "throws", "true", "try",
        "typealias", "var", "weak", "where", "while", "any", "consuming", "borrowing",
    ]

    private static let cLikeKeywords: Set<String> = [
        "async", "await", "bool", "break", "case", "catch", "char", "class", "const",
        "continue", "default", "defer", "delete", "do", "double", "else", "enum",
        "export", "extends", "extern", "false", "final", "finally", "float", "fn",
        "for", "from", "func", "function", "go", "if", "impl", "implements", "import",
        "in", "inline", "int", "interface", "let", "long", "match", "mod", "mut",
        "namespace", "new", "nil", "null", "override", "package", "private", "protected",
        "pub", "public", "readonly", "return", "SELECT", "select", "self", "short",
        "static", "struct", "super", "switch", "template", "this", "throw", "trait",
        "true", "try", "type", "typedef", "typeof", "undefined", "unsigned", "use",
        "using", "val", "var", "virtual", "void", "where", "while", "yield",
    ]

    private static let hashKeywords: Set<String> = [
        "and", "as", "assert", "async", "await", "break", "case", "class", "continue",
        "def", "del", "do", "done", "elif", "else", "end", "esac", "except", "export",
        "false", "False", "fi", "finally", "for", "from", "function", "global", "if",
        "import", "in", "is", "lambda", "local", "module", "nil", "none", "None", "not",
        "or", "pass", "raise", "readonly", "require", "return", "set", "then", "true",
        "True", "try", "until", "while", "with", "yield",
    ]

    static func attributedString(
        for text: String,
        language: LauncherCodeLanguage,
        fontSize: CGFloat,
        increaseContrast: Bool = false
    ) -> NSAttributedString {
        switch language {
        case .plainText:
            return plainAttributed(text: text, fontSize: fontSize, monospaced: false)
        case .markdown:
            return highlightMarkdown(text: text, fontSize: fontSize, increaseContrast: increaseContrast)
        case .code(let kind):
            return highlightCode(text: text, kind: kind, fontSize: fontSize, increaseContrast: increaseContrast)
        }
    }

    private static func plainAttributed(text: String, fontSize: CGFloat, monospaced: Bool) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = monospaced ? 1.24 : 1.28
        let font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            : NSFont.systemFont(ofSize: fontSize)
        return NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
        )
    }

    private static func looksMinified(_ units: [UInt16]) -> Bool {
        if units.count > maxHighlightedUTF16Length {
            return true
        }
        var currentLine = 0
        for u in units {
            if u == 0x0A {
                currentLine = 0
            } else {
                currentLine += 1
                if currentLine > maxHighlightedLineLength {
                    return true
                }
            }
        }
        return false
    }

    private static func highlightMarkdown(
        text: String,
        fontSize: CGFloat,
        increaseContrast: Bool
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = 1.3
        let baseFont = NSFont.systemFont(ofSize: fontSize)
        let codeFont = NSFont.monospacedSystemFont(ofSize: max(10, fontSize - 0.5), weight: .regular)
        let headingFont = NSFont.systemFont(ofSize: fontSize + 1.5, weight: .semibold)
        let subheadingFont = NSFont.systemFont(ofSize: fontSize + 0.5, weight: .semibold)
        let mutedColor: NSColor = increaseContrast ? .labelColor : .secondaryLabelColor
        let accentColor: NSColor = .controlAccentColor

        let result = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: baseFont,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
        )

        let units = Array(text.utf16)
        guard !looksMinified(units) else { return result }

        let nsText = text as NSString
        var inCodeFence = false
        var lineStart = 0

        result.beginEditing()
        defer { result.endEditing() }

        while lineStart < nsText.length {
            let lineRange = nsText.lineRange(for: NSRange(location: lineStart, length: 0))
            let line = nsText.substring(with: lineRange)
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                inCodeFence.toggle()
                result.addAttributes([.font: codeFont, .foregroundColor: mutedColor], range: lineRange)
            } else if inCodeFence {
                result.addAttributes([.font: codeFont, .foregroundColor: NSColor.systemTeal], range: lineRange)
            } else if trimmed.hasPrefix("# ") {
                result.addAttributes([.font: headingFont, .foregroundColor: NSColor.labelColor], range: lineRange)
            } else if trimmed.hasPrefix("## ") || trimmed.hasPrefix("### ") {
                result.addAttributes([.font: subheadingFont, .foregroundColor: NSColor.labelColor], range: lineRange)
            } else if trimmed.hasPrefix("> ") {
                result.addAttribute(.foregroundColor, value: mutedColor, range: lineRange)
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                if let markerOffset = line.firstIndex(where: { $0 == "-" || $0 == "*" }) {
                    let utf16Offset = line.utf16.distance(from: line.startIndex, to: markerOffset)
                    result.addAttribute(.foregroundColor, value: accentColor, range: NSRange(location: lineRange.location + utf16Offset, length: 1))
                }
            }

            if !inCodeFence && !trimmed.hasPrefix("```") {
                tintInlineCodeSpans(in: result, units: units, lineRange: lineRange, codeFont: codeFont)
            }

            lineStart = NSMaxRange(lineRange)
        }

        return result
    }

    private static func tintInlineCodeSpans(
        in result: NSMutableAttributedString,
        units: [UInt16],
        lineRange: NSRange,
        codeFont: NSFont
    ) {
        let end = NSMaxRange(lineRange)
        var i = lineRange.location
        while i < end {
            if units[i] == 0x60 { // '`'
                var j = i + 1
                while j < end && units[j] != 0x60 { j += 1 }
                if j < end {
                    let span = NSRange(location: i, length: j - i + 1)
                    result.addAttributes([.font: codeFont, .foregroundColor: NSColor.systemTeal], range: span)
                    i = j + 1
                    continue
                }
            }
            i += 1
        }
    }

    private static func highlightCode(
        text: String,
        kind: LauncherCodeLanguage.SyntaxKind,
        fontSize: CGFloat,
        increaseContrast: Bool
    ) -> NSAttributedString {
        let units = Array(text.utf16)
        if looksMinified(units) {
            return plainAttributed(text: text, fontSize: fontSize, monospaced: true)
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = 1.24
        let baseFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let keywordFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)

        let keywordColor: NSColor = .systemPink
        let stringColor: NSColor = .systemOrange
        let commentColor: NSColor = increaseContrast ? .secondaryLabelColor : .tertiaryLabelColor
        let numberColor: NSColor = .systemPurple
        let typeOrTagColor: NSColor = .systemTeal

        let result = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: baseFont,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
        )

        let nsText = text as NSString
        let length = units.count
        let keywords: Set<String> = switch kind {
        case .swift: swiftKeywords
        case .cLike: cLikeKeywords
        case .hashScript: hashKeywords
        case .json: ["true", "false", "null"]
        case .markup: []
        }

        result.beginEditing()
        defer { result.endEditing() }

        var i = 0
        while i < length {
            let ch = units[i]

            // Block comments /* ... */ (swift, cLike)
            if (kind == .swift || kind == .cLike),
               ch == 0x2F, i + 1 < length, units[i + 1] == 0x2A {
                let start = i
                i += 2
                while i + 1 < length && !(units[i] == 0x2A && units[i + 1] == 0x2F) {
                    i += 1
                }
                i = min(length, i + 2)
                result.addAttribute(.foregroundColor, value: commentColor, range: NSRange(location: start, length: i - start))
                continue
            }

            // Line comments: // (swift, cLike) or # (hashScript)
            if ((kind == .swift || kind == .cLike) && ch == 0x2F && i + 1 < length && units[i + 1] == 0x2F)
                || (kind == .hashScript && ch == 0x23) {
                let start = i
                while i < length && units[i] != 0x0A { i += 1 }
                result.addAttribute(.foregroundColor, value: commentColor, range: NSRange(location: start, length: i - start))
                continue
            }

            // HTML/XML comments <!-- ... -->
            if kind == .markup && ch == 0x3C && i + 3 < length
                && units[i + 1] == 0x21
                && units[i + 2] == 0x2D
                && units[i + 3] == 0x2D {
                let start = i
                i += 4
                while i + 2 < length && !(units[i] == 0x2D && units[i + 1] == 0x2D && units[i + 2] == 0x3E) {
                    i += 1
                }
                i = min(length, i + 3)
                result.addAttribute(.foregroundColor, value: commentColor, range: NSRange(location: start, length: i - start))
                continue
            }

            // String literals: "...", '...' (skip apostrophes inside JSON/markup)
            if ch == 0x22 || (ch == 0x27 && kind != .json && kind != .markup) {
                let quote = ch
                let start = i
                i += 1
                while i < length {
                    let cur = units[i]
                    if cur == 0x5C { // backslash escape
                        i = min(length, i + 2)
                        continue
                    }
                    if cur == quote {
                        i += 1
                        break
                    }
                    if cur == 0x0A { break }
                    i += 1
                }
                let range = NSRange(location: start, length: i - start)
                if kind == .json {
                    var look = i
                    while look < length && (units[look] == 0x20 || units[look] == 0x09) { look += 1 }
                    let color = (look < length && units[look] == 0x3A) ? typeOrTagColor : stringColor
                    result.addAttribute(.foregroundColor, value: color, range: range)
                } else {
                    result.addAttribute(.foregroundColor, value: stringColor, range: range)
                }
                continue
            }

            // Markup tags: <tagName or </tagName
            if kind == .markup && ch == 0x3C {
                let start = i
                i += 1
                if i < length && (units[i] == 0x2F || units[i] == 0x3F || units[i] == 0x21) {
                    i += 1
                }
                let nameStart = i
                while i < length && isIdentifierPart(units[i], allowDash: true) { i += 1 }
                if i > nameStart {
                    result.addAttribute(.foregroundColor, value: typeOrTagColor, range: NSRange(location: start, length: i - start))
                }
                continue
            }

            // Attributes / directives: @MainActor, #if, #Preview
            if (kind == .swift || kind == .cLike) && (ch == 0x40 || ch == 0x23) {
                let start = i
                i += 1
                while i < length && isIdentifierPart(units[i]) { i += 1 }
                if i > start + 1 {
                    result.addAttribute(.foregroundColor, value: keywordColor, range: NSRange(location: start, length: i - start))
                }
                continue
            }

            // Numbers
            if ch >= 0x30 && ch <= 0x39 {
                let start = i
                i += 1
                while i < length {
                    let cur = units[i]
                    if (cur >= 0x30 && cur <= 0x39) || cur == 0x2E || cur == 0x5F
                        || cur == 0x78 || cur == 0x58
                        || (cur >= 0x61 && cur <= 0x66) || (cur >= 0x41 && cur <= 0x46) {
                        i += 1
                    } else {
                        break
                    }
                }
                result.addAttribute(.foregroundColor, value: numberColor, range: NSRange(location: start, length: i - start))
                continue
            }

            // Identifiers & keywords
            if isIdentifierStart(ch) {
                let start = i
                i += 1
                while i < length && isIdentifierPart(units[i]) { i += 1 }
                let range = NSRange(location: start, length: i - start)
                let word = nsText.substring(with: range)
                if keywords.contains(word) {
                    result.addAttributes([.foregroundColor: keywordColor, .font: keywordFont], range: range)
                } else if (kind == .swift || kind == .cLike), ch >= 0x41 && ch <= 0x5A, range.length > 1 {
                    result.addAttribute(.foregroundColor, value: typeOrTagColor, range: range)
                }
                continue
            }

            i += 1
        }

        return result
    }

    private static func isIdentifierStart(_ ch: UInt16) -> Bool {
        (ch >= 0x41 && ch <= 0x5A) || (ch >= 0x61 && ch <= 0x7A) || ch == 0x5F
    }

    private static func isIdentifierPart(_ ch: UInt16, allowDash: Bool = false) -> Bool {
        isIdentifierStart(ch) || (ch >= 0x30 && ch <= 0x39) || (allowDash && (ch == 0x2D || ch == 0x3A))
    }
}
