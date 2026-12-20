import Darwin
import Foundation

/// Pure Markdown metadata parser used by local vaults (frontmatter scalars/tags, headings, and title).
enum MarkdownFrontmatter {
    struct Metadata: Equatable, Sendable {
        let title: String?
        let headings: [String]
        let tags: [String]
        let frontmatter: [String: String]
        let body: String
    }

    static func parse(_ markdown: String, fallbackTitle: String) -> Metadata {
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var frontmatter: [String: String] = [:]
        var tags: [String] = []
        var bodyStart = 0

        if let first = lines.first, first.trimmingCharacters(in: .whitespaces) == "---" {
            var closingIndex: Int?
            for index in 1..<lines.count {
                let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
                if trimmed == "---" || trimmed == "..." {
                    closingIndex = index
                    break
                }
            }
            if let closingIndex {
                parseFrontmatterLines(Array(lines[1..<closingIndex]), into: &frontmatter, tags: &tags)
                bodyStart = closingIndex + 1
            }
        }

        let bodyLines = Array(lines[bodyStart...])
        var headings: [String] = []
        var firstH1: String?
        var inFence = false
        for line in bodyLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            guard !inFence else { continue }
            if let parsed = parseHeading(trimmed) {
                if parsed.level == 1, firstH1 == nil {
                    firstH1 = parsed.text
                }
                if parsed.level <= 3, headings.count < 24 {
                    headings.append(parsed.text)
                }
            }
        }

        let frontmatterTitle = frontmatter["title"].flatMap { $0.isEmpty ? nil : $0 }
        let title = frontmatterTitle ?? firstH1 ?? fallbackTitle
        let body = bodyLines.joined(separator: "\n")
        return Metadata(title: title, headings: headings, tags: deduplicated(tags), frontmatter: frontmatter, body: body)
    }

    private static func parseFrontmatterLines(_ lines: [String], into map: inout [String: String], tags: inout [String]) {
        var activeListKey: String?
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if let key = activeListKey, trimmed.hasPrefix("- ") {
                let value = stripQuotes(String(trimmed.dropFirst(2)))
                if !value.isEmpty {
                    if key == "tags" {
                        tags.append(value)
                    } else if let existing = map[key], !existing.isEmpty {
                        map[key] = "\(existing), \(value)"
                    } else {
                        map[key] = value
                    }
                }
                continue
            }
            guard let colonIndex = trimmed.firstIndex(of: ":") else {
                activeListKey = nil
                continue
            }
            let key = trimmed[..<colonIndex].trimmingCharacters(in: .whitespaces)
            let rawValue = trimmed[trimmed.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else {
                activeListKey = nil
                continue
            }
            if rawValue.isEmpty {
                activeListKey = key
                continue
            }
            activeListKey = nil
            if rawValue.hasPrefix("[") && rawValue.hasSuffix("]") {
                let inner = String(rawValue.dropFirst().dropLast())
                let items = inner.split(separator: ",").map { stripQuotes(String($0)) }.filter { !$0.isEmpty }
                if key == "tags" {
                    tags.append(contentsOf: items)
                } else {
                    map[key] = items.joined(separator: ", ")
                }
            } else {
                let cleaned = stripQuotes(rawValue)
                if key == "tags" {
                    tags.append(contentsOf: cleaned.split(separator: ",").map { stripQuotes(String($0)) }.filter { !$0.isEmpty })
                } else {
                    map[key] = cleaned
                }
            }
        }
    }

    static func parseHeading(_ line: String) -> (level: Int, text: String)? {
        var level = 0
        for ch in line {
            if ch == "#" { level += 1 } else { break }
        }
        guard level >= 1, level <= 6 else { return nil }
        let rest = line.dropFirst(level)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        let text = rest.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (level, text)
    }

    static func stripNumberedListPrefix(_ line: String) -> String? {
        var idx = line.startIndex
        while idx < line.endIndex, line[idx].isNumber {
            idx = line.index(after: idx)
        }
        guard idx > line.startIndex, idx < line.endIndex, line[idx] == "." else { return nil }
        let afterDot = line.index(after: idx)
        guard afterDot < line.endIndex, line[afterDot] == " " else { return nil }
        return String(line[line.index(after: afterDot)...])
    }

    static func stripQuotes(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= 2,
           (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"")) || (trimmed.hasPrefix("'") && trimmed.hasSuffix("'")) {
            return String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return trimmed
    }

    private static func deduplicated(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        return items.filter { seen.insert($0.lowercased()).inserted }
    }
}

/// Files-only local Markdown vault adapter. Never runs git commands, never materializes `SF_DATALESS`
/// iCloud placeholders, rejects symlink escapes outside the vault root, and caps reads strictly.
struct LocalMarkdownKnowledgeBase: KnowledgeBaseStore {
    static let maximumIndexedPages = 5_000
    static let metadataScanMaxBytes = 256 * 1024
    static let searchableExcerptMaxBytes = 4_096
    static let markdownExtensions: Set<String> = ["md", "markdown"]

    let profile: KnowledgeBaseProfile

    init(profile: KnowledgeBaseProfile) {
        self.profile = profile
    }

    @concurrent
    func listPages() async throws -> [KnowledgeBasePageSummary] {
        try Self.scanPages(profile: profile)
    }

    @concurrent
    func readPage(id: KnowledgeBasePageID, maxBytes: Int) async throws -> String? {
        guard let root = Self.canonicalRoot(for: profile) else { return nil }
        guard let fileURL = Self.validatedFileURL(relativePath: id.rawValue, inside: root) else {
            return nil
        }
        return Self.readPrefixUTF8(at: fileURL, maxBytes: maxBytes, appendEllipsis: true)
    }

    @concurrent
    func findDuplicates(meetingFolderName: String, date: Date?, title: String) async throws -> [KnowledgeBaseDuplicateMatch] {
        let pages = try await listPages()
        return Self.matchDuplicates(in: pages,
                                    dedupKey: profile.effectiveDedupKey,
                                    meetingFolderName: meetingFolderName,
                                    date: date,
                                    title: title)
    }

    @concurrent
    func writePage(_ draft: KnowledgeBasePageDraft) async throws -> KnowledgeBaseWriteResult {
        guard !draft.markdown.utf8.contains(0) else {
            throw KnowledgeBaseStoreError.containsNUL
        }
        guard let root = Self.canonicalRoot(for: profile) else {
            throw KnowledgeBaseStoreError.unavailable("The knowledge base folder is unavailable.")
        }
        guard let normalizedRelative = Self.normalizedRelativePath(draft.relativePath) else {
            throw KnowledgeBaseStoreError.invalidPath(draft.relativePath)
        }
        let target = root.appendingPathComponent(normalizedRelative)
        let parent = target.deletingLastPathComponent()
        // Validate every existing ancestor resolves inside the canonical vault root before creating folders.
        guard Self.isPathInsideRoot(target, canonicalRoot: root) else {
            throw KnowledgeBaseStoreError.invalidPath(draft.relativePath)
        }
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let resolvedTarget = target.resolvingSymlinksInPath()
            guard Self.isCanonicalPath(resolvedTarget.path, insideRootPath: root.path) else {
                throw KnowledgeBaseStoreError.invalidPath(draft.relativePath)
            }
            try Data(draft.markdown.utf8).write(to: resolvedTarget, options: .atomic)
            return KnowledgeBaseWriteResult(id: KnowledgeBasePageID(normalizedRelative), openURL: resolvedTarget)
        } catch let error as KnowledgeBaseStoreError {
            throw error
        } catch {
            throw KnowledgeBaseStoreError.writeFailed(error.localizedDescription)
        }
    }

    // MARK: Scanning & Safety Helpers

    static func canonicalRoot(for profile: KnowledgeBaseProfile) -> URL? {
        guard let url = profile.kind.localFolderURL else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return url.resolvingSymlinksInPath().standardizedFileURL
    }

    static func scanPages(profile: KnowledgeBaseProfile) throws -> [KnowledgeBasePageSummary] {
        guard let root = canonicalRoot(for: profile) else { return [] }
        let excludedNames = Set(profile.excludeFolders.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() }
            .filter { !$0.isEmpty })
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        guard let enumerator = fm.enumerator(at: root,
                                             includingPropertiesForKeys: keys,
                                             options: [.skipsPackageDescendants]) else {
            return []
        }

        var pages: [KnowledgeBasePageSummary] = []
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"

        for case let itemURL as URL in enumerator {
            if pages.count >= maximumIndexedPages { break }
            let values = try? itemURL.resourceValues(forKeys: Set(keys))
            let nameLower = itemURL.lastPathComponent.lowercased()
            let relPath = relativePath(of: itemURL, rootPathWithSlash: rootPath)

            if values?.isDirectory == true {
                if isExcluded(nameLower: nameLower, relativePath: relPath, excluded: excludedNames) {
                    enumerator.skipDescendants()
                    continue
                }
                if values?.isSymbolicLink == true {
                    let resolved = itemURL.resolvingSymlinksInPath().path
                    if !isCanonicalPath(resolved, insideRootPath: root.path) {
                        enumerator.skipDescendants()
                    }
                }
                continue
            }

            guard markdownExtensions.contains(itemURL.pathExtension.lowercased()) else { continue }
            guard let relPath, !relPath.isEmpty else { continue }
            guard !isExcluded(nameLower: nameLower, relativePath: relPath, excluded: excludedNames) else { continue }
            guard let safeURL = validatedFileURL(relativePath: relPath, inside: root) else { continue }
            guard let text = readPrefixUTF8(at: safeURL, maxBytes: metadataScanMaxBytes, appendEllipsis: false) else { continue }

            let fallbackTitle = itemURL.deletingPathExtension().lastPathComponent
            let parsed = MarkdownFrontmatter.parse(text, fallbackTitle: fallbackTitle)
            let excerpt = KnowledgeBaseContextProvider.truncateUTF8(
                parsed.body.trimmingCharacters(in: .whitespacesAndNewlines),
                maxBytes: searchableExcerptMaxBytes
            )
            pages.append(KnowledgeBasePageSummary(
                id: KnowledgeBasePageID(relPath),
                knowledgeBaseID: profile.id,
                knowledgeBaseName: profile.displayName,
                title: parsed.title ?? fallbackTitle,
                relativePath: relPath,
                openURL: safeURL,
                headings: parsed.headings,
                tags: parsed.tags,
                frontmatter: parsed.frontmatter,
                searchableExcerpt: excerpt,
                modifiedAt: values?.contentModificationDate,
                byteCount: text.utf8.count
            ))
        }

        pages.sort { lhs, rhs in
            if let lDate = lhs.modifiedAt, let rDate = rhs.modifiedAt, lDate != rDate {
                return lDate > rDate
            }
            return lhs.relativePath.localizedStandardCompare(rhs.relativePath) == .orderedAscending
        }
        return pages
    }

    static func validatedFileURL(relativePath: String, inside canonicalRoot: URL) -> URL? {
        guard let normalized = normalizedRelativePath(relativePath) else { return nil }
        let candidate = canonicalRoot.appendingPathComponent(normalized)
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard isCanonicalPath(resolved.path, insideRootPath: canonicalRoot.path) else { return nil }
        return resolved
    }

    /// Reads a regular, non-dataless UTF-8 file up to `maxBytes` bytes without failing on larger files.
    /// Truncates cleanly on a UTF-8 scalar boundary and rejects NUL bytes and iCloud placeholders.
    static func readPrefixUTF8(at url: URL, maxBytes: Int, appendEllipsis: Bool) -> String? {
        guard maxBytes > 0 else { return nil }
        var preInfo = stat()
        guard stat(url.path, &preInfo) == 0 else { return nil }
        guard (preInfo.st_mode & S_IFMT) == S_IFREG else { return nil }
        // Never materialize an iCloud placeholder.
        guard (preInfo.st_flags & UInt32(SF_DATALESS)) == 0 else { return nil }

        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              (info.st_flags & UInt32(SF_DATALESS)) == 0 else {
            return nil
        }

        let ellipsis = "\n…"
        let ellipsisBytes = appendEllipsis && maxBytes > ellipsis.utf8.count ? ellipsis.utf8.count : 0
        var buffer = [UInt8](repeating: 0, count: maxBytes + 1)
        var count = 0
        while count < buffer.count {
            let readCount = buffer.withUnsafeMutableBytes { ptr in
                Darwin.read(descriptor, ptr.baseAddress!.advanced(by: count), ptr.count - count)
            }
            if readCount == 0 { break }
            if readCount < 0 {
                if errno == EINTR { continue }
                return nil
            }
            count += readCount
        }

        let truncated = count > maxBytes
        var sliceEnd = truncated ? max(0, maxBytes - ellipsisBytes) : count
        if buffer.prefix(sliceEnd).contains(0) { return nil }

        // Back up past an incomplete trailing UTF-8 sequence when truncated mid-character.
        if truncated, sliceEnd > 0 {
            var trim = 0
            while sliceEnd > 0, trim < 4, (buffer[sliceEnd - 1] & 0b1100_0000) == 0b1000_0000 {
                sliceEnd -= 1
                trim += 1
            }
            if sliceEnd > 0, (buffer[sliceEnd - 1] & 0b1100_0000) == 0b1100_0000 {
                // Verify whether the lead byte's sequence was cut short.
                let lead = buffer[sliceEnd - 1]
                let expectedLength: Int
                if (lead & 0b1110_0000) == 0b1100_0000 { expectedLength = 2 }
                else if (lead & 0b1111_0000) == 0b1110_0000 { expectedLength = 3 }
                else if (lead & 0b1111_1000) == 0b1111_0000 { expectedLength = 4 }
                else { expectedLength = 1 }
                if expectedLength > 1 {
                    sliceEnd -= 1
                }
            }
        }

        guard let text = String(validating: buffer.prefix(sliceEnd), as: UTF8.self) else {
            return nil
        }
        if truncated && ellipsisBytes > 0 {
            return text.trimmingCharacters(in: .whitespacesAndNewlines) + ellipsis
        }
        return text
    }

    static func normalizedRelativePath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~") else { return nil }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty, !components.contains(".."), !components.contains(".") else { return nil }
        return components.joined(separator: "/")
    }

    static func isCanonicalPath(_ path: String, insideRootPath rootPath: String) -> Bool {
        let normalizedRoot = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
        if path == normalizedRoot { return true }
        return path.hasPrefix(normalizedRoot + "/")
    }

    private static func isPathInsideRoot(_ url: URL, canonicalRoot: URL) -> Bool {
        var current = url.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return false }
            current = parent
        }
        return isCanonicalPath(current.resolvingSymlinksInPath().path, insideRootPath: canonicalRoot.path)
    }

    private static func relativePath(of url: URL, rootPathWithSlash: String) -> String? {
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPathWithSlash) else { return nil }
        return String(path.dropFirst(rootPathWithSlash.count))
    }

    private static func isExcluded(nameLower: String, relativePath: String?, excluded: Set<String>) -> Bool {
        if excluded.contains(nameLower) { return true }
        guard let relativePath else { return false }
        let lowerRel = relativePath.lowercased()
        for entry in excluded {
            if lowerRel == entry || lowerRel.hasPrefix(entry + "/") { return true }
        }
        return false
    }

    static func matchDuplicates(in pages: [KnowledgeBasePageSummary],
                                dedupKey: String,
                                meetingFolderName: String,
                                date: Date?,
                                title: String) -> [KnowledgeBaseDuplicateMatch] {
        var matches: [KnowledgeBaseDuplicateMatch] = []
        var matchedIDs: Set<KnowledgeBasePageID> = []
        let targetKey = meetingFolderName.trimmingCharacters(in: .whitespacesAndNewlines)

        if !targetKey.isEmpty {
            for page in pages {
                guard let value = page.frontmatter[dedupKey] else { continue }
                let values = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                if values.contains(targetKey), matchedIDs.insert(page.id).inserted {
                    matches.append(KnowledgeBaseDuplicateMatch(page: page, reason: .exactKey(targetKey)))
                }
            }
        }

        let datePrefix: String? = date.map {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter.string(from: $0)
        } ?? (targetKey.count >= 10 ? String(targetKey.prefix(10)) : nil)

        let titleTokens = Set(KnowledgeBaseTextSearch.keywords(from: title))
        if let datePrefix, !datePrefix.isEmpty, !titleTokens.isEmpty {
            for page in pages where !matchedIDs.contains(page.id) {
                let pathAndTitle = "\(page.relativePath) \(page.title)"
                let hasMatchingDate = pathAndTitle.contains(datePrefix)
                    || page.frontmatter.values.contains { $0.hasPrefix(datePrefix) }
                guard hasMatchingDate else { continue }
                let pageTokens = Set(KnowledgeBaseTextSearch.keywords(from: page.title))
                let overlap = titleTokens.intersection(pageTokens)
                let needed = min(titleTokens.count, 2)
                if overlap.count >= needed, matchedIDs.insert(page.id).inserted {
                    matches.append(KnowledgeBaseDuplicateMatch(page: page, reason: .sameDateAndTitle))
                }
            }
        }

        return matches
    }
}
