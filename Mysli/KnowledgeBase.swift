import Foundation

/// Where a configured knowledge base lives.
enum KnowledgeBaseKind: Codable, Equatable, Hashable, Sendable {
    case localFolder(path: String)

    var localFolderURL: URL? {
        switch self {
        case .localFolder(let path):
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
        }
    }

    var displayLocation: String {
        switch self {
        case .localFolder(let path):
            return path
        }
    }

    var kindLabel: String {
        switch self {
        case .localFolder:
            return "Local folder"
        }
    }
}

/// User-configured settings for one knowledge base. Persisted in `Settings` under `"knowledgeBases"`.
/// Never stores secrets or tokens.
struct KnowledgeBaseProfile: Codable, Equatable, Hashable, Sendable, Identifiable {
    static let defaultDedupKey = "mysli_meeting"
    static let defaultExcludedFolders = [
        ".git", ".obsidian", ".trash", "node_modules", ".build", "DerivedData", ".venv", "__pycache__"
    ]

    let id: UUID
    var name: String
    var kind: KnowledgeBaseKind
    var isEnabled: Bool
    var isDefault: Bool
    /// Relative paths of ingestion skills, style guides, or conventions docs.
    var instructionsFiles: [String]
    /// Relative paths holding glossaries, terms, or stakeholder names.
    var glossaryFiles: [String]
    /// Optional relative folder where meeting notes belong.
    var meetingsDestination: String?
    /// Frontmatter or property key used for duplicate checks.
    var dedupKey: String
    /// Local folder names or relative paths skipped during indexing.
    var excludeFolders: [String]
    /// Opt-in: when true, Mysli sends bounded relevant excerpts from this KB to the summary tool.
    var useForSummaryContext: Bool
    /// When true, this KB participates when the user chooses Knowledge Base or Both in Ask.
    var useForAsk: Bool

    init(id: UUID = UUID(),
         name: String,
         kind: KnowledgeBaseKind,
         isEnabled: Bool = true,
         isDefault: Bool = false,
         instructionsFiles: [String] = [],
         glossaryFiles: [String] = [],
         meetingsDestination: String? = nil,
         dedupKey: String = KnowledgeBaseProfile.defaultDedupKey,
         excludeFolders: [String] = KnowledgeBaseProfile.defaultExcludedFolders,
         useForSummaryContext: Bool = false,
         useForAsk: Bool = true) {
        self.id = id
        self.name = name
        self.kind = kind
        self.isEnabled = isEnabled
        self.isDefault = isDefault
        self.instructionsFiles = instructionsFiles
        self.glossaryFiles = glossaryFiles
        self.meetingsDestination = meetingsDestination
        self.dedupKey = dedupKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.defaultDedupKey
            : dedupKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.excludeFolders = excludeFolders
        self.useForSummaryContext = useForSummaryContext
        self.useForAsk = useForAsk
    }

    /// Clean display name falling back to the folder name when blank.
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let folder = kind.localFolderURL?.lastPathComponent, !folder.isEmpty { return folder }
        return "Knowledge Base"
    }

    /// Always non-empty even when decoded from hand-edited or legacy JSON.
    var effectiveDedupKey: String {
        let trimmed = dedupKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultDedupKey : trimmed
    }
}

struct KnowledgeBasePageID: Codable, Equatable, Hashable, Sendable {
    let rawValue: String

    init(_ rawValue: String) {
        self.rawValue = rawValue
    }
}

struct KnowledgeBasePageSummary: Equatable, Sendable {
    let id: KnowledgeBasePageID
    let knowledgeBaseID: UUID
    let knowledgeBaseName: String
    let title: String
    let relativePath: String
    /// Local file URL or remote web URL opened when the user clicks a citation.
    let openURL: URL?
    let headings: [String]
    let tags: [String]
    let frontmatter: [String: String]
    /// Bounded body text excerpt used for local keyword ranking without re-reading every page.
    let searchableExcerpt: String
    let modifiedAt: Date?
    let byteCount: Int

    init(id: KnowledgeBasePageID,
         knowledgeBaseID: UUID,
         knowledgeBaseName: String,
         title: String,
         relativePath: String,
         openURL: URL?,
         headings: [String],
         tags: [String],
         frontmatter: [String: String],
         searchableExcerpt: String = "",
         modifiedAt: Date?,
         byteCount: Int) {
        self.id = id
        self.knowledgeBaseID = knowledgeBaseID
        self.knowledgeBaseName = knowledgeBaseName
        self.title = title
        self.relativePath = relativePath
        self.openURL = openURL
        self.headings = headings
        self.tags = tags
        self.frontmatter = frontmatter
        self.searchableExcerpt = searchableExcerpt
        self.modifiedAt = modifiedAt
        self.byteCount = byteCount
    }
}

struct KnowledgeBaseDuplicateMatch: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        case exactKey(String)
        case sameDateAndTitle
    }

    let page: KnowledgeBasePageSummary
    let reason: Reason
}

struct KnowledgeBasePageDraft: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        /// Fails when a file already has the path.
        case create
        /// Fails when the file no longer has `readMarkdown`, the whole text that the user saw in the diff.
        case update(existingID: KnowledgeBasePageID, readMarkdown: String)
    }

    let relativePath: String
    let markdown: String
    let mode: Mode
}

struct KnowledgeBaseWriteResult: Equatable, Sendable {
    let id: KnowledgeBasePageID
    let openURL: URL?
}

enum KnowledgeBaseStoreError: LocalizedError, Equatable, Sendable {
    case unavailable(String)
    case invalidPath(String)
    case containsNUL
    case pageExists
    case pageChanged
    case pageMissing
    case pageTooLarge(maxBytes: Int)
    case pageUnreadable
    case writeFailed(String, cause: ErrorTag)

    var errorDescription: String? {
        let app = Bundle.main.appName
        switch self {
        case .unavailable(let reason): return reason
        case .invalidPath(let path): return "Invalid knowledge base path: \(path)."
        case .containsNUL: return "The page content cannot contain a NUL byte."
        case .pageExists: return "A page already exists at this path. Choose another path."
        case .pageChanged: return "This page changed after \(app) read it, so \(app) did not save."
        case .pageMissing: return "This page is no longer in the knowledge base."
        case .pageTooLarge(let maxBytes): return "This page is larger than \(maxBytes / 1024) KB."
        case .pageUnreadable: return "\(app) could not read this page."
        case .writeFailed(let reason, _): return "Could not write to the knowledge base: \(reason)."
        }
    }

    /// The case without its values, which can hold a path.
    var logReason: LogMessage {
        switch self {
        case .unavailable: "the folder is unavailable"
        case .invalidPath: "the path is not allowed"
        case .containsNUL: "the text has a NUL byte"
        case .pageExists: "a page already exists"
        case .pageChanged: "the page changed after it was read"
        case .pageMissing: "the page is missing"
        case .pageTooLarge(let maxBytes): "the page is larger than \(maxBytes) bytes"
        case .pageUnreadable: "the page cannot be read"
        case .writeFailed(_, let cause): "the write failed, \(cause)"
        }
    }
}

/// Backend seam for local Markdown knowledge base vaults (injectable for tests and previews).
protocol KnowledgeBaseStore: Sendable {
    var profile: KnowledgeBaseProfile { get }
    func listPages() async throws -> [KnowledgeBasePageSummary]
    /// The start of the page, with "…" when it is longer than `maxBytes`. Never write this text back.
    func readPage(id: KnowledgeBasePageID, maxBytes: Int) async throws -> String?
    /// The page as it is on disk, for a merge. Throws `pageTooLarge` instead of cutting it.
    func readWholePage(id: KnowledgeBasePageID, maxBytes: Int) async throws -> String
    func findDuplicates(meetingFolderName: String, date: Date?, title: String) async throws -> [KnowledgeBaseDuplicateMatch]
    func writePage(_ draft: KnowledgeBasePageDraft) async throws -> KnowledgeBaseWriteResult
}

enum KnowledgeBaseStoreFactory {
    static func makeStore(for profile: KnowledgeBaseProfile) -> any KnowledgeBaseStore {
        switch profile.kind {
        case .localFolder:
            return LocalMarkdownKnowledgeBase(profile: profile)
        }
    }
}

