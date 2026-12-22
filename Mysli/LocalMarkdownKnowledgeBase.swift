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

    private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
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
    private let log: Log

    init(profile: KnowledgeBaseProfile, log: Log = .knowledgeBase) {
        self.profile = profile
        self.log = log
    }

    @concurrent
    func listPages() async throws -> [KnowledgeBasePageSummary] {
        Self.scanPages(profile: profile, log: log)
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
    func readWholePage(id: KnowledgeBasePageID, maxBytes: Int) async throws -> String {
        guard let root = Self.canonicalRoot(for: profile) else { throw Self.folderUnavailable }
        guard let url = Self.validatedFileURL(relativePath: id.rawValue, inside: root) else {
            throw KnowledgeBaseStoreError.invalidPath(id.rawValue)
        }
        guard FileManager.default.fileExists(atPath: url.path) else { throw KnowledgeBaseStoreError.pageMissing }
        guard let bytes = Self.readPrefixBytes(at: url, maxBytes: maxBytes + 1) else {
            throw KnowledgeBaseStoreError.pageUnreadable
        }
        guard bytes.count <= maxBytes else { throw KnowledgeBaseStoreError.pageTooLarge(maxBytes: maxBytes) }
        guard !bytes.contains(0), let text = String(validating: bytes, as: UTF8.self) else {
            throw KnowledgeBaseStoreError.pageUnreadable
        }
        return text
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
        guard let root = Self.canonicalRoot(for: profile) else { throw Self.folderUnavailable }
        let notAllowed = KnowledgeBaseStoreError.invalidPath(draft.relativePath)
        guard let relativePath = Self.writableRelativePath(draft.relativePath) else { throw notAllowed }
        let target = root.appendingPathComponent(relativePath)
        let data = Data(draft.markdown.utf8)
        do {
            let written: URL
            switch draft.mode {
            case .create:
                // Before the new folders, because a link can lead out of the vault or into a hidden folder.
                guard Self.isVisible(Self.existingAncestor(of: target), inside: root) else { throw notAllowed }
                let parent = target.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                // Not the resolved target: a link that has the name counts as a page that exists.
                written = parent.resolvingSymlinksInPath().appendingPathComponent(target.lastPathComponent)
                guard Self.isVisible(written, inside: root) else { throw notAllowed }
                try Self.createFile(data, at: written)
            case .update(let existingID, let readMarkdown):
                written = target.resolvingSymlinksInPath()
                guard existingID.rawValue == relativePath, Self.isVisible(written, inside: root),
                      Self.hasMarkdownExtension(written.path) else { throw notAllowed }
                try Self.replaceFile(at: written, having: readMarkdown, with: data)
            }
            return KnowledgeBaseWriteResult(id: KnowledgeBasePageID(relativePath), openURL: written)
        } catch let error as KnowledgeBaseStoreError {
            throw error
        } catch {
            throw KnowledgeBaseStoreError.writeFailed(error.localizedDescription, cause: ErrorTag(error))
        }
    }

    // MARK: Writing

    private static let folderUnavailable = KnowledgeBaseStoreError.unavailable("The knowledge base folder is unavailable.")

    /// The path that a page may be written to, or nil. It is relative, ends in `.md` or `.markdown`,
    /// and has no hidden part, so a page never goes into `.git` or `.obsidian`. Reading allows
    /// hidden parts, because skill files are often in `.claude/skills`.
    static func writableRelativePath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.utf8.contains(0), !trimmed.hasSuffix("/"), !trimmed.contains("\\"),
              let normalized = normalizedRelativePath(trimmed),
              !hasHiddenPart(normalized), hasMarkdownExtension(normalized) else { return nil }
        return normalized
    }

    private static func hasHiddenPart(_ relativePath: some StringProtocol) -> Bool {
        relativePath.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    private static func hasMarkdownExtension(_ path: String) -> Bool {
        markdownExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// `url` must have its links resolved. Only the part below the root counts as hidden, because
    /// the user can choose a vault inside a hidden folder.
    private static func isVisible(_ url: URL, inside root: URL) -> Bool {
        isCanonicalPath(url.path, insideRootPath: root.path) && !hasHiddenPart(url.path.dropFirst(root.path.count))
    }

    private static func existingAncestor(of url: URL) -> URL {
        var current = url.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: current.path), current.path != "/" {
            current = current.deletingLastPathComponent()
        }
        return current.resolvingSymlinksInPath()
    }

    /// Writes the whole text to a temporary file first and gives it the name only when no file has
    /// it. So a failed write leaves no half page, and a file that another app just made stays.
    private static func createFile(_ data: Data, at url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { unlink(temporary.path) }
        try data.write(to: temporary, options: .withoutOverwriting)
        if renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 { return }
        guard errno == ENOTSUP else { throw createError() }
        // Some network and external volumes have no exclusive rename. An empty file takes the name there.
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw createError() }
        close(descriptor)
        guard rename(temporary.path, url.path) == 0 else {
            let error = createError()
            unlink(url.path)
            throw error
        }
    }

    private static func createError() -> any Error {
        errno == EEXIST ? KnowledgeBaseStoreError.pageExists : POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    /// Compares bytes, not strings, because Swift strings with different bytes can be equal. An edit
    /// by another app is lost only when it lands between this read and the rename.
    private static func replaceFile(at url: URL, having readMarkdown: String, with data: Data) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { throw KnowledgeBaseStoreError.pageMissing }
        let expected = readMarkdown.utf8
        guard let current = readPrefixBytes(at: url, maxBytes: expected.count + 1) else {
            throw KnowledgeBaseStoreError.pageUnreadable
        }
        guard current.elementsEqual(expected) else { throw KnowledgeBaseStoreError.pageChanged }
        try data.write(to: url, options: .atomic)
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

    private static func scanPages(profile: KnowledgeBaseProfile, log: Log) -> [KnowledgeBasePageSummary] {
        guard let root = canonicalRoot(for: profile) else {
            log.error("A knowledge base has no pages: its folder was not found")
            return []
        }
        let excludedNames = Set(profile.excludeFolders.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() }
            .filter { !$0.isEmpty })
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        var unreadableFolders: [String] = []
        var unreadablePages: [String] = []
        defer { logUnreadable(pages: unreadablePages, folders: unreadableFolders, log: log) }
        guard let enumerator = fm.enumerator(at: root,
                                             includingPropertiesForKeys: keys,
                                             options: [.skipsPackageDescendants],
                                             errorHandler: { _, error in
                                                 unreadableFolders.append("\(ErrorTag(error))")
                                                 return true
                                             }) else {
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
            guard let text = readPrefixUTF8(at: safeURL, maxBytes: metadataScanMaxBytes, appendEllipsis: false) else {
                unreadablePages.append(unreadableReason(of: safeURL))
                continue
            }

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

    private static func logUnreadable(pages: [String], folders: [String], log: Log) {
        guard !pages.isEmpty || !folders.isEmpty else { return }
        let reasons = Dictionary(grouping: pages + folders, by: \.self).map { "\($0.key): \($0.value.count)" }.sorted()
        log.error("A knowledge base scan left out \(pages.count) pages and \(folders.count) folders that it could not read (\(reasons.joined(separator: ", "), privacy: .public))")
    }

    /// Why `readPrefixUTF8` gave no text. The log shows it, so it never holds a name or a path.
    private static func unreadableReason(of url: URL) -> String {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return "POSIX \(errno)" }
        if info.st_mode & S_IFMT != S_IFREG { return "not a file" }
        if info.st_flags & UInt32(SF_DATALESS) != 0 { return "only in iCloud" }
        return access(url.path, R_OK) == 0 ? "not text" : "POSIX \(errno)"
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
        guard maxBytes > 0, let buffer = readPrefixBytes(at: url, maxBytes: maxBytes + 1) else { return nil }
        let count = buffer.count
        let ellipsis = "\n…"
        let ellipsisBytes = appendEllipsis && maxBytes > ellipsis.utf8.count ? ellipsis.utf8.count : 0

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

    /// The first `maxBytes` bytes of a regular file, or nil when it is no regular file, is an iCloud
    /// placeholder, or cannot be read.
    private static func readPrefixBytes(at url: URL, maxBytes: Int) -> [UInt8]? {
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

        var buffer = [UInt8](repeating: 0, count: maxBytes)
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
        return Array(buffer.prefix(count))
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
                guard pathAndTitle.contains(datePrefix) else { continue }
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
