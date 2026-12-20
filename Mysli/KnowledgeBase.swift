import Foundation

/// Where a configured knowledge base lives. Designed so local folders and cloud adapters share one pipeline.
enum KnowledgeBaseKind: Codable, Equatable, Hashable, Sendable {
    case localFolder(path: String)
    case notion(workspaceName: String, rootID: String)
    case confluence(baseURL: String, spaceKey: String, email: String)

    var localFolderURL: URL? {
        switch self {
        case .localFolder(let path):
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
        case .notion, .confluence:
            return nil
        }
    }

    var isCloud: Bool {
        switch self {
        case .localFolder: return false
        case .notion, .confluence: return true
        }
    }

    var displayLocation: String {
        switch self {
        case .localFolder(let path):
            return path
        case .notion(let workspaceName, let rootID):
            let workspace = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
            let root = rootID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !workspace.isEmpty && !root.isEmpty { return "\(workspace) · \(root)" }
            if !workspace.isEmpty { return workspace }
            return root.isEmpty ? "Shared workspace" : root
        case .confluence(let baseURL, let spaceKey, _):
            let host = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host
                ?? baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let space = spaceKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !host.isEmpty && !space.isEmpty { return "\(host) · \(space)" }
            return !host.isEmpty ? host : space
        }
    }

    var kindLabel: String {
        switch self {
        case .localFolder: return "Local folder"
        case .notion: return "Notion"
        case .confluence: return "Confluence"
        }
    }

    var defaultDisplayName: String {
        switch self {
        case .localFolder:
            if let folder = localFolderURL?.lastPathComponent, !folder.isEmpty { return folder }
            return "Knowledge Base"
        case .notion(let workspaceName, _):
            let trimmed = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Notion" : trimmed
        case .confluence(let baseURL, let spaceKey, _):
            let space = spaceKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !space.isEmpty { return "Confluence (\(space))" }
            if let host = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host, !host.isEmpty {
                return host
            }
            return "Confluence"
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
    /// Relative paths (local) or page identifiers (cloud) of ingestion skills, style guides, or conventions docs.
    var instructionsFiles: [String]
    /// Relative paths (local) or page identifiers (cloud) holding glossaries, terms, or stakeholder names.
    var glossaryFiles: [String]
    /// Optional relative folder (local) or parent container (cloud) where meeting notes belong.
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

    /// Clean display name falling back to the folder or cloud workspace name when blank.
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return kind.defaultDisplayName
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
        case create
        case update(existingID: KnowledgeBasePageID)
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
    case writeFailed(String)
    case missingCredentials(String)
    case authenticationFailed(String)
    case networkFailed(String)
    case invalidConfiguration(String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason): return reason
        case .invalidPath(let path): return "Invalid knowledge base path: \(path)."
        case .containsNUL: return "The page content cannot contain a NUL byte."
        case .writeFailed(let reason): return "Could not write to the knowledge base: \(reason)."
        case .missingCredentials(let reason): return reason
        case .authenticationFailed(let reason): return reason
        case .networkFailed(let reason): return reason
        case .invalidConfiguration(let reason): return reason
        case .invalidResponse(let reason): return reason
        }
    }
}

/// Backend seam shared by local Markdown vaults and cloud adapters (Notion, Confluence).
protocol KnowledgeBaseStore: Sendable {
    var profile: KnowledgeBaseProfile { get }
    func listPages() async throws -> [KnowledgeBasePageSummary]
    func readPage(id: KnowledgeBasePageID, maxBytes: Int) async throws -> String?
    func findDuplicates(meetingFolderName: String, date: Date?, title: String) async throws -> [KnowledgeBaseDuplicateMatch]
    func writePage(_ draft: KnowledgeBasePageDraft) async throws -> KnowledgeBaseWriteResult
}

/// Additional verification contract supported by cloud knowledge base adapters.
protocol CloudKnowledgeBaseStore: KnowledgeBaseStore {
    /// Checks credentials and access to the configured workspace/space. Returns a short status label.
    @discardableResult
    func verifyConnection() async throws -> String
}

enum KnowledgeBaseStoreFactory {
    static func makeStore(for profile: KnowledgeBaseProfile,
                          tokens: any KnowledgeBaseTokenStoring = InMemoryKnowledgeBaseTokenStore(),
                          transport: any HTTPTransport = URLSessionTransport()) -> any KnowledgeBaseStore {
        switch profile.kind {
        case .localFolder:
            return LocalMarkdownKnowledgeBase(profile: profile)
        case .notion:
            return NotionKnowledgeBase(profile: profile, tokens: tokens, transport: transport)
        case .confluence:
            return ConfluenceKnowledgeBase(profile: profile, tokens: tokens, transport: transport)
        }
    }

    static func maker(tokens: any KnowledgeBaseTokenStoring,
                      transport: any HTTPTransport) -> @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore {
        { profile in
            makeStore(for: profile, tokens: tokens, transport: transport)
        }
    }
}

/// Shared HTTP transport helpers for cloud knowledge base adapters.
enum KnowledgeBaseCloudHTTP {
    static func send(_ request: URLRequest,
                     using transport: any HTTPTransport,
                     serviceName: String) async throws -> (Data, Int) {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            if (error as? URLError)?.code == .timedOut {
                throw KnowledgeBaseStoreError.networkFailed("\(serviceName) did not answer in time.")
            }
            throw KnowledgeBaseStoreError.networkFailed("Could not reach \(serviceName).")
        }
        return (data, response.statusCode)
    }

    /// Maps non-2xx HTTP status codes without echoing response bodies that might mirror credentials.
    static func checkStatus(_ status: Int, serviceName: String) throws {
        guard !(200..<300).contains(status) else { return }
        switch status {
        case 401, 403:
            throw KnowledgeBaseStoreError.authenticationFailed("\(serviceName) did not accept these credentials (HTTP \(status)).")
        case 404:
            throw KnowledgeBaseStoreError.unavailable("\(serviceName) could not find the requested resource (HTTP 404).")
        case 429:
            throw KnowledgeBaseStoreError.networkFailed("\(serviceName) rate limited the request (HTTP 429).")
        case 500..<600:
            throw KnowledgeBaseStoreError.networkFailed("\(serviceName) returned a server error (HTTP \(status)).")
        default:
            throw KnowledgeBaseStoreError.networkFailed("\(serviceName) returned HTTP \(status).")
        }
    }

    static func requireToken(for profile: KnowledgeBaseProfile,
                             from tokens: any KnowledgeBaseTokenStoring,
                             serviceName: String) throws -> String {
        let found: String?
        do {
            found = try tokens.token(for: profile.id)
        } catch {
            throw KnowledgeBaseStoreError.missingCredentials("Could not read the \(serviceName) token from Keychain.")
        }
        guard let found, !found.isEmpty else {
            throw KnowledgeBaseStoreError.missingCredentials("No \(serviceName) token is saved for \(profile.displayName).")
        }
        return found
    }

    static func decodeJSONObject(_ data: Data, serviceName: String, context: String) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw KnowledgeBaseStoreError.invalidResponse("\(serviceName) returned an unreadable \(context) reply.")
        }
        return object
    }

    static func fallbackTitle(from relativePath: String) -> String {
        let base = URL(fileURLWithPath: relativePath).deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? "Meeting Notes" : base
    }

    static func validatedHTTPSURL(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return nil }
        return components.url
    }

    /// Rejects empty strings and URL path/query control characters in cloud object identifiers.
    static func validatedIdentifier(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128 else { return nil }
        let forbidden = CharacterSet(charactersIn: "/\\?#% \t\r\n")
        guard trimmed.rangeOfCharacter(from: forbidden) == nil, !trimmed.contains("..") else { return nil }
        return trimmed
    }

    static func boundedUTF8(_ text: String, maxBytes: Int) -> String? {
        guard maxBytes > 0, !text.utf8.contains(0) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return KnowledgeBaseContextProvider.truncateUTF8(trimmed, maxBytes: maxBytes)
    }

    private static let iso8601WithFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let iso8601Plain = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    static func parseISO8601Date(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        if let parsed = try? Date(raw, strategy: iso8601WithFractional) { return parsed }
        return try? Date(raw, strategy: iso8601Plain)
    }
}

