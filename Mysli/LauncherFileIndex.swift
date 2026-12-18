import CoreServices
import Darwin
import Foundation
import os

// MARK: - Public Types & Protocols

struct LauncherFileMetadata: Equatable, Sendable, Hashable {
    let url: URL, name: String, parentPath: String, isDirectory: Bool, isDataless: Bool, size: UInt64, modifiedAt: Date?
    var path: String { url.path }
    var fileExtension: String { url.pathExtension }
}

struct LauncherFileMatch: Equatable, Sendable {
    let file: LauncherFileMetadata, score: Int, matchedUTF16Ranges: [NSRange]
}

enum LauncherFileIndexState: Equatable, Sendable {
    case idle, indexing, ready(entryCount: Int)
}

struct LauncherFileEvent: Equatable, Sendable {
    let path: String, flags: FSEventStreamEventFlags
}

protocol LauncherFileWatching: AnyObject, Sendable {
    func start(roots: [URL], onEvents: @escaping @Sendable ([LauncherFileEvent]) -> Void) -> Bool
    func stop()
}

protocol LauncherFileIndexing: AnyObject, Sendable {
    func start()
    func stop()
    func updateExcludedFolder(_ url: URL)
    func resyncProtectedFolders()
    func search(query: LauncherFileSearchQuery, limit: Int) async -> [LauncherFileMatch]
    func recentFiles(frecencyPaths: [String], limit: Int) async -> [LauncherFileMetadata]
    func state() async -> LauncherFileIndexState
}

extension LauncherFileIndexing {
    func resyncProtectedFolders() {}
}

// MARK: - System FSEvents Watcher

final class SystemFSEventsWatcher: LauncherFileWatching {
    private final class CallbackBox: Sendable {
        let onEvents: @Sendable ([LauncherFileEvent]) -> Void
        init(_ onEvents: @escaping @Sendable ([LauncherFileEvent]) -> Void) { self.onEvents = onEvents }
    }
    // FSEventStreamRef is an opaque C pointer guarded exclusively by streamLock.
    private struct StreamBox: @unchecked Sendable { var ref: FSEventStreamRef? }

    private let queue = DispatchQueue(label: "io.github.christianvilen.mysli.launcher.fsevents", qos: .utility)
    private let streamLock = OSAllocatedUnfairLock<StreamBox>(initialState: StreamBox())

    deinit { stop() }

    func start(roots: [URL], onEvents: @escaping @Sendable ([LauncherFileEvent]) -> Void) -> Bool {
        let paths = roots.map { $0.standardizedFileURL.path }
        return streamLock.withLock { state in
            if let prev = state.ref {
                state.ref = nil
                Self.teardown(prev)
            }
            guard !paths.isEmpty else { return false }
            let box = CallbackBox(onEvents)
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
                retain: { $0.map { _ = Unmanaged<CallbackBox>.fromOpaque($0).retain(); return $0 } },
                release: { $0.map { Unmanaged<CallbackBox>.fromOpaque($0).release() } },
                copyDescription: nil
            )
            let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
            let created: FSEventStreamRef? = withExtendedLifetime(box) {
                FSEventStreamCreate(kCFAllocatorDefault, Self.callback, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags)
            }
            guard let stream = created else { Log.launcher.error("Could not create FSEvents stream"); return false }
            FSEventStreamSetDispatchQueue(stream, queue)
            guard FSEventStreamStart(stream) else {
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                Log.launcher.error("Could not start FSEvents stream")
                return false
            }
            state.ref = stream
            return true
        }
    }

    func stop() {
        streamLock.withLock { state in
            if let stream = state.ref {
                state.ref = nil
                Self.teardown(stream)
            }
        }
    }
    private static func teardown(_ stream: FSEventStreamRef) { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) }

    private static let callback: FSEventStreamCallback = { _, info, count, pathsPtr, flagsPtr, _ in
        guard let info, count > 0, let paths = Unmanaged<CFArray>.fromOpaque(pathsPtr).takeUnretainedValue() as? [String], paths.count >= count else { return }
        let box = Unmanaged<CallbackBox>.fromOpaque(info).takeUnretainedValue()
        box.onEvents((0..<count).map { LauncherFileEvent(path: paths[$0], flags: flagsPtr[$0]) })
    }
}

// MARK: - Path Rules & Exclusions

struct LauncherFileExclusionRules: Equatable, Sendable {
    static let maxDepth = 16
    static let excludedDirectoryNames: Set<String> = [
        "Library", ".Trash", ".git", "node_modules", ".build", "DerivedData", ".cache", ".npm", ".cargo",
        ".rustup", ".venv", "venv", "__pycache__", "Pods", ".gradle", ".swiftpm", ".next", ".nuxt", "dist",
        ".pnpm-store", ".local", ".orbstack", ".docker", ".colima", ".pyenv", ".rbenv", ".nvm", ".bun",
        ".cocoapods", ".m2", ".Spotlight-V100", ".fseventsd",
    ]
    static let protectedHomeFolderNames = ["Desktop", "Documents", "Downloads"]
    static let packageExtensions: Set<String> = [
        "app", "xcodeproj", "xcworkspace", "bundle", "framework", "kext", "plugin",
        "appex", "pkg", "mpkg", "rtfd", "pages", "numbers", "key", "playground",
        "doccarchive", "xcassets", "lproj", "photoslibrary", "tvlibrary", "musiclibrary",
        "scnassets", "scnp", "band", "logicx", "fcpbundle", "vmwarevm", "utm",
    ]

    let excludedPaths: Set<String>
    private let foldedExcludedPaths: Set<String>

    init(excludedFolder: URL, additionalExcludedPaths: [String] = []) {
        let raw = Self.normalize(excludedFolder.standardizedFileURL.path)
        let resolved = Self.normalize(Self.resolveRealPath(raw))
        var paths: Set<String> = [raw, resolved]
        for extra in additionalExcludedPaths {
            let normalized = Self.normalize(extra)
            if !normalized.isEmpty {
                paths.insert(normalized)
            }
        }
        self.excludedPaths = paths
        self.foldedExcludedPaths = Set(paths.map { Self.foldForComparison($0) })
    }

    static func normalize(_ path: String) -> String {
        var s = path.precomposedStringWithCanonicalMapping
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    static func foldForComparison(_ path: String) -> String {
        normalize(path).lowercased()
    }

    /// Resolves symlinks via POSIX `realpath(3)` (including `/var` -> `/private/var`),
    /// walking up to the deepest existing ancestor when the leaf does not exist yet.
    static func resolveRealPath(_ rawPath: String) -> String {
        let normalized = normalize(rawPath)
        if let resolved = realpathString(normalized) {
            return resolved
        }
        var probe = normalized
        var tail: [String] = []
        while probe != "/" && !probe.isEmpty {
            let parent = (probe as NSString).deletingLastPathComponent
            let leaf = (probe as NSString).lastPathComponent
            if !leaf.isEmpty && leaf != "/" { tail.append(leaf) }
            if parent == probe { break }
            probe = parent
            if let resolvedParent = realpathString(probe) {
                var result = resolvedParent
                for component in tail.reversed() {
                    if !result.hasSuffix("/") { result.append("/") }
                    result.append(component)
                }
                return normalize(result)
            }
        }
        return normalized
    }

    private static func realpathString(_ path: String) -> String? {
        guard let cStr = realpath(path, nil) else { return nil }
        defer { free(cStr) }
        return normalize(String(cString: cStr))
    }

    static func hasPrefix(_ path: String, prefix: String) -> Bool {
        let normPath = normalize(path)
        let normPrefix = normalize(prefix)
        if normPath == normPrefix { return true }
        if normPrefix == "/" { return normPath.hasPrefix("/") }
        return normPath.hasPrefix(normPrefix + "/")
    }

    func isExcluded(_ path: String) -> Bool {
        let folded = Self.foldForComparison(path)
        return foldedExcludedPaths.contains { prefix in
            folded == prefix || (prefix == "/" ? folded.hasPrefix("/") : folded.hasPrefix(prefix + "/"))
        }
    }

    func isSymlinkExcluded(at symlinkPath: String) -> Bool {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let len = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            guard let base = ptr.baseAddress else { return -1 }
            return Darwin.readlink(symlinkPath, base, ptr.count)
        }
        if len > 0 {
            let rawTarget = String(decoding: buf.prefix(len).lazy.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let parent = (symlinkPath as NSString).deletingLastPathComponent
            let joined = rawTarget.hasPrefix("/") ? rawTarget : (parent == "/" ? "/\(rawTarget)" : "\(parent)/\(rawTarget)")
            let standardized = URL(fileURLWithPath: joined).standardizedFileURL.path
            if isExcluded(standardized) || isExcluded(Self.resolveRealPath(standardized)) {
                return true
            }
        }
        let resolved = Self.resolveRealPath(symlinkPath)
        return resolved != Self.normalize(symlinkPath) && isExcluded(resolved)
    }

    static func isExcludedDir(_ name: String) -> Bool { name.utf8.first == 0x2E || excludedDirectoryNames.contains(name) }

    static func isPackage(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: ".") else { return false }
        let ext = name.index(after: dot)
        return ext < name.endIndex && packageExtensions.contains(name[ext...].lowercased())
    }
}

struct LauncherFileRoot: Equatable, Sendable {
    let canonicalPath: String, resolvedPath: String

    init(_ url: URL) {
        canonicalPath = LauncherFileExclusionRules.normalize(url.standardizedFileURL.path)
        resolvedPath = LauncherFileExclusionRules.resolveRealPath(canonicalPath)
    }

    func remap(_ rawPath: String) -> String? {
        let norm = LauncherFileExclusionRules.normalize(rawPath)
        if LauncherFileExclusionRules.hasPrefix(norm, prefix: canonicalPath) { return norm }
        guard resolvedPath != canonicalPath, LauncherFileExclusionRules.hasPrefix(norm, prefix: resolvedPath) else { return nil }
        if norm == resolvedPath { return canonicalPath }
        let suffix = norm.dropFirst(resolvedPath.count)
        return canonicalPath == "/" ? String(suffix) : canonicalPath + suffix
    }
}

// MARK: - Compact In-Memory Tree

struct LauncherFileTree: Sendable {
    enum NodeFlags {
        static let isDirectory: UInt8 = 1 << 0, isDataless: UInt8 = 1 << 1, isDeleted: UInt8 = 1 << 2
        static let hasModTime: UInt8 = 1 << 3, isPackage: UInt8 = 1 << 4, isSymlink: UInt8 = 1 << 5
    }

    struct TreeNode: Sendable {
        var parentIndex: Int32, rawOffset: UInt32, rawLen: UInt16
        var foldedOffset: UInt32, foldedLen: UInt16, bitmask: UInt64
        var flags: UInt8, modTime: Int64, size: UInt64

        @inline(__always) var isRoot: Bool { parentIndex < 0 }
        @inline(__always) var isDirectory: Bool { (flags & NodeFlags.isDirectory) != 0 }
        @inline(__always) var isDataless: Bool { (flags & NodeFlags.isDataless) != 0 }
        @inline(__always) var isDeleted: Bool { (flags & NodeFlags.isDeleted) != 0 }
        @inline(__always) var hasModTime: Bool { (flags & NodeFlags.hasModTime) != 0 }
        @inline(__always) var isPackage: Bool { (flags & NodeFlags.isPackage) != 0 }
        @inline(__always) var isSymlink: Bool { (flags & NodeFlags.isSymlink) != 0 }
    }

    var nodes: [TreeNode] = [], rawArena: [UInt8] = [], foldedArena: [UInt8] = []
    var rootIndices: [Int32] = [], dirPathToIndex: [String: Int32] = [:], dirChildren: [Int32: [Int32]] = [:]
    var liveCount = 0, tombstoneCount = 0

    var needsCompaction: Bool { nodes.count > 2000 && tombstoneCount * 4 > nodes.count }

    @discardableResult
    mutating func addRoot(path: String) -> Int32? {
        let bytes = Array(path.utf8.prefix(Int(UInt16.max)))
        guard nodes.count < Int(Int32.max), rawArena.count <= Int(UInt32.max) - bytes.count else { return nil }
        let index = Int32(nodes.count), rawOffset = UInt32(rawArena.count)
        rawArena.append(contentsOf: bytes)
        nodes.append(TreeNode(parentIndex: -1, rawOffset: rawOffset, rawLen: UInt16(bytes.count), foldedOffset: 0, foldedLen: 0, bitmask: 0, flags: NodeFlags.isDirectory, modTime: 0, size: 0))
        rootIndices.append(index); dirPathToIndex[path] = index; dirChildren[index] = []
        return index
    }

    @discardableResult
    mutating func appendNode(parentIndex: Int32, rawName: UnsafeRawBufferPointer, flags: UInt8, modTime: Int64, size: UInt64, directoryPath: String? = nil) -> Int32? {
        guard nodes.count < Int(Int32.max),
              !rawName.isEmpty,
              rawName.count <= Int(UInt16.max),
              rawArena.count <= Int(UInt32.max) - rawName.count else { return nil }
        var mask: UInt64 = 0
        let foldedOffset: UInt32
        let foldedCount: Int
        if rawName.allSatisfy({ $0 < 0x80 }) {
            guard foldedArena.count <= Int(UInt32.max) - rawName.count else { return nil }
            foldedOffset = UInt32(foldedArena.count)
            foldedArena.reserveCapacity(foldedArena.count + rawName.count)
            for b in rawName { let f = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b; foldedArena.append(f); mask |= LauncherTextFolding.bit(for: f) }
            foldedCount = rawName.count
        } else {
            let foldedBytes = Array(LauncherTextFolding.foldedString(String(decoding: rawName, as: UTF8.self)).utf8.prefix(Int(UInt16.max)))
            guard foldedArena.count <= Int(UInt32.max) - foldedBytes.count else { return nil }
            foldedOffset = UInt32(foldedArena.count)
            foldedArena.append(contentsOf: foldedBytes)
            for b in foldedBytes { mask |= LauncherTextFolding.bit(for: b) }
            foldedCount = foldedBytes.count
        }
        let index = Int32(nodes.count), rawOffset = UInt32(rawArena.count)
        rawArena.append(contentsOf: rawName)
        nodes.append(TreeNode(parentIndex: parentIndex, rawOffset: rawOffset, rawLen: UInt16(rawName.count), foldedOffset: foldedOffset, foldedLen: UInt16(foldedCount), bitmask: mask, flags: flags, modTime: modTime, size: size))
        dirChildren[parentIndex, default: []].append(index)
        if let directoryPath, (flags & NodeFlags.isDirectory) != 0, (flags & NodeFlags.isPackage) == 0 {
            dirPathToIndex[directoryPath] = index; dirChildren[index] = []
        }
        liveCount += 1
        return index
    }

    mutating func tombstoneSubtree(at index: Int32) {
        guard Int(index) < nodes.count else { return }
        var stack: [Int32] = [index]
        while let cur = stack.popLast() {
            let idx = Int(cur)
            guard !nodes[idx].isDeleted else { continue }
            if !nodes[idx].isRoot { nodes[idx].flags |= NodeFlags.isDeleted; liveCount = max(0, liveCount - 1); tombstoneCount += 1 }
            if nodes[idx].isDirectory {
                if !nodes[idx].isRoot && !nodes[idx].isPackage { dirPathToIndex.removeValue(forKey: path(of: cur, includeRoot: true)) }
                if let children = dirChildren[cur] {
                    stack.append(contentsOf: children)
                    if nodes[idx].isRoot { dirChildren[cur] = [] } else { dirChildren.removeValue(forKey: cur) }
                }
            }
        }
    }

    mutating func pruneExcluded(_ rules: LauncherFileExclusionRules) {
        for idx in nodes.indices where !nodes[idx].isRoot && !nodes[idx].isDeleted {
            let fullPath = path(of: Int32(idx), includeRoot: true)
            if rules.isExcluded(fullPath) || (nodes[idx].isSymlink && rules.isSymlinkExcluded(at: fullPath)) {
                tombstoneSubtree(at: Int32(idx))
            }
        }
    }

    /// Replaces the children of an existing live directory with a freshly crawled subtree rooted at `dirPath`.
    /// Returns false if `dirPath` is no longer a live directory in this tree.
    @discardableResult
    mutating func replaceChildren(ofDirectoryAt dirPath: String, with subtree: LauncherFileTree) -> Bool {
        let normalized = LauncherFileExclusionRules.normalize(dirPath)
        guard let targetDirIdx = dirPathToIndex[normalized],
              Int(targetDirIdx) < nodes.count,
              !nodes[Int(targetDirIdx)].isDeleted,
              !subtree.nodes.isEmpty else { return false }

        for child in dirChildren[targetDirIdx] ?? [] {
            tombstoneSubtree(at: child)
        }
        dirChildren[targetDirIdx] = []

        var indexMap = [Int32](repeating: -1, count: subtree.nodes.count)
        indexMap[0] = targetDirIdx
        for i in 1..<subtree.nodes.count {
            let node = subtree.nodes[i]
            guard !node.isDeleted, node.parentIndex >= 0, Int(node.parentIndex) < indexMap.count else { continue }
            let mappedParent = indexMap[Int(node.parentIndex)]
            guard mappedParent >= 0 else { continue }
            let start = Int(node.rawOffset), end = start + Int(node.rawLen)
            guard end <= subtree.rawArena.count else { continue }
            let childDirPath: String? = subtree.dirChildren[Int32(i)] != nil
                ? LauncherFileExclusionRules.normalize(subtree.path(of: Int32(i), includeRoot: true))
                : nil
            let inserted: Int32? = subtree.rawArena.withUnsafeBytes { rawBytes in
                guard let base = rawBytes.baseAddress else { return nil }
                let slice = UnsafeRawBufferPointer(start: base.advanced(by: start), count: Int(node.rawLen))
                return appendNode(parentIndex: mappedParent, rawName: slice, flags: node.flags,
                                  modTime: node.modTime, size: node.size, directoryPath: childDirPath)
            }
            if let inserted {
                indexMap[i] = inserted
            }
        }
        return true
    }

    func depth(of index: Int32) -> Int {
        var d = 0, cur = index
        while cur >= 0, Int(cur) < nodes.count, nodes[Int(cur)].parentIndex >= 0 { d += 1; cur = nodes[Int(cur)].parentIndex }
        return d
    }

    func rawName(of index: Int32) -> String {
        let n = nodes[Int(index)]
        return String(decoding: rawArena[Int(n.rawOffset)..<Int(n.rawOffset) + Int(n.rawLen)], as: UTF8.self)
    }

    func path(of index: Int32, includeRoot: Bool) -> String {
        var chain: [Int32] = [], cur = index
        while cur >= 0, Int(cur) < nodes.count, includeRoot || !nodes[Int(cur)].isRoot { chain.append(cur); cur = nodes[Int(cur)].parentIndex }
        guard let first = chain.last else { return "" }
        var result = rawName(of: first)
        for i in stride(from: chain.count - 2, through: 0, by: -1) {
            if !result.hasSuffix("/") { result.append("/") }
            result.append(rawName(of: chain[i]))
        }
        return result
    }

    func lookupNode(atCanonicalPath path: String) -> Int32? {
        let normalized = LauncherFileExclusionRules.normalize(path)
        if let dirIdx = dirPathToIndex[normalized], !nodes[Int(dirIdx)].isRoot, !nodes[Int(dirIdx)].isDeleted { return dirIdx }
        guard let slash = normalized.lastIndex(of: "/") else { return nil }
        let parentPath = slash == normalized.startIndex ? "/" : String(normalized[..<slash])
        let leafString = String(normalized[normalized.index(after: slash)...])
        let leaf = Array(leafString.utf8)
        guard !leaf.isEmpty, let pIdx = dirPathToIndex[parentPath], let children = dirChildren[pIdx] else { return nil }
        let leafIsASCII = leaf.allSatisfy { $0 < 0x80 }
        return children.first { idx in
            let n = nodes[Int(idx)]
            guard !n.isDeleted else { return false }
            if Int(n.rawLen) == leaf.count && leaf.indices.allSatisfy({ rawArena[Int(n.rawOffset) + $0] == leaf[$0] }) {
                return true
            }
            if !leafIsASCII || rawArena[Int(n.rawOffset)..<Int(n.rawOffset) + Int(n.rawLen)].contains(where: { $0 >= 0x80 }) {
                return rawName(of: idx).precomposedStringWithCanonicalMapping == leafString
            }
            return false
        }
    }

    func metadata(for index: Int32, homePaths: [String]) -> LauncherFileMetadata {
        let n = nodes[Int(index)], parentFull = n.parentIndex >= 0 ? LauncherFileExclusionRules.normalize(path(of: n.parentIndex, includeRoot: true)) : ""
        let parentDisplay = homePaths.first { !$0.isEmpty && LauncherFileExclusionRules.hasPrefix(parentFull, prefix: $0) }
            .map { parentFull == $0 ? "~" : "~" + parentFull.dropFirst($0.count) } ?? parentFull
        return LauncherFileMetadata(
            url: URL(fileURLWithPath: path(of: index, includeRoot: true), isDirectory: n.isDirectory),
            name: rawName(of: index), parentPath: parentDisplay, isDirectory: n.isDirectory, isDataless: n.isDataless,
            size: n.size, modifiedAt: n.hasModTime ? Date(timeIntervalSince1970: TimeInterval(n.modTime)) : nil
        )
    }

    // MARK: - Two-Stage Search & Recents

    private struct RankedNode {
        let index: Int32
        let score: Int
        let ranges: [NSRange]
        let modTime: Int64
        let rawLen: UInt16
    }

    private struct ExtensionMatcher {
        let patterns: [[UInt8]]
        let maxLen: Int

        init(_ extensions: Set<String>) {
            self.patterns = extensions.map { Array($0.utf8) }
            self.maxLen = patterns.map(\.count).max() ?? 0
        }

        @inline(__always)
        func matches(rawArena: Span<UInt8>, start: Int, len: Int) -> Bool {
            guard maxLen > 0, len >= 2 else { return false }
            let end = start + len
            let minDot = max(start + 1, end - maxLen - 1)
            var dot = end - 1
            while dot >= minDot {
                if rawArena[dot] == 0x2E { break }
                dot -= 1
            }
            guard dot >= minDot, rawArena[dot] == 0x2E else { return false }
            let extStart = dot + 1
            let extLen = end - extStart
            guard extLen > 0, extLen <= maxLen else { return false }
            for pattern in patterns where pattern.count == extLen {
                var matched = true
                for j in 0..<extLen {
                    let raw = rawArena[extStart + j]
                    let lowered = (raw >= 0x41 && raw <= 0x5A) ? (raw &+ 32) : raw
                    if lowered != pattern[j] {
                        matched = false
                        break
                    }
                }
                if matched { return true }
            }
            return false
        }
    }

    private static let structuredOverlapBonus = 30

    func search(query: LauncherFileSearchQuery, limit: Int, homePaths: [String], nowSeconds: Int64) -> [LauncherFileMatch] {
        guard limit > 0, liveCount > 0 else { return [] }
        let literal = searchLiteralRanked(query: query.raw, limit: limit, homePaths: homePaths, nowSeconds: nowSeconds)
        let ranked: [RankedNode]
        if let parsed = query.parsed {
            let structured = searchStructuredRanked(parsed: parsed, limit: limit, nowSeconds: nowSeconds)
            ranked = mergeRanked(literal: literal, structured: structured, hasKeywords: !parsed.keywords.isEmpty, limit: limit)
        } else {
            ranked = literal
        }
        return ranked.map {
            LauncherFileMatch(file: metadata(for: $0.index, homePaths: homePaths), score: $0.score, matchedUTF16Ranges: $0.ranges)
        }
    }

    private func searchLiteralRanked(query rawQuery: String, limit: Int, homePaths: [String], nowSeconds: Int64) -> [RankedNode] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0, liveCount > 0 else { return [] }
        let cap = max(limit * 6, 300), arena = foldedArena.span

        if trimmed.contains("/") || !trimmed.contains(where: \.isWhitespace) {
            let stripped = Self.stripHomePrefix(trimmed, homePaths: homePaths)
            guard !stripped.isEmpty else { return [] }
            let hasSlash = stripped.contains("/"), endsWithSlash = hasSlash && stripped.hasSuffix("/")
            let segments = (hasSlash ? stripped.split(separator: "/").map(String.init) : [stripped]).map(LauncherFuzzyQuery.init).filter { !$0.isEmpty }
            guard !segments.isEmpty else { return [] }
            let leafQuery: LauncherFuzzyQuery? = endsWithSlash ? nil : segments.last
            let parentQueries = endsWithSlash ? segments : Array(segments.dropLast()), parentMask = parentQueries.reduce(UInt64(0)) { $0 | $1.bitmask }
            let shortlist = collectTop(cap: cap) { idx, n in
                var coarse = 0
                if let leafQuery {
                    guard Int(n.foldedLen) >= leafQuery.count, (n.bitmask & leafQuery.bitmask) == leafQuery.bitmask,
                          let lc = Self.coarseScore(query: leafQuery.bytes.span, arena: arena, start: Int(n.foldedOffset), len: Int(n.foldedLen)) else { return nil }
                    coarse = lc
                }
                if parentMask != 0 {
                    guard (ancestorBitmask(of: idx) & parentMask) == parentMask else { return nil }
                    if leafQuery == nil, let lastParent = parentQueries.last {
                        guard let parentCoarse = ancestorCoarseScore(of: idx, query: lastParent, arena: arena) else { return nil }
                        coarse = parentCoarse
                    }
                }
                return coarse
            }
            return refineRanked(shortlist, limit: limit, nowSeconds: nowSeconds) { idx in
                var parentScore = 0
                if !parentQueries.isEmpty {
                    let pIdx = nodes[Int(idx)].parentIndex
                    guard pIdx >= 0, !nodes[Int(pIdx)].isRoot else { return nil }
                    let foldedParent = LauncherTextFolding.fold(path(of: pIdx, includeRoot: false))
                    for pq in parentQueries {
                        guard let s = LauncherFuzzyMatcher.scoreOnly(query: pq, candidate: foldedParent) else { return nil }
                        parentScore += s / 2
                    }
                }
                guard let leafQuery else { return (parentScore, []) }
                return LauncherFuzzyMatcher.match(query: leafQuery, candidate: LauncherTextFolding.fold(rawName(of: idx))).map { ($0.score + parentScore, $0.matchedUTF16Ranges) }
            }
        }

        let tokenized = LauncherFuzzyQuery.tokenized(trimmed)
        let tokens = tokenized.tokenQueries.isEmpty ? [tokenized.fullQuery] : tokenized.tokenQueries
        guard !tokens.isEmpty, !tokenized.fullQuery.isEmpty else { return [] }
        let shortlist = collectTop(cap: cap) { idx, n in
            var best: Int?
            for t in tokens where Int(n.foldedLen) >= t.count && (n.bitmask & t.bitmask) == t.bitmask {
                if let s = Self.coarseScore(query: t.bytes.span, arena: arena, start: Int(n.foldedOffset), len: Int(n.foldedLen)) { best = max(best ?? Int.min, s) }
            }
            return (best != nil && ((n.bitmask | ancestorBitmask(of: idx)) & tokenized.requiredMask) == tokenized.requiredMask) ? best : nil
        }
        return refineRanked(shortlist, limit: limit, nowSeconds: nowSeconds) { idx in
            let foldedRel = LauncherTextFolding.fold(path(of: idx, includeRoot: false)), foldedName = LauncherTextFolding.fold(rawName(of: idx))
            var total = 0, ranges: [NSRange] = []
            for t in tokens {
                if let nm = LauncherFuzzyMatcher.match(query: t, candidate: foldedName) { total += nm.score; ranges.append(contentsOf: nm.matchedUTF16Ranges) }
                else if let ps = LauncherFuzzyMatcher.scoreOnly(query: t, candidate: foldedRel) { total += ps / 2 }
                else { return nil }
            }
            if let full = LauncherFuzzyMatcher.match(query: tokenized.fullQuery, candidate: foldedName) { total = max(total, full.score + 20); ranges = full.matchedUTF16Ranges }
            return (total, Self.mergeRanges(ranges))
        }
    }

    private func searchStructuredRanked(
        parsed: LauncherParsedFileQuery,
        limit: Int,
        nowSeconds: Int64
    ) -> [RankedNode] {
        let cap = max(limit * 6, 300)
        let rawSpan = rawArena.span
        let foldedSpan = foldedArena.span

        let matchFolders = parsed.kind?.matchFolders ?? false
        let extensionMatcher: ExtensionMatcher? = if let exts = parsed.kind?.extensions, !exts.isEmpty {
            ExtensionMatcher(exts)
        } else {
            nil
        }
        let hasKindFilter = parsed.kind != nil
        let dateStartSec = parsed.modifiedRange.map { Int64(floor($0.start.timeIntervalSince1970)) }
        let dateEndSec = parsed.modifiedRange.map { Int64(ceil($0.end.timeIntervalSince1970)) }

        @inline(__always)
        func passesFilters(_ n: TreeNode) -> Bool {
            if let dateStartSec, let dateEndSec {
                guard n.hasModTime, n.modTime >= dateStartSec, n.modTime < dateEndSec else { return false }
            }
            if hasKindFilter {
                let folderOK = matchFolders && n.isDirectory && !n.isPackage
                // Packages (.pages, .numbers, .key, .rtfd) are directories on disk but match document extensions.
                let extOK = (!n.isDirectory || n.isPackage)
                    && (extensionMatcher?.matches(rawArena: rawSpan, start: Int(n.rawOffset), len: Int(n.rawLen)) ?? false)
                guard folderOK || extOK else { return false }
            }
            return true
        }

        if parsed.keywords.isEmpty {
            let shortlist = collectTop(cap: limit) { _, n in
                passesFilters(n) ? 0 : nil
            }
            return shortlist.map { item in
                RankedNode(index: item.0, score: 0, ranges: [], modTime: item.2, rawLen: nodes[Int(item.0)].rawLen)
            }
        }

        let tokenized = LauncherFuzzyQuery.tokenized(parsed.keywords.joined(separator: " "))
        let tokens = tokenized.tokenQueries.isEmpty ? [tokenized.fullQuery] : tokenized.tokenQueries
        guard !tokens.isEmpty, !tokenized.fullQuery.isEmpty else { return [] }

        let shortlist = collectTop(cap: cap) { idx, n in
            guard passesFilters(n) else { return nil }
            guard ((n.bitmask | ancestorBitmask(of: idx)) & tokenized.requiredMask) == tokenized.requiredMask else { return nil }
            var bestName: Int?
            for t in tokens where Int(n.foldedLen) >= t.count && (n.bitmask & t.bitmask) == t.bitmask {
                if let s = Self.coarseScore(query: t.bytes.span, arena: foldedSpan, start: Int(n.foldedOffset), len: Int(n.foldedLen)) {
                    bestName = max(bestName ?? Int.min, s)
                }
            }
            if let bestName { return bestName + 500 }
            var bestAncestor: Int?
            for t in tokens {
                if let s = ancestorCoarseScore(of: idx, query: t, arena: foldedSpan) {
                    bestAncestor = max(bestAncestor ?? Int.min, s)
                }
            }
            return bestAncestor.map { $0 / 2 }
        }

        return refineRanked(shortlist, limit: limit, nowSeconds: nowSeconds) { idx in
            let foldedName = LauncherTextFolding.fold(rawName(of: idx))
            var foldedRel: FoldedText?
            var total = 0, ranges: [NSRange] = []
            for t in tokens {
                if let nm = LauncherFuzzyMatcher.match(query: t, candidate: foldedName) {
                    total += nm.score
                    ranges.append(contentsOf: nm.matchedUTF16Ranges)
                } else {
                    let rel = foldedRel ?? LauncherTextFolding.fold(path(of: idx, includeRoot: false))
                    foldedRel = rel
                    guard let ps = LauncherFuzzyMatcher.scoreOnly(query: t, candidate: rel) else { return nil }
                    total += ps / 2
                }
            }
            if tokens.count >= 2, let full = LauncherFuzzyMatcher.match(query: tokenized.fullQuery, candidate: foldedName) {
                total = max(total, full.score + 20)
                ranges = full.matchedUTF16Ranges
            }
            return (total, Self.mergeRanges(ranges))
        }
    }

    private func mergeRanked(
        literal: [RankedNode],
        structured: [RankedNode],
        hasKeywords: Bool,
        limit: Int
    ) -> [RankedNode] {
        guard !structured.isEmpty else { return literal }
        guard !literal.isEmpty else { return structured }

        var byIndex: [Int32: (node: RankedNode, isLiteral: Bool)] = [:]
        byIndex.reserveCapacity(literal.count + structured.count)
        for item in literal {
            byIndex[item.index] = (item, true)
        }

        // Keep filter-only matches strictly below every literal match so files that matched
        // the query by name before structured parsing never get crowded out at small limits.
        let filterOnlyScore = min(0, (literal.map(\.score).min() ?? 1) - 10)
        for item in structured {
            if let existing = byIndex[item.index] {
                let mergedScore = max(existing.node.score, item.score) + Self.structuredOverlapBonus
                let mergedRanges = existing.node.ranges.isEmpty ? item.ranges : existing.node.ranges
                byIndex[item.index] = (
                    RankedNode(
                        index: item.index,
                        score: mergedScore,
                        ranges: mergedRanges,
                        modTime: item.modTime,
                        rawLen: item.rawLen
                    ),
                    true
                )
            } else {
                byIndex[item.index] = (
                    RankedNode(
                        index: item.index,
                        score: hasKeywords ? item.score : filterOnlyScore,
                        ranges: item.ranges,
                        modTime: item.modTime,
                        rawLen: item.rawLen
                    ),
                    false
                )
            }
        }

        let sorted = byIndex.values.sorted { lhs, rhs in
            if !hasKeywords && lhs.isLiteral != rhs.isLiteral { return lhs.isLiteral }
            if lhs.node.score != rhs.node.score { return lhs.node.score > rhs.node.score }
            if lhs.node.modTime != rhs.node.modTime { return lhs.node.modTime > rhs.node.modTime }
            if lhs.node.rawLen != rhs.node.rawLen { return lhs.node.rawLen < rhs.node.rawLen }
            return lhs.node.index < rhs.node.index
        }
        return Array(sorted.prefix(limit).map(\.node))
    }

    func recentFiles(frecencyPaths: [String], limit: Int, roots: [LauncherFileRoot], excluded: LauncherFileExclusionRules, homePaths: [String]) -> [LauncherFileMetadata] {
        guard limit > 0, liveCount > 0 else { return [] }
        var results: [LauncherFileMetadata] = [], seen: Set<Int32> = []
        for rawPath in frecencyPaths where results.count < limit {
            let expanded = (rawPath as NSString).expandingTildeInPath
            guard !excluded.isExcluded(expanded), let canonical = roots.lazy.compactMap({ $0.remap(expanded) }).first,
                  !excluded.isExcluded(canonical), let idx = lookupNode(atCanonicalPath: canonical), seen.insert(idx).inserted else { continue }
            results.append(metadata(for: idx, homePaths: homePaths))
        }
        guard results.count < limit else { return results }
        return results + collectTop(cap: limit - results.count) { idx, n in (!n.isDirectory && n.hasModTime && !seen.contains(idx)) ? 0 : nil }.map { metadata(for: $0.0, homePaths: homePaths) }
    }

    private func collectTop(cap: Int, score: (Int32, TreeNode) -> Int?) -> [(Int32, Int, Int64)] {
        let pruneAt = max(cap * 4, 512)
        var list: [(Int32, Int, Int64)] = []
        let order: ((Int32, Int, Int64), (Int32, Int, Int64)) -> Bool = { $0.1 != $1.1 ? $0.1 > $1.1 : ($0.2 != $1.2 ? $0.2 > $1.2 : $0.0 < $1.0) }
        for idx in nodes.indices {
            let n = nodes[idx]
            guard !n.isRoot, !n.isDeleted, let s = score(Int32(idx), n) else { continue }
            list.append((Int32(idx), s, n.hasModTime ? n.modTime : Int64.min))
            if list.count >= pruneAt { list.sort(by: order); list.removeSubrange(cap...) }
        }
        list.sort(by: order)
        if list.count > cap { list.removeSubrange(cap...) }
        return list
    }

    private func refineRanked(_ shortlist: [(Int32, Int, Int64)], limit: Int, nowSeconds: Int64, evaluate: (Int32) -> (Int, [NSRange])?) -> [RankedNode] {
        shortlist.compactMap { item -> RankedNode? in
            guard let (score, ranges) = evaluate(item.0) else { return nil }
            let n = nodes[Int(item.0)], age = n.hasModTime ? nowSeconds - n.modTime : Int64.max
            let nudge = !n.hasModTime ? 0 : (age < 0 ? 1 : (age <= 86_400 ? 3 : (age <= 604_800 ? 2 : (age <= 2_592_000 ? 1 : 0))))
            return RankedNode(index: item.0, score: score + nudge, ranges: ranges, modTime: item.2, rawLen: n.rawLen)
        }.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.modTime != $1.modTime { return $0.modTime > $1.modTime }
            if $0.rawLen != $1.rawLen { return $0.rawLen < $1.rawLen }
            return $0.index < $1.index
        }.prefix(limit).map { $0 }
    }

    private func ancestorBitmask(of index: Int32) -> UInt64 {
        var mask: UInt64 = 0, cur = nodes[Int(index)].parentIndex
        while cur >= 0, Int(cur) < nodes.count, !nodes[Int(cur)].isRoot { mask |= nodes[Int(cur)].bitmask; cur = nodes[Int(cur)].parentIndex }
        return mask
    }

    private func ancestorCoarseScore(of index: Int32, query: LauncherFuzzyQuery, arena: Span<UInt8>) -> Int? {
        var cur = nodes[Int(index)].parentIndex
        var best: Int?
        var distance = 0
        while cur >= 0, Int(cur) < nodes.count, !nodes[Int(cur)].isRoot {
            let n = nodes[Int(cur)]
            if Int(n.foldedLen) >= query.count, (n.bitmask & query.bitmask) == query.bitmask,
               let score = Self.coarseScore(query: query.bytes.span, arena: arena, start: Int(n.foldedOffset), len: Int(n.foldedLen)) {
                best = max(best ?? Int.min, score - distance * 25)
            }
            cur = n.parentIndex
            distance += 1
        }
        return best
    }

    @inline(__always)
    private static func coarseScore(query: Span<UInt8>, arena: Span<UInt8>, start: Int, len: Int) -> Int? {
        let m = query.count
        var qi = 0, ci = 0, run = 0, maxRun = 0, boundaries = 0, lastMatch = -2, isPrefix = true
        while qi < m && ci < len {
            if arena[start + ci] == query[qi] {
                if qi != ci { isPrefix = false }
                run = (ci == lastMatch + 1) ? run + 1 : 1
                if run > maxRun { maxRun = run }
                if ci == 0 { boundaries += 1 } else { let p = arena[start + ci - 1]; if p == 0x20 || p == 0x2D || p == 0x5F || p == 0x2E { boundaries += 1 } }
                lastMatch = ci; qi += 1
            }
            ci += 1
        }
        guard qi == m else { return nil }
        return maxRun * 20 + boundaries * 15 - min(len - m, 60) + (isPrefix ? (m == len ? 1000 : 500) : 0)
    }

    private static func stripHomePrefix(_ query: String, homePaths: [String]) -> String {
        let precomposed = query.precomposedStringWithCanonicalMapping
        if precomposed == "~" { return "" }
        if precomposed.hasPrefix("~/") {
            var rest = precomposed.dropFirst(2)
            while rest.hasPrefix("/") { rest = rest.dropFirst() }
            return String(rest)
        }
        let sortedHomes = homePaths.filter { !$0.isEmpty && $0 != "/" }.sorted { $0.count > $1.count }
        for home in sortedHomes {
            if let slashRange = precomposed.range(of: home + "/", options: [.anchored, .caseInsensitive]) {
                var rest = precomposed[slashRange.upperBound...]
                while rest.hasPrefix("/") { rest = rest.dropFirst() }
                return String(rest)
            }
            if let exactRange = precomposed.range(of: home, options: [.anchored, .caseInsensitive]),
               exactRange.upperBound == precomposed.endIndex {
                return ""
            }
        }
        return query
    }

    private static func mergeRanges(_ ranges: [NSRange]) -> [NSRange] {
        guard ranges.count > 1 else { return ranges }
        let sorted = ranges.sorted { $0.location != $1.location ? $0.location < $1.location : $0.length < $1.length }
        var merged = [sorted[0]]
        for r in sorted.dropFirst() {
            let lastEnd = merged[merged.count - 1].location + merged[merged.count - 1].length
            if r.location <= lastEnd { merged[merged.count - 1].length = max(lastEnd, r.location + r.length) - merged[merged.count - 1].location } else { merged.append(r) }
        }
        return merged
    }
}

// MARK: - getattrlistbulk(2) Crawler

enum LauncherFileCrawler {
    static let sfDatalessFlag: UInt32 = 0x4000_0000
    private static let bulkBufferSize = 65_536

    enum ScanResult {
        case ok
        case notAccessible
        case ioError
    }

    struct SyncDirectoryOutcome {
        var needsBackgroundRecrawl = false
        var newSubdirectories: [String] = []
    }

    @concurrent
    static func crawl(roots: [LauncherFileRoot], excluded: LauncherFileExclusionRules) async -> LauncherFileTree? {
        var tree = LauncherFileTree()
        tree.nodes.reserveCapacity(1024)
        let initial = roots.compactMap { r -> (Int32, String, Int)? in
            guard !excluded.isExcluded(r.canonicalPath), let idx = tree.addRoot(path: r.canonicalPath) else { return nil }
            return (idx, r.canonicalPath, 0)
        }
        return crawlQueue(initial, into: &tree, excluded: excluded, checkCancel: true) ? tree : nil
    }

    @concurrent
    static func crawlSubtree(at dirPath: String, baseDepth: Int, excluded: LauncherFileExclusionRules) async -> LauncherFileTree? {
        let normalized = LauncherFileExclusionRules.normalize(dirPath)
        guard baseDepth < LauncherFileExclusionRules.maxDepth, !excluded.isExcluded(normalized) else { return nil }
        var tree = LauncherFileTree()
        guard let rootIdx = tree.addRoot(path: normalized) else { return nil }
        return crawlQueue([(rootIdx, normalized, baseDepth)], into: &tree, excluded: excluded, checkCancel: true) ? tree : nil
    }

    static func syncDirectoryShallow(at dirPath: String, dirIdx: Int32, depth: Int, into tree: inout LauncherFileTree, excluded: LauncherFileExclusionRules) -> SyncDirectoryOutcome {
        guard depth < LauncherFileExclusionRules.maxDepth else { return SyncDirectoryOutcome() }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bulkBufferSize, alignment: 8)
        defer { buffer.deallocate() }
        var attrList = makeAttrList(), existingByName: [String: Int32] = [:], retained: [Int32] = [], newSubdirs: [(Int32, String, Int)] = []
        let kindMask = LauncherFileTree.NodeFlags.isDirectory | LauncherFileTree.NodeFlags.isPackage
        for childIdx in tree.dirChildren[dirIdx] ?? [] where !tree.nodes[Int(childIdx)].isDeleted { existingByName[tree.rawName(of: childIdx)] = childIdx }

        let scanResult = scanDirectory(dirPath, followSymlink: depth == 0, excluded: excluded, attrList: &attrList, buffer: buffer) { nameBuf, name, flags, modTime, size in
            if let existingIdx = existingByName.removeValue(forKey: name) {
                if (tree.nodes[Int(existingIdx)].flags & kindMask) == (flags & kindMask) {
                    tree.nodes[Int(existingIdx)].flags = flags; tree.nodes[Int(existingIdx)].modTime = modTime; tree.nodes[Int(existingIdx)].size = size
                    retained.append(existingIdx); return
                }
                tree.tombstoneSubtree(at: existingIdx)
            }
            if let inserted = insertEntry(dirIdx, dirPath, depth, nameBuf, name, flags, modTime, size, into: &tree, queue: &newSubdirs) { retained.append(inserted) }
        }
        switch scanResult {
        case .ioError:
            return SyncDirectoryOutcome(needsBackgroundRecrawl: true)
        case .notAccessible:
            if tree.nodes[Int(dirIdx)].isRoot {
                for child in tree.dirChildren[dirIdx] ?? [] { tree.tombstoneSubtree(at: child) }
                tree.dirChildren[dirIdx] = []
            } else {
                tree.tombstoneSubtree(at: dirIdx)
            }
            return SyncDirectoryOutcome()
        case .ok:
            for missingIdx in existingByName.values { tree.tombstoneSubtree(at: missingIdx) }
            tree.dirChildren[dirIdx] = retained
            // Offload recursive indexing of newly appeared subdirectories to a targeted subtree crawl
            // so the actor never blocks queries or re-crawls the whole home directory.
            return SyncDirectoryOutcome(newSubdirectories: newSubdirs.map(\.1))
        }
    }

    private static func insertEntry(_ parentIdx: Int32, _ dirPath: String, _ depth: Int, _ nameBuf: UnsafeRawBufferPointer, _ name: String, _ flags: UInt8, _ modTime: Int64, _ size: UInt64, into tree: inout LauncherFileTree, queue: inout [(Int32, String, Int)]) -> Int32? {
        let isDir = (flags & LauncherFileTree.NodeFlags.isDirectory) != 0, isPkg = (flags & LauncherFileTree.NodeFlags.isPackage) != 0
        let childPath = LauncherFileExclusionRules.normalize(dirPath == "/" ? "/\(name)" : "\(dirPath)/\(name)")
        let canRecurse = isDir && !isPkg && depth + 1 < LauncherFileExclusionRules.maxDepth
        guard let idx = tree.appendNode(parentIndex: parentIdx, rawName: nameBuf, flags: flags, modTime: modTime, size: size, directoryPath: canRecurse ? childPath : nil) else { return nil }
        if canRecurse { queue.append((idx, childPath, depth + 1)) }
        return idx
    }

    private static func crawlQueue(_ initial: [(Int32, String, Int)], into tree: inout LauncherFileTree, excluded: LauncherFileExclusionRules, checkCancel: Bool) -> Bool {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bulkBufferSize, alignment: 8)
        defer { buffer.deallocate() }
        var attrList = makeAttrList(), queue = initial, cursor = 0
        while cursor < queue.count {
            if checkCancel, cursor & 0x7F == 0, Task.isCancelled { return false }
            let (parentIdx, dirPath, depth) = queue[cursor]; cursor += 1
            _ = scanDirectory(dirPath, followSymlink: depth == 0, excluded: excluded, attrList: &attrList, buffer: buffer) { nameBuf, name, flags, modTime, size in
                _ = insertEntry(parentIdx, dirPath, depth, nameBuf, name, flags, modTime, size, into: &tree, queue: &queue)
            }
        }
        return true
    }

    private static func makeAttrList() -> attrlist {
        attrlist(
            bitmapcount: UInt16(ATTR_BIT_MAP_COUNT),
            reserved: 0,
            commonattr: attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_FLAGS),
            volattr: 0, dirattr: 0, fileattr: attrgroup_t(ATTR_FILE_DATALENGTH), forkattr: 0
        )
    }

    private static func scanDirectory(_ dirPath: String, followSymlink: Bool, excluded: LauncherFileExclusionRules, attrList: inout attrlist, buffer: UnsafeMutableRawPointer, onEntry: (UnsafeRawBufferPointer, String, UInt8, Int64, UInt64) -> Void) -> ScanResult {
        let openFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | (followSymlink ? 0 : O_NOFOLLOW)
        let fd = open(dirPath, openFlags)
        guard fd >= 0 else { return .notAccessible }
        defer { close(fd) }
        while true {
            let count = getattrlistbulk(fd, &attrList, buffer, bulkBufferSize, 0)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                return .ioError
            }
            var offset = 0
            for _ in 0..<count {
                guard offset + MemoryLayout<UInt32>.size <= bulkBufferSize else { break }
                // getattrlistbulk aligns entries and fields to 4 bytes, placing 8-byte timespec at offset 36, so every read must use loadUnaligned.
                let entryStart = buffer.advanced(by: offset), entryLen = Int(entryStart.loadUnaligned(as: UInt32.self))
                guard entryLen >= MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size, offset + entryLen <= bulkBufferSize else { break }
                let entryEnd = entryStart.advanced(by: entryLen)
                var ptr = entryStart.advanced(by: MemoryLayout<UInt32>.size)
                func read<T>(_ type: T.Type) -> T? {
                    guard ptr.distance(to: entryEnd) >= MemoryLayout<T>.size else { return nil }
                    defer { ptr = ptr.advanced(by: MemoryLayout<T>.size) }
                    return ptr.loadUnaligned(as: type)
                }

                // getattrlist(2) strictly returns commonattr in ascending bit order after ATTR_CMN_RETURNED_ATTRS.
                guard let returned = read(attribute_set_t.self) else { offset += entryLen; continue }
                var nameBuf: UnsafeRawBufferPointer?
                if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
                    let refPtr = ptr
                    guard let ref = read(attrreference_t.self) else { offset += entryLen; continue }
                    let rel = entryStart.distance(to: refPtr) + Int(ref.attr_dataoffset)
                    var len = Int(ref.attr_length)
                    if rel >= 0 && len >= 0 && rel <= entryLen && len <= entryLen - rel {
                        let nameStart = UnsafeRawPointer(entryStart.advanced(by: rel))
                        while len > 0 && nameStart.load(fromByteOffset: len - 1, as: UInt8.self) == 0 { len -= 1 }
                        if len > 0 { nameBuf = UnsafeRawBufferPointer(start: nameStart, count: len) }
                    }
                }
                var flags: UInt8 = 0, modTime: Int64 = 0, size: UInt64 = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 {
                    guard let objType = read(fsobj_type_t.self) else { offset += entryLen; continue }
                    if objType == fsobj_type_t(VDIR.rawValue) {
                        flags |= LauncherFileTree.NodeFlags.isDirectory
                    } else if objType == fsobj_type_t(VLNK.rawValue) {
                        flags |= LauncherFileTree.NodeFlags.isSymlink
                    }
                }
                if (returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME)) != 0 {
                    guard let ts = read(timespec.self) else { offset += entryLen; continue }
                    modTime = Int64(ts.tv_sec); flags |= LauncherFileTree.NodeFlags.hasModTime
                }
                if (returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS)) != 0 {
                    guard let rawFlags = read(UInt32.self) else { offset += entryLen; continue }
                    if (rawFlags & sfDatalessFlag) != 0 { flags |= LauncherFileTree.NodeFlags.isDataless }
                }
                if (returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH)) != 0 {
                    guard let len = read(off_t.self) else { offset += entryLen; continue }
                    size = len > 0 ? UInt64(len) : 0
                }
                offset += entryLen

                guard let nameBuf, nameBuf.first != 0x2E else { continue }
                let name = String(decoding: nameBuf, as: UTF8.self), isDir = (flags & LauncherFileTree.NodeFlags.isDirectory) != 0
                let isPkg = isDir && LauncherFileExclusionRules.isPackage(name)
                if isPkg { flags |= LauncherFileTree.NodeFlags.isPackage }
                if isDir && !isPkg && LauncherFileExclusionRules.isExcludedDir(name) { continue }
                let entryPath = dirPath == "/" ? "/\(name)" : "\(dirPath)/\(name)"
                guard !excluded.isExcluded(entryPath) else { continue }
                if (flags & LauncherFileTree.NodeFlags.isSymlink) != 0, excluded.isSymlinkExcluded(at: entryPath) { continue }
                onEntry(nameBuf, name, flags, modTime, size)
            }
        }
        return .ok
    }
}

// MARK: - Actor & Public Facade

private struct LauncherFileControlState: Sendable {
    var isRunning = false
    var generation: UInt64 = 0
    var excludedFolder: URL
    var allowsProtected: Bool
    var excluded: LauncherFileExclusionRules
    var exclusionVersion: UInt64 = 0
    var pendingEvents: [LauncherFileEvent] = []
}

actor LauncherFileIndexActor {
    private static let maxBufferedCrawlEvents = 4_096

    private let roots: [LauncherFileRoot], homePaths: [String], protectedPaths: [String]
    private let allowsProtectedFolders: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let control: OSAllocatedUnfairLock<LauncherFileControlState>
    private var tree = LauncherFileTree(), indexState: LauncherFileIndexState = .idle
    private var appliedGeneration: UInt64 = 0, appliedExclusionVersion: UInt64 = 0
    private var activeCrawlTask: Task<Void, Never>?, activeCrawlGeneration: UInt64?
    private var activeSubtreeTask: Task<Void, Never>?, activeSubtreeGeneration: UInt64?
    private var pendingSubtreePaths: Set<String> = []
    private var pendingRecrawlRequested = false
    private var bufferedCrawlEvents: [LauncherFileEvent] = []

    fileprivate init(
        roots: [LauncherFileRoot],
        homePaths: [String],
        protectedPaths: [String],
        allowsProtectedFolders: @escaping @Sendable () -> Bool,
        now: @escaping @Sendable () -> Date,
        control: OSAllocatedUnfairLock<LauncherFileControlState>
    ) {
        self.roots = roots
        self.homePaths = homePaths
        self.protectedPaths = protectedPaths
        self.allowsProtectedFolders = allowsProtectedFolders
        self.now = now
        self.control = control
    }

    func syncStateAndEvents() {
        let currentAllows = allowsProtectedFolders()
        let (isRunning, generation, excluded, exclusionVersion, events) = control.withLock { s in
            if s.allowsProtected != currentAllows {
                s.allowsProtected = currentAllows
                let updated = LauncherFileExclusionRules(
                    excludedFolder: s.excludedFolder,
                    additionalExcludedPaths: currentAllows ? [] : protectedPaths
                )
                if s.excluded != updated {
                    s.excluded = updated
                    s.exclusionVersion &+= 1
                }
            }
            let drained = s.pendingEvents; s.pendingEvents.removeAll(keepingCapacity: true)
            return (s.isRunning, s.generation, s.excluded, s.exclusionVersion, drained)
        }
        guard isRunning else {
            activeCrawlTask?.cancel(); activeCrawlTask = nil; activeCrawlGeneration = nil
            activeSubtreeTask?.cancel(); activeSubtreeTask = nil; activeSubtreeGeneration = nil
            pendingSubtreePaths.removeAll()
            pendingRecrawlRequested = false; bufferedCrawlEvents.removeAll()
            tree = LauncherFileTree(); indexState = .idle; appliedGeneration = generation; appliedExclusionVersion = exclusionVersion
            return
        }
        if appliedGeneration != generation {
            // Cancel any crawl from a prior start/stop generation immediately so a rapid
            // stop()+start() can never leave indexState deadlocked in .indexing.
            activeCrawlTask?.cancel(); activeCrawlTask = nil; activeCrawlGeneration = nil
            activeSubtreeTask?.cancel(); activeSubtreeTask = nil; activeSubtreeGeneration = nil
            pendingSubtreePaths.removeAll()
            pendingRecrawlRequested = false; bufferedCrawlEvents.removeAll()
            tree = LauncherFileTree(); indexState = .indexing
            appliedGeneration = generation; appliedExclusionVersion = exclusionVersion
            scheduleFullCrawl(generation: generation)
        }
        if appliedExclusionVersion != exclusionVersion {
            appliedExclusionVersion = exclusionVersion
            tree.pruneExcluded(excluded)
            if case .ready = indexState { indexState = .ready(entryCount: tree.liveCount) }
            // Re-crawl in background so previously excluded folders are re-indexed and tombstones compacted.
            scheduleFullCrawl(generation: generation)
        }
        if !events.isEmpty {
            if activeCrawlTask != nil {
                if bufferedCrawlEvents.count + events.count <= Self.maxBufferedCrawlEvents {
                    bufferedCrawlEvents.append(contentsOf: events)
                } else {
                    bufferedCrawlEvents.removeAll(keepingCapacity: true)
                    pendingRecrawlRequested = true
                }
            } else {
                applyEvents(events, generation: generation, excluded: excluded)
            }
        }
    }

    func search(query: LauncherFileSearchQuery, limit: Int) -> [LauncherFileMatch] { syncStateAndEvents(); return tree.search(query: query, limit: limit, homePaths: homePaths, nowSeconds: Int64(now().timeIntervalSince1970)) }
    func recentFiles(frecencyPaths: [String], limit: Int) -> [LauncherFileMetadata] { syncStateAndEvents(); return tree.recentFiles(frecencyPaths: frecencyPaths, limit: limit, roots: roots, excluded: control.withLock { $0.excluded }, homePaths: homePaths) }
    func state() -> LauncherFileIndexState { syncStateAndEvents(); return indexState }
    func waitForCurrentCrawl() async {
        syncStateAndEvents()
        while true {
            if let task = activeCrawlTask {
                await task.value
                syncStateAndEvents()
            } else if let task = activeSubtreeTask {
                await task.value
                syncStateAndEvents()
            } else {
                break
            }
        }
    }

    private func scheduleFullCrawl(generation: UInt64) {
        guard control.withLock({ $0.isRunning && $0.generation == generation }) else { return }
        activeSubtreeTask?.cancel(); activeSubtreeTask = nil; activeSubtreeGeneration = nil
        pendingSubtreePaths.removeAll()
        if activeCrawlTask != nil {
            if activeCrawlGeneration == generation {
                pendingRecrawlRequested = true
                return
            }
            activeCrawlTask?.cancel()
            activeCrawlTask = nil
            activeCrawlGeneration = nil
        }
        let rootsSnapshot = roots, (excludedSnapshot, versionSnapshot) = control.withLock { ($0.excluded, $0.exclusionVersion) }
        activeCrawlGeneration = generation
        activeCrawlTask = Task { [weak self] in
            let built = await LauncherFileCrawler.crawl(roots: rootsSnapshot, excluded: excludedSnapshot)
            await self?.finishFullCrawl(built, generation: generation, crawledExclusionVersion: versionSnapshot)
        }
    }

    private func finishFullCrawl(_ built: LauncherFileTree?, generation: UInt64, crawledExclusionVersion: UInt64) {
        if activeCrawlGeneration == generation {
            activeCrawlTask = nil
            activeCrawlGeneration = nil
        }
        let (isRunning, currentGen, latestExcluded, latestVersion) = control.withLock {
            ($0.isRunning, $0.generation, $0.excluded, $0.exclusionVersion)
        }
        guard isRunning else {
            pendingRecrawlRequested = false
            bufferedCrawlEvents.removeAll()
            return
        }
        guard currentGen == generation else {
            syncStateAndEvents()
            return
        }
        if var built {
            if latestVersion != crawledExclusionVersion {
                built.pruneExcluded(latestExcluded)
                pendingRecrawlRequested = true
            }
            appliedGeneration = generation
            appliedExclusionVersion = latestVersion
            tree = built
            indexState = .ready(entryCount: tree.liveCount)
            Log.launcher.info("File index ready with \(tree.liveCount) entries")
        }
        let replay = bufferedCrawlEvents
        bufferedCrawlEvents.removeAll(keepingCapacity: true)
        let shouldRecrawl = pendingRecrawlRequested
        pendingRecrawlRequested = false
        if shouldRecrawl {
            scheduleFullCrawl(generation: generation)
        } else {
            if !replay.isEmpty {
                applyEvents(replay, generation: generation, excluded: latestExcluded)
            }
            syncStateAndEvents()
        }
    }

    private func applyEvents(_ events: [LauncherFileEvent], generation: UInt64, excluded: LauncherFileExclusionRules) {
        let fullMask = FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagUserDropped)
        let mustScanMask = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
        let dirCreateOrRenameMask = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed)
        let isDirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)

        var dirsToResync: Set<String> = []
        var subtreesToCrawl: Set<String> = []
        var needsBackgroundRecrawl = false

        for event in events {
            if (event.flags & fullMask) != 0 {
                scheduleFullCrawl(generation: generation)
                return
            }
            guard let (root, canonical) = roots.lazy.compactMap({ r in r.remap(event.path).map { (r, $0) } }).first,
                  !excluded.isExcluded(canonical), !hasSkippedAncestor(canonical, rootPath: root.canonicalPath) else { continue }

            if (event.flags & mustScanMask) != 0 {
                if canonical == root.canonicalPath {
                    needsBackgroundRecrawl = true
                } else {
                    dirsToResync.insert(parentDir(of: canonical))
                    subtreesToCrawl.insert(canonical)
                }
                continue
            }
            if (event.flags & isDirFlag) != 0 && (event.flags & dirCreateOrRenameMask) != 0 {
                if canonical == root.canonicalPath {
                    needsBackgroundRecrawl = true
                } else {
                    subtreesToCrawl.insert(canonical)
                }
            }
            if canonical == root.canonicalPath {
                dirsToResync.insert(canonical)
            } else {
                let parent = parentDir(of: canonical)
                if !excluded.isExcluded(parent) && !hasSkippedAncestor(parent, rootPath: root.canonicalPath) {
                    dirsToResync.insert(parent)
                }
            }
        }
        guard !tree.rootIndices.isEmpty else {
            if needsBackgroundRecrawl { scheduleFullCrawl(generation: generation) }
            return
        }
        for path in dirsToResync.sorted() {
            let outcome = resyncShallow(path, excluded: excluded)
            if outcome.needsBackgroundRecrawl {
                needsBackgroundRecrawl = true
            }
            for subdir in outcome.newSubdirectories {
                subtreesToCrawl.insert(subdir)
            }
        }
        if case .ready = indexState { indexState = .ready(entryCount: tree.liveCount) }
        if needsBackgroundRecrawl || tree.needsCompaction {
            scheduleFullCrawl(generation: generation)
        } else if !subtreesToCrawl.isEmpty {
            enqueueSubtreeCrawls(subtreesToCrawl, generation: generation)
        }
    }

    private func enqueueSubtreeCrawls(_ paths: Set<String>, generation: UInt64) {
        guard control.withLock({ $0.isRunning && $0.generation == generation }) else { return }
        for path in paths {
            pendingSubtreePaths.insert(LauncherFileExclusionRules.normalize(path))
        }
        pruneRedundantPendingSubtrees()
        guard activeCrawlTask == nil, activeSubtreeTask == nil else { return }
        startNextSubtreeCrawl(generation: generation)
    }

    private func pruneRedundantPendingSubtrees() {
        guard pendingSubtreePaths.count > 1 else { return }
        let sorted = pendingSubtreePaths.sorted { $0.count < $1.count }
        var kept: [String] = []
        for candidate in sorted {
            if !kept.contains(where: { LauncherFileExclusionRules.hasPrefix(candidate, prefix: $0) }) {
                kept.append(candidate)
            }
        }
        pendingSubtreePaths = Set(kept)
    }

    private func startNextSubtreeCrawl(generation: UInt64) {
        guard activeCrawlTask == nil, activeSubtreeTask == nil,
              control.withLock({ $0.isRunning && $0.generation == generation }) else { return }
        while let nextPath = pendingSubtreePaths.sorted().first {
            pendingSubtreePaths.remove(nextPath)
            guard let dirIdx = tree.dirPathToIndex[nextPath],
                  Int(dirIdx) < tree.nodes.count,
                  !tree.nodes[Int(dirIdx)].isDeleted else { continue }
            let depth = tree.depth(of: dirIdx)
            let (excludedSnapshot, versionSnapshot) = control.withLock { ($0.excluded, $0.exclusionVersion) }
            guard !excludedSnapshot.isExcluded(nextPath) else { continue }
            activeSubtreeGeneration = generation
            activeSubtreeTask = Task { [weak self] in
                let subtree = await LauncherFileCrawler.crawlSubtree(at: nextPath, baseDepth: depth, excluded: excludedSnapshot)
                await self?.finishSubtreeCrawl(subtree, forPath: nextPath, generation: generation, crawledExclusionVersion: versionSnapshot)
            }
            return
        }
    }

    private func finishSubtreeCrawl(_ subtree: LauncherFileTree?, forPath dirPath: String, generation: UInt64, crawledExclusionVersion: UInt64) {
        if activeSubtreeGeneration == generation {
            activeSubtreeTask = nil
            activeSubtreeGeneration = nil
        }
        let (isRunning, currentGen, latestExcluded, latestVersion) = control.withLock {
            ($0.isRunning, $0.generation, $0.excluded, $0.exclusionVersion)
        }
        guard isRunning, currentGen == generation else {
            pendingSubtreePaths.removeAll()
            if isRunning { syncStateAndEvents() }
            return
        }
        if var subtree {
            if latestVersion != crawledExclusionVersion {
                subtree.pruneExcluded(latestExcluded)
            }
            tree.replaceChildren(ofDirectoryAt: dirPath, with: subtree)
            if case .ready = indexState { indexState = .ready(entryCount: tree.liveCount) }
        }
        syncStateAndEvents()
        guard activeCrawlTask == nil else { return }
        if tree.needsCompaction {
            scheduleFullCrawl(generation: generation)
        } else {
            startNextSubtreeCrawl(generation: generation)
        }
    }

    private func resyncShallow(_ dirPath: String, excluded: LauncherFileExclusionRules) -> LauncherFileCrawler.SyncDirectoryOutcome {
        var target = dirPath, targetIdx = tree.dirPathToIndex[target]
        while targetIdx == nil {
            let parent = parentDir(of: target)
            if parent == target { return LauncherFileCrawler.SyncDirectoryOutcome() }
            target = parent
            targetIdx = tree.dirPathToIndex[target]
        }
        guard let dirIdx = targetIdx, !tree.nodes[Int(dirIdx)].isDeleted else { return LauncherFileCrawler.SyncDirectoryOutcome() }
        return LauncherFileCrawler.syncDirectoryShallow(at: target, dirIdx: dirIdx, depth: tree.depth(of: dirIdx), into: &tree, excluded: excluded)
    }

    private func parentDir(of path: String) -> String {
        path.lastIndex(of: "/").map { $0 == path.startIndex ? "/" : String(path[..<$0]) } ?? path
    }

    private func hasSkippedAncestor(_ path: String, rootPath: String) -> Bool {
        let normPath = LauncherFileExclusionRules.normalize(path)
        let normRoot = LauncherFileExclusionRules.normalize(rootPath)
        guard normPath != normRoot, LauncherFileExclusionRules.hasPrefix(normPath, prefix: normRoot) else { return false }
        let startOffset = normRoot == "/" ? 1 : normRoot.count + 1
        guard startOffset < normPath.count else { return false }
        let suffix = normPath[normPath.index(normPath.startIndex, offsetBy: startOffset)...]
        let parts = suffix.split(separator: "/")
        return parts.enumerated().contains { i, part in
            let name = String(part)
            return LauncherFileExclusionRules.isExcludedDir(name)
                || (i < parts.count - 1 && LauncherFileExclusionRules.isPackage(name))
        }
    }
}

final class LauncherFileIndex: LauncherFileIndexing, Sendable {
    private let roots: [URL], watcher: any LauncherFileWatching, protectedPaths: [String]
    private let allowsProtectedFolders: @Sendable () -> Bool
    private let control: OSAllocatedUnfairLock<LauncherFileControlState>
    private let indexActor: LauncherFileIndexActor
    private let watcherLock = OSAllocatedUnfairLock(initialState: ())

    init(
        roots: [URL] = [FileManager.default.homeDirectoryForCurrentUser],
        excludedFolder: URL,
        watcher: any LauncherFileWatching = SystemFSEventsWatcher(),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        allowsProtectedFolders: @escaping @Sendable () -> Bool = { true },
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.roots = roots
        self.watcher = watcher
        self.allowsProtectedFolders = allowsProtectedFolders
        let rawHome = LauncherFileExclusionRules.normalize(homeDirectory.standardizedFileURL.path)
        let resolvedHome = LauncherFileExclusionRules.resolveRealPath(rawHome)
        let homePaths = resolvedHome == rawHome ? [rawHome] : [rawHome, resolvedHome]
        let protectedPaths = homePaths.flatMap { home in
            LauncherFileExclusionRules.protectedHomeFolderNames.map { home == "/" ? "/\($0)" : "\(home)/\($0)" }
        }
        self.protectedPaths = protectedPaths
        let allowsProtected = allowsProtectedFolders()
        let initialExcluded = LauncherFileExclusionRules(
            excludedFolder: excludedFolder,
            additionalExcludedPaths: allowsProtected ? [] : protectedPaths
        )
        let control = OSAllocatedUnfairLock(initialState: LauncherFileControlState(
            excludedFolder: excludedFolder,
            allowsProtected: allowsProtected,
            excluded: initialExcluded
        ))
        self.control = control
        self.indexActor = LauncherFileIndexActor(
            roots: roots.map(LauncherFileRoot.init),
            homePaths: homePaths,
            protectedPaths: protectedPaths,
            allowsProtectedFolders: allowsProtectedFolders,
            now: now,
            control: control
        )
    }

    func start() {
        let allowsProtected = allowsProtectedFolders()
        let protectedPaths = self.protectedPaths
        let generation: UInt64? = watcherLock.withLock { _ in
            guard let gen: UInt64 = control.withLock({ s in
                guard !s.isRunning else { return nil }
                if s.allowsProtected != allowsProtected {
                    s.allowsProtected = allowsProtected
                    s.excluded = LauncherFileExclusionRules(
                        excludedFolder: s.excludedFolder,
                        additionalExcludedPaths: allowsProtected ? [] : protectedPaths
                    )
                    s.exclusionVersion &+= 1
                }
                s.isRunning = true; s.generation &+= 1; s.pendingEvents.removeAll()
                return s.generation
            }) else { return nil }
            _ = watcher.start(roots: roots) { [control, indexActor] events in
                guard !events.isEmpty else { return }
                let shouldDrain = control.withLock { s -> Bool in
                    guard s.isRunning && s.generation == gen else { return false }
                    let wasEmpty = s.pendingEvents.isEmpty
                    s.pendingEvents.append(contentsOf: events)
                    return wasEmpty
                }
                if shouldDrain { Task { await indexActor.syncStateAndEvents() } }
            }
            return gen
        }
        guard generation != nil else { return }
        Task { [indexActor] in await indexActor.syncStateAndEvents() }
    }

    func stop() {
        watcherLock.withLock { _ in
            control.withLock { s in s.isRunning = false; s.generation &+= 1; s.pendingEvents.removeAll() }
            watcher.stop()
        }
        Task { [indexActor] in await indexActor.syncStateAndEvents() }
    }

    func updateExcludedFolder(_ url: URL) {
        let allowsProtected = allowsProtectedFolders()
        let newRules = LauncherFileExclusionRules(
            excludedFolder: url,
            additionalExcludedPaths: allowsProtected ? [] : protectedPaths
        )
        let shouldSync = control.withLock { s -> Bool in
            s.excludedFolder = url
            s.allowsProtected = allowsProtected
            guard s.excluded != newRules else { return false }
            s.excluded = newRules
            s.exclusionVersion &+= 1
            return s.isRunning
        }
        if shouldSync {
            Task { [indexActor] in await indexActor.syncStateAndEvents() }
        }
    }

    func resyncProtectedFolders() {
        let allowsProtected = allowsProtectedFolders()
        let protectedPaths = self.protectedPaths
        let shouldSync = control.withLock { s -> Bool in
            let newRules = LauncherFileExclusionRules(
                excludedFolder: s.excludedFolder,
                additionalExcludedPaths: allowsProtected ? [] : protectedPaths
            )
            s.allowsProtected = allowsProtected
            guard s.excluded != newRules else { return false }
            s.excluded = newRules
            s.exclusionVersion &+= 1
            return s.isRunning
        }
        if shouldSync {
            Task { [indexActor] in await indexActor.syncStateAndEvents() }
        }
    }

    func search(query: LauncherFileSearchQuery, limit: Int) async -> [LauncherFileMatch] { await indexActor.search(query: query, limit: limit) }
    func recentFiles(frecencyPaths: [String], limit: Int) async -> [LauncherFileMetadata] { await indexActor.recentFiles(frecencyPaths: frecencyPaths, limit: limit) }
    func state() async -> LauncherFileIndexState { await indexActor.state() }
    func waitForCurrentCrawl() async { await indexActor.waitForCurrentCrawl() }
}
