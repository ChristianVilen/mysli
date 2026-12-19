import Foundation

/// Notion REST API adapter conforming to `CloudKnowledgeBaseStore` over Mysli's `HTTPTransport`.
/// Never caches secrets outside the injected `KnowledgeBaseTokenStoring` and never logs page content or tokens.
struct NotionKnowledgeBase: CloudKnowledgeBaseStore {
    static let apiBase = "https://api.notion.com/v1"
    static let notionVersion = "2022-06-28"
    static let maximumIndexedPages = 200
    static let maximumPaginationSteps = 5
    static let maximumBlockFetchSteps = 10
    static let maximumBlocksPerRequest = 100

    let profile: KnowledgeBaseProfile
    private let tokens: any KnowledgeBaseTokenStoring
    private let transport: any HTTPTransport
    private let timeout: Duration

    init(profile: KnowledgeBaseProfile,
         tokens: any KnowledgeBaseTokenStoring,
         transport: any HTTPTransport,
         timeout: Duration = .seconds(30)) {
        self.profile = profile
        self.tokens = tokens
        self.transport = transport
        self.timeout = timeout
    }

    private var config: (workspaceName: String, rootID: String)? {
        guard case .notion(let workspaceName, let rootID) = profile.kind else { return nil }
        return (workspaceName.trimmingCharacters(in: .whitespacesAndNewlines),
                rootID.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @concurrent
    @discardableResult
    func verifyConnection() async throws -> String {
        guard let cfg = config else {
            throw KnowledgeBaseStoreError.invalidConfiguration("This knowledge base is not configured for Notion.")
        }
        let token = try requireToken()
        let meRequest = try makeRequest(path: "/users/me", method: "GET", token: token, body: nil)
        let (meData, meStatus) = try await KnowledgeBaseCloudHTTP.send(meRequest, using: transport, serviceName: "Notion")
        try KnowledgeBaseCloudHTTP.checkStatus(meStatus, serviceName: "Notion")

        let workspaceLabel = Self.extractWorkspaceName(fromUsersMe: meData)
            ?? (cfg.workspaceName.isEmpty ? "Notion" : cfg.workspaceName)

        if !cfg.rootID.isEmpty {
            guard let safeRoot = KnowledgeBaseCloudHTTP.validatedIdentifier(cfg.rootID) else {
                throw KnowledgeBaseStoreError.invalidConfiguration("Notion root ID contains invalid characters.")
            }
            let dbReq = try makeRequest(path: "/databases/\(safeRoot)", method: "GET", token: token, body: nil)
            let (_, dbStatus) = try await KnowledgeBaseCloudHTTP.send(dbReq, using: transport, serviceName: "Notion")
            if !(200..<300).contains(dbStatus) {
                if dbStatus == 400 || dbStatus == 404 {
                    let pageReq = try makeRequest(path: "/pages/\(safeRoot)", method: "GET", token: token, body: nil)
                    let (_, pageStatus) = try await KnowledgeBaseCloudHTTP.send(pageReq, using: transport, serviceName: "Notion")
                    if pageStatus == 404 {
                        throw KnowledgeBaseStoreError.unavailable("Notion could not access that root ID. Share the database or page with your integration.")
                    }
                    try KnowledgeBaseCloudHTTP.checkStatus(pageStatus, serviceName: "Notion")
                } else {
                    try KnowledgeBaseCloudHTTP.checkStatus(dbStatus, serviceName: "Notion")
                }
            }
        }
        return "Connected to \(workspaceLabel)"
    }

    @concurrent
    func listPages() async throws -> [KnowledgeBasePageSummary] {
        guard let cfg = config else {
            throw KnowledgeBaseStoreError.invalidConfiguration("This knowledge base is not configured for Notion.")
        }
        let token = try requireToken()

        if cfg.rootID.isEmpty {
            return try await searchWorkspacePages(token: token, workspaceName: cfg.workspaceName)
        }
        guard let safeRoot = KnowledgeBaseCloudHTTP.validatedIdentifier(cfg.rootID) else {
            throw KnowledgeBaseStoreError.invalidConfiguration("Notion root ID contains invalid characters.")
        }

        // Try database query first; fall back to listing child pages under a root page.
        if let databasePages = try await queryDatabasePagesIfDatabase(rootID: safeRoot,
                                                                      token: token,
                                                                      workspaceName: cfg.workspaceName) {
            return databasePages
        }
        return try await listChildPages(parentBlockID: safeRoot, token: token, workspaceName: cfg.workspaceName)
    }

    @concurrent
    func readPage(id: KnowledgeBasePageID, maxBytes: Int) async throws -> String? {
        guard maxBytes > 0 else { return nil }
        guard let safeID = KnowledgeBaseCloudHTTP.validatedIdentifier(id.rawValue) else {
            throw KnowledgeBaseStoreError.invalidPath(id.rawValue)
        }
        let token = try requireToken()

        var blocks: [[String: Any]] = []
        var cursor: String?
        var estimatedBytes = 0

        for _ in 0..<Self.maximumBlockFetchSteps {
            if Task.isCancelled { throw CancellationError() }
            var query = "page_size=100"
            if let cursor, let encoded = cursor.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                query += "&start_cursor=\(encoded)"
            }
            let request = try makeRequest(path: "/blocks/\(safeID)/children?\(query)", method: "GET", token: token, body: nil)
            let (data, status) = try await KnowledgeBaseCloudHTTP.send(request, using: transport, serviceName: "Notion")
            if status == 404 { return nil }
            try KnowledgeBaseCloudHTTP.checkStatus(status, serviceName: "Notion")

            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = object["results"] as? [[String: Any]] else {
                throw KnowledgeBaseStoreError.invalidResponse("Notion returned an unreadable blocks reply.")
            }
            blocks.append(contentsOf: results)
            estimatedBytes += data.count
            let hasMore = (object["has_more"] as? Bool) == true
            cursor = object["next_cursor"] as? String
            if !hasMore || cursor == nil || estimatedBytes > maxBytes * 4 {
                break
            }
        }

        let markdown = NotionMarkdownConverter.blocksToMarkdown(blocks)
        return KnowledgeBaseCloudHTTP.boundedUTF8(markdown, maxBytes: maxBytes)
    }

    @concurrent
    func findDuplicates(meetingFolderName: String, date: Date?, title: String) async throws -> [KnowledgeBaseDuplicateMatch] {
        let pages = try await listPages()
        var matches = LocalMarkdownKnowledgeBase.matchDuplicates(
            in: pages,
            dedupKey: profile.effectiveDedupKey,
            meetingFolderName: meetingFolderName,
            date: date,
            title: title
        )
        var matchedIDs = Set(matches.map(\.page.id))

        let targetKey = meetingFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let datePrefix: String? = date.map {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter.string(from: $0)
        } ?? (targetKey.count >= 10 ? String(targetKey.prefix(10)) : nil)

        let titleTokens = Set(KnowledgeBaseTextSearch.keywords(from: title))
        if let datePrefix, !datePrefix.isEmpty, !titleTokens.isEmpty {
            for page in pages where !matchedIDs.contains(page.id) {
                let hasMatchingDate = page.frontmatter.values.contains { $0.hasPrefix(datePrefix) }
                guard hasMatchingDate else { continue }
                let pageTokens = Set(KnowledgeBaseTextSearch.keywords(from: page.title))
                let overlap = titleTokens.intersection(pageTokens)
                if overlap.count >= min(titleTokens.count, 2), matchedIDs.insert(page.id).inserted {
                    matches.append(KnowledgeBaseDuplicateMatch(page: page, reason: .sameDateAndTitle))
                }
            }
        }
        return matches
    }

    @concurrent
    func writePage(_ draft: KnowledgeBasePageDraft) async throws -> KnowledgeBaseWriteResult {
        guard !draft.markdown.utf8.contains(0) else {
            throw KnowledgeBaseStoreError.containsNUL
        }
        guard let cfg = config else {
            throw KnowledgeBaseStoreError.invalidConfiguration("This knowledge base is not configured for Notion.")
        }
        let token = try requireToken()

        let fallbackTitle = Self.fallbackTitle(from: draft.relativePath)
        let parsed = MarkdownFrontmatter.parse(draft.markdown, fallbackTitle: fallbackTitle)
        let pageTitle = parsed.title ?? fallbackTitle
        let blocks = NotionMarkdownConverter.markdownToBlocks(parsed.body)

        switch draft.mode {
        case .create:
            let rawParent = profile.meetingsDestination?.trimmingCharacters(in: .whitespacesAndNewlines)
            let parentCandidate = (rawParent?.isEmpty == false ? rawParent : nil) ?? cfg.rootID
            guard let parentID = KnowledgeBaseCloudHTTP.validatedIdentifier(parentCandidate) else {
                throw KnowledgeBaseStoreError.invalidConfiguration("Set a valid Notion root or destination ID before creating pages.")
            }

            let firstBatch = Array(blocks.prefix(Self.maximumBlocksPerRequest))
            var dbProperties: [String: Any] = [
                "title": ["title": [["type": "text", "text": ["content": pageTitle]]]]
            ]
            if let dedupVal = parsed.frontmatter[profile.effectiveDedupKey], !dedupVal.isEmpty {
                dbProperties[profile.effectiveDedupKey] = [
                    "rich_text": [["type": "text", "text": ["content": dedupVal]]]
                ]
            }

            let dbPayload: [String: Any] = [
                "parent": ["database_id": parentID],
                "properties": dbProperties,
                "children": firstBatch
            ]
            let dbReq = try makeRequest(path: "/pages", method: "POST", token: token, body: dbPayload)
            var (data, status) = try await KnowledgeBaseCloudHTTP.send(dbReq, using: transport, serviceName: "Notion")

            if status == 400 {
                // Retry with page parent when the target ID is a page rather than a database.
                let pagePayload: [String: Any] = [
                    "parent": ["page_id": parentID],
                    "properties": [
                        "title": ["title": [["type": "text", "text": ["content": pageTitle]]]]
                    ],
                    "children": firstBatch
                ]
                let pageReq = try makeRequest(path: "/pages", method: "POST", token: token, body: pagePayload)
                (data, status) = try await KnowledgeBaseCloudHTTP.send(pageReq, using: transport, serviceName: "Notion")
            }
            try KnowledgeBaseCloudHTTP.checkStatus(status, serviceName: "Notion")

            guard let created = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let createdID = created["id"] as? String, !createdID.isEmpty else {
                throw KnowledgeBaseStoreError.invalidResponse("Notion did not return a page identifier.")
            }

            if blocks.count > Self.maximumBlocksPerRequest {
                try await appendBlocks(Array(blocks.dropFirst(Self.maximumBlocksPerRequest)), to: createdID, token: token)
            }

            let openURL = KnowledgeBaseCloudHTTP.validatedHTTPSURL(created["url"] as? String)
                ?? Self.fallbackNotionURL(for: createdID)
            return KnowledgeBaseWriteResult(id: KnowledgeBasePageID(createdID), openURL: openURL)

        case .update(let existingID):
            guard let safeID = KnowledgeBaseCloudHTTP.validatedIdentifier(existingID.rawValue) else {
                throw KnowledgeBaseStoreError.invalidPath(existingID.rawValue)
            }
            try await appendBlocks(blocks, to: safeID, token: token)
            return KnowledgeBaseWriteResult(id: existingID, openURL: Self.fallbackNotionURL(for: safeID))
        }
    }

    // MARK: Private Helpers

    private func requireToken() throws -> String {
        let found: String?
        do {
            found = try tokens.token(for: profile.id)
        } catch {
            throw KnowledgeBaseStoreError.missingCredentials("Could not read the Notion token from Keychain.")
        }
        guard let found, !found.isEmpty else {
            throw KnowledgeBaseStoreError.missingCredentials("No Notion integration token is saved for \(profile.displayName).")
        }
        return found
    }

    private func makeRequest(path: String, method: String, token: String, body: [String: Any]?) throws -> URLRequest {
        guard let url = URL(string: Self.apiBase + path) else {
            throw KnowledgeBaseStoreError.invalidConfiguration("Could not build Notion API URL.")
        }
        var request = URLRequest(url: url, method: method, timeout: timeout)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.notionVersion, forHTTPHeaderField: "Notion-Version")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
        }
        return request
    }

    private func queryDatabasePagesIfDatabase(rootID: String,
                                              token: String,
                                              workspaceName: String) async throws -> [KnowledgeBasePageSummary]? {
        var pages: [KnowledgeBasePageSummary] = []
        var cursor: String?

        for step in 0..<Self.maximumPaginationSteps {
            if Task.isCancelled { throw CancellationError() }
            var body: [String: Any] = ["page_size": 100]
            if let cursor { body["start_cursor"] = cursor }
            let req = try makeRequest(path: "/databases/\(rootID)/query", method: "POST", token: token, body: body)
            let (data, status) = try await KnowledgeBaseCloudHTTP.send(req, using: transport, serviceName: "Notion")
            if step == 0 && (status == 400 || status == 404) {
                return nil
            }
            try KnowledgeBaseCloudHTTP.checkStatus(status, serviceName: "Notion")
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = object["results"] as? [[String: Any]] else {
                throw KnowledgeBaseStoreError.invalidResponse("Notion returned an unreadable database query reply.")
            }
            for item in results {
                if pages.count >= Self.maximumIndexedPages { break }
                if let summary = parsePageSummary(from: item, workspaceName: workspaceName) {
                    pages.append(summary)
                }
            }
            let hasMore = (object["has_more"] as? Bool) == true
            cursor = object["next_cursor"] as? String
            if !hasMore || cursor == nil || pages.count >= Self.maximumIndexedPages { break }
        }
        return pages
    }

    private func listChildPages(parentBlockID: String,
                                token: String,
                                workspaceName: String) async throws -> [KnowledgeBasePageSummary] {
        var pages: [KnowledgeBasePageSummary] = []
        var cursor: String?

        for _ in 0..<Self.maximumPaginationSteps {
            if Task.isCancelled { throw CancellationError() }
            var query = "page_size=100"
            if let cursor, let encoded = cursor.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                query += "&start_cursor=\(encoded)"
            }
            let req = try makeRequest(path: "/blocks/\(parentBlockID)/children?\(query)", method: "GET", token: token, body: nil)
            let (data, status) = try await KnowledgeBaseCloudHTTP.send(req, using: transport, serviceName: "Notion")
            try KnowledgeBaseCloudHTTP.checkStatus(status, serviceName: "Notion")

            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = object["results"] as? [[String: Any]] else {
                throw KnowledgeBaseStoreError.invalidResponse("Notion returned an unreadable child blocks reply.")
            }
            for block in results {
                if pages.count >= Self.maximumIndexedPages { break }
                guard (block["type"] as? String) == "child_page",
                      let blockID = block["id"] as? String, !blockID.isEmpty,
                      let childPage = block["child_page"] as? [String: Any] else { continue }
                let rawTitle = (childPage["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let title = rawTitle.isEmpty ? "Untitled" : rawTitle
                let relative = workspaceName.isEmpty ? title : "\(workspaceName)/\(title)"
                let modified = KnowledgeBaseCloudHTTP.parseISO8601Date(block["last_edited_time"] as? String)
                pages.append(KnowledgeBasePageSummary(
                    id: KnowledgeBasePageID(blockID),
                    knowledgeBaseID: profile.id,
                    knowledgeBaseName: profile.displayName,
                    title: title,
                    relativePath: relative,
                    openURL: Self.fallbackNotionURL(for: blockID),
                    headings: [],
                    tags: [],
                    frontmatter: [:],
                    searchableExcerpt: "",
                    modifiedAt: modified,
                    byteCount: title.utf8.count
                ))
            }
            let hasMore = (object["has_more"] as? Bool) == true
            cursor = object["next_cursor"] as? String
            if !hasMore || cursor == nil || pages.count >= Self.maximumIndexedPages { break }
        }
        return pages
    }

    private func searchWorkspacePages(token: String, workspaceName: String) async throws -> [KnowledgeBasePageSummary] {
        var pages: [KnowledgeBasePageSummary] = []
        var cursor: String?

        for _ in 0..<Self.maximumPaginationSteps {
            if Task.isCancelled { throw CancellationError() }
            var body: [String: Any] = [
                "filter": ["property": "object", "value": "page"],
                "page_size": 100
            ]
            if let cursor { body["start_cursor"] = cursor }
            let req = try makeRequest(path: "/search", method: "POST", token: token, body: body)
            let (data, status) = try await KnowledgeBaseCloudHTTP.send(req, using: transport, serviceName: "Notion")
            try KnowledgeBaseCloudHTTP.checkStatus(status, serviceName: "Notion")
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = object["results"] as? [[String: Any]] else {
                throw KnowledgeBaseStoreError.invalidResponse("Notion returned an unreadable search reply.")
            }
            for item in results {
                if pages.count >= Self.maximumIndexedPages { break }
                if let summary = parsePageSummary(from: item, workspaceName: workspaceName) {
                    pages.append(summary)
                }
            }
            let hasMore = (object["has_more"] as? Bool) == true
            cursor = object["next_cursor"] as? String
            if !hasMore || cursor == nil || pages.count >= Self.maximumIndexedPages { break }
        }
        return pages
    }

    private func appendBlocks(_ blocks: [[String: Any]], to blockID: String, token: String) async throws {
        guard !blocks.isEmpty else { return }
        var offset = 0
        while offset < blocks.count {
            if Task.isCancelled { throw CancellationError() }
            let end = min(offset + Self.maximumBlocksPerRequest, blocks.count)
            let chunk = Array(blocks[offset..<end])
            let req = try makeRequest(path: "/blocks/\(blockID)/children",
                                      method: "PATCH",
                                      token: token,
                                      body: ["children": chunk])
            let (_, status) = try await KnowledgeBaseCloudHTTP.send(req, using: transport, serviceName: "Notion")
            try KnowledgeBaseCloudHTTP.checkStatus(status, serviceName: "Notion")
            offset = end
        }
    }

    private func parsePageSummary(from item: [String: Any], workspaceName: String) -> KnowledgeBasePageSummary? {
        guard (item["object"] as? String) == "page",
              let pageID = item["id"] as? String, !pageID.isEmpty else {
            return nil
        }
        if (item["archived"] as? Bool) == true || (item["in_trash"] as? Bool) == true {
            return nil
        }

        var title = ""
        var tags: [String] = []
        var frontmatter: [String: String] = [:]

        if let properties = item["properties"] as? [String: [String: Any]] {
            for (name, prop) in properties {
                let type = prop["type"] as? String ?? ""
                switch type {
                case "title":
                    let text = NotionMarkdownConverter.plainText(fromRichTextArray: prop["title"] as? [[String: Any]])
                    if !text.isEmpty {
                        title = text
                        frontmatter[name] = text
                    }
                case "rich_text":
                    let text = NotionMarkdownConverter.plainText(fromRichTextArray: prop["rich_text"] as? [[String: Any]])
                    if !text.isEmpty { frontmatter[name] = text }
                case "select":
                    if let select = prop["select"] as? [String: Any], let label = select["name"] as? String, !label.isEmpty {
                        frontmatter[name] = label
                        tags.append(label)
                    }
                case "multi_select":
                    if let items = prop["multi_select"] as? [[String: Any]] {
                        let names = items.compactMap { $0["name"] as? String }.filter { !$0.isEmpty }
                        if !names.isEmpty {
                            frontmatter[name] = names.joined(separator: ", ")
                            tags.append(contentsOf: names)
                        }
                    }
                case "date":
                    if let dateObj = prop["date"] as? [String: Any], let start = dateObj["start"] as? String, !start.isEmpty {
                        frontmatter[name] = start
                    }
                case "url":
                    if let value = prop["url"] as? String, !value.isEmpty { frontmatter[name] = value }
                case "email":
                    if let value = prop["email"] as? String, !value.isEmpty { frontmatter[name] = value }
                case "number":
                    if let number = prop["number"] as? NSNumber { frontmatter[name] = number.stringValue }
                case "checkbox":
                    if let flag = prop["checkbox"] as? Bool { frontmatter[name] = flag ? "true" : "false" }
                default:
                    break
                }
            }
        }

        let resolvedTitle = title.isEmpty ? "Untitled" : title
        let relative = workspaceName.isEmpty ? resolvedTitle : "\(workspaceName)/\(resolvedTitle)"
        let openURL = KnowledgeBaseCloudHTTP.validatedHTTPSURL(item["url"] as? String)
            ?? Self.fallbackNotionURL(for: pageID)
        let modified = KnowledgeBaseCloudHTTP.parseISO8601Date(item["last_edited_time"] as? String)
        let excerpt = frontmatter.values.joined(separator: " ")

        return KnowledgeBasePageSummary(
            id: KnowledgeBasePageID(pageID),
            knowledgeBaseID: profile.id,
            knowledgeBaseName: profile.displayName,
            title: resolvedTitle,
            relativePath: relative,
            openURL: openURL,
            headings: [],
            tags: tags,
            frontmatter: frontmatter,
            searchableExcerpt: KnowledgeBaseContextProvider.truncateUTF8(excerpt, maxBytes: 1_024),
            modifiedAt: modified,
            byteCount: resolvedTitle.utf8.count + excerpt.utf8.count
        )
    }

    private static func extractWorkspaceName(fromUsersMe data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let bot = object["bot"] as? [String: Any],
           let workspace = bot["workspace_name"] as? String,
           !workspace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let name = object["name"] as? String,
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private static func fallbackNotionURL(for id: String) -> URL? {
        let compact = id.replacingOccurrences(of: "-", with: "")
        guard !compact.isEmpty else { return nil }
        return URL(string: "https://www.notion.so/\(compact)")
    }

    private static func fallbackTitle(from relativePath: String) -> String {
        let base = URL(fileURLWithPath: relativePath).deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? "Meeting Notes" : base
    }
}

/// Pure, deterministic converter between Notion block JSON objects and Markdown.
enum NotionMarkdownConverter {
    static let maximumRichTextLength = 1_900

    static func blocksToMarkdown(_ blocks: [[String: Any]]) -> String {
        var lines: [String] = []
        var numberedIndex = 0

        for block in blocks {
            let type = block["type"] as? String ?? ""
            if type != "numbered_list_item" {
                numberedIndex = 0
            }
            guard let payload = block[type] as? [String: Any] else {
                if type == "divider" { lines.append("---") }
                continue
            }
            let text = renderRichText(payload["rich_text"] as? [[String: Any]])

            switch type {
            case "heading_1":
                if !text.isEmpty { lines.append("# \(text)") }
            case "heading_2":
                if !text.isEmpty { lines.append("## \(text)") }
            case "heading_3":
                if !text.isEmpty { lines.append("### \(text)") }
            case "paragraph":
                if !text.isEmpty { lines.append(text) }
            case "bulleted_list_item":
                if !text.isEmpty { lines.append("- \(text)") }
            case "numbered_list_item":
                numberedIndex += 1
                if !text.isEmpty { lines.append("\(numberedIndex). \(text)") }
            case "to_do":
                let checked = (payload["checked"] as? Bool) == true
                lines.append("- [\(checked ? "x" : " ")] \(text)")
            case "code":
                let language = (payload["language"] as? String) ?? ""
                let langTag = language == "plain text" ? "" : language
                let rawCode = plainText(fromRichTextArray: payload["rich_text"] as? [[String: Any]])
                lines.append("```\(langTag)\n\(rawCode)\n```")
            case "quote":
                if !text.isEmpty {
                    let quoted = text.split(separator: "\n", omittingEmptySubsequences: false)
                        .map { "> \($0)" }.joined(separator: "\n")
                    lines.append(quoted)
                }
            case "callout":
                var prefix = ""
                if let icon = payload["icon"] as? [String: Any], let emoji = icon["emoji"] as? String, !emoji.isEmpty {
                    prefix = "\(emoji) "
                }
                if !text.isEmpty || !prefix.isEmpty {
                    lines.append("> \(prefix)\(text)")
                }
            case "toggle":
                if !text.isEmpty { lines.append("- \(text)") }
            case "divider":
                lines.append("---")
            case "child_page":
                if let title = payload["title"] as? String, !title.isEmpty {
                    lines.append("## \(title)")
                }
            default:
                if !text.isEmpty { lines.append(text) }
            }
        }
        return lines.joined(separator: "\n\n")
    }

    static func markdownToBlocks(_ markdown: String) -> [[String: Any]] {
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var blocks: [[String: Any]] = []
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                index += 1
                continue
            }

            if trimmed.hasPrefix("```") {
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                index += 1
                while index < lines.count {
                    if lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        index += 1
                        break
                    }
                    codeLines.append(lines[index])
                    index += 1
                }
                let code = codeLines.joined(separator: "\n")
                blocks.append([
                    "object": "block",
                    "type": "code",
                    "code": [
                        "rich_text": richTextChunks(for: code),
                        "language": language.isEmpty ? "plain text" : language.lowercased()
                    ]
                ])
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                blocks.append(["object": "block", "type": "divider", "divider": [String: Any]()])
                index += 1
                continue
            }

            if trimmed.hasPrefix("### ") {
                blocks.append(textBlock(type: "heading_3", text: String(trimmed.dropFirst(4))))
            } else if trimmed.hasPrefix("## ") {
                blocks.append(textBlock(type: "heading_2", text: String(trimmed.dropFirst(3))))
            } else if trimmed.hasPrefix("# ") {
                blocks.append(textBlock(type: "heading_1", text: String(trimmed.dropFirst(2))))
            } else if trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ") {
                blocks.append(todoBlock(text: String(trimmed.dropFirst(6)), checked: true))
            } else if trimmed.hasPrefix("- [ ] ") {
                blocks.append(todoBlock(text: String(trimmed.dropFirst(6)), checked: false))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                blocks.append(textBlock(type: "bulleted_list_item", text: String(trimmed.dropFirst(2))))
            } else if let numbered = stripNumberedListPrefix(trimmed) {
                blocks.append(textBlock(type: "numbered_list_item", text: numbered))
            } else if trimmed.hasPrefix("> ") {
                blocks.append(textBlock(type: "quote", text: String(trimmed.dropFirst(2))))
            } else {
                blocks.append(textBlock(type: "paragraph", text: trimmed))
            }
            index += 1
        }
        return blocks
    }

    static func plainText(fromRichTextArray array: [[String: Any]]?) -> String {
        guard let array else { return "" }
        return array.compactMap { item -> String? in
            if let plain = item["plain_text"] as? String { return plain }
            if let textObj = item["text"] as? [String: Any] { return textObj["content"] as? String }
            return nil
        }.joined()
    }

    private static func renderRichText(_ array: [[String: Any]]?) -> String {
        guard let array else { return "" }
        return array.compactMap { item -> String? in
            let raw = (item["plain_text"] as? String)
                ?? ((item["text"] as? [String: Any])?["content"] as? String)
                ?? ""
            guard !raw.isEmpty else { return nil }
            var rendered = raw
            let annotations = item["annotations"] as? [String: Any]
            if (annotations?["code"] as? Bool) == true {
                rendered = "`\(rendered)`"
            } else {
                if (annotations?["bold"] as? Bool) == true { rendered = "**\(rendered)**" }
                if (annotations?["italic"] as? Bool) == true { rendered = "*\(rendered)*" }
                if (annotations?["strikethrough"] as? Bool) == true { rendered = "~~\(rendered)~~" }
            }
            if let href = item["href"] as? String, !href.isEmpty {
                rendered = "[\(rendered)](\(href))"
            }
            return rendered
        }.joined()
    }

    private static func textBlock(type: String, text: String) -> [String: Any] {
        [
            "object": "block",
            "type": type,
            type: ["rich_text": richTextChunks(for: text)]
        ]
    }

    private static func todoBlock(text: String, checked: Bool) -> [String: Any] {
        [
            "object": "block",
            "type": "to_do",
            "to_do": [
                "rich_text": richTextChunks(for: text),
                "checked": checked
            ]
        ]
    }

    private static func richTextChunks(for text: String) -> [[String: Any]] {
        guard !text.isEmpty else { return [] }
        var chunks: [[String: Any]] = []
        var start = text.startIndex
        while start < text.endIndex {
            let end = text.index(start, offsetBy: maximumRichTextLength, limitedBy: text.endIndex) ?? text.endIndex
            chunks.append([
                "type": "text",
                "text": ["content": String(text[start..<end])]
            ])
            start = end
        }
        return chunks
    }

    private static func stripNumberedListPrefix(_ line: String) -> String? {
        var idx = line.startIndex
        while idx < line.endIndex, line[idx].isNumber {
            idx = line.index(after: idx)
        }
        guard idx > line.startIndex, idx < line.endIndex, line[idx] == "." else { return nil }
        let afterDot = line.index(after: idx)
        guard afterDot < line.endIndex, line[afterDot] == " " else { return nil }
        return String(line[line.index(after: afterDot)...])
    }
}
