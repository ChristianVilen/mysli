import Foundation

/// Confluence Cloud REST API adapter (v2 pages/spaces + CQL search) over Mysli's `HTTPTransport`.
/// Requires an HTTPS base URL, account email, space key, and API token stored in Keychain.
struct ConfluenceKnowledgeBase: CloudKnowledgeBaseStore {
    static let maximumIndexedPages = 200
    static let maximumPaginationSteps = 5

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

    /// Validates that a Confluence base URL uses HTTPS, has a host, and carries no embedded credentials,
    /// query, or fragment. Normalizes trailing slashes and a trailing `/wiki` path segment.
    static func validatedBaseURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else { return nil }
        guard components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else {
            return nil
        }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.lowercased().hasSuffix("/wiki") {
            path = String(path.dropLast(5))
        }
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path
        return components.url
    }

    private struct Config {
        let baseURL: URL
        let spaceKey: String
        let email: String
    }

    private func requireConfig() throws -> Config {
        guard case .confluence(let rawBaseURL, let rawSpaceKey, let rawEmail) = profile.kind else {
            throw KnowledgeBaseStoreError.invalidConfiguration("This knowledge base is not configured for Confluence.")
        }
        guard let baseURL = Self.validatedBaseURL(rawBaseURL) else {
            throw KnowledgeBaseStoreError.invalidConfiguration("Confluence base URL must be a valid HTTPS URL (for example, https://your-site.atlassian.net).")
        }
        let spaceKey = rawSpaceKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let safeSpace = KnowledgeBaseCloudHTTP.validatedIdentifier(spaceKey) else {
            throw KnowledgeBaseStoreError.invalidConfiguration("Enter a valid Confluence space key.")
        }
        let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty, email.contains("@") else {
            throw KnowledgeBaseStoreError.invalidConfiguration("Enter the email address for your Confluence API token.")
        }
        return Config(baseURL: baseURL, spaceKey: safeSpace, email: email)
    }

    @concurrent
    @discardableResult
    func verifyConnection() async throws -> String {
        let cfg = try requireConfig()
        let token = try requireToken()
        let space = try await resolveSpace(config: cfg, token: token)
        return "Connected to \(space.name)"
    }

    @concurrent
    func listPages() async throws -> [KnowledgeBasePageSummary] {
        let cfg = try requireConfig()
        let token = try requireToken()
        let space = try await resolveSpace(config: cfg, token: token)

        var pages: [KnowledgeBasePageSummary] = []
        var nextURL: URL? = buildURL(base: cfg.baseURL,
                                     path: "/wiki/api/v2/spaces/\(space.id)/pages",
                                     queryItems: [
                                        URLQueryItem(name: "limit", value: "100"),
                                        URLQueryItem(name: "status", value: "current")
                                     ])

        for _ in 0..<Self.maximumPaginationSteps {
            if Task.isCancelled { throw CancellationError() }
            guard let url = nextURL else { break }
            let req = try makeRequest(url: url, method: "GET", email: cfg.email, token: token, body: nil)
            let (data, status) = try await KnowledgeBaseCloudHTTP.send(req, using: transport, serviceName: "Confluence")
            try KnowledgeBaseCloudHTTP.checkStatus(status, serviceName: "Confluence")

            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = object["results"] as? [[String: Any]] else {
                throw KnowledgeBaseStoreError.invalidResponse("Confluence returned an unreadable pages reply.")
            }
            for item in results {
                if pages.count >= Self.maximumIndexedPages { break }
                if let summary = parsePageSummary(from: item, config: cfg) {
                    pages.append(summary)
                }
            }
            if pages.count >= Self.maximumIndexedPages { break }
            if let links = object["_links"] as? [String: Any],
               let nextPath = links["next"] as? String, !nextPath.isEmpty {
                nextURL = resolveNextURL(nextPath, baseURL: cfg.baseURL)
            } else {
                nextURL = nil
            }
        }
        return pages
    }

    @concurrent
    func readPage(id: KnowledgeBasePageID, maxBytes: Int) async throws -> String? {
        guard maxBytes > 0 else { return nil }
        let cfg = try requireConfig()
        let token = try requireToken()
        guard let safeID = KnowledgeBaseCloudHTTP.validatedIdentifier(id.rawValue) else {
            throw KnowledgeBaseStoreError.invalidPath(id.rawValue)
        }

        guard let url = buildURL(base: cfg.baseURL,
                                 path: "/wiki/api/v2/pages/\(safeID)",
                                 queryItems: [URLQueryItem(name: "body-format", value: "storage")]) else {
            throw KnowledgeBaseStoreError.invalidConfiguration("Could not build Confluence page URL.")
        }
        let req = try makeRequest(url: url, method: "GET", email: cfg.email, token: token, body: nil)
        let (data, status) = try await KnowledgeBaseCloudHTTP.send(req, using: transport, serviceName: "Confluence")
        if status == 404 { return nil }
        try KnowledgeBaseCloudHTTP.checkStatus(status, serviceName: "Confluence")

        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw KnowledgeBaseStoreError.invalidResponse("Confluence returned an unreadable page reply.")
        }
        let title = (object["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let storageHTML = ((object["body"] as? [String: Any])?["storage"] as? [String: Any])?["value"] as? String ?? ""
        let bodyMarkdown = ConfluenceStorageConverter.storageHTMLToMarkdown(storageHTML)

        let combined: String
        if !title.isEmpty && !bodyMarkdown.hasPrefix("# ") {
            combined = bodyMarkdown.isEmpty ? "# \(title)" : "# \(title)\n\n\(bodyMarkdown)"
        } else {
            combined = bodyMarkdown
        }
        return KnowledgeBaseCloudHTTP.boundedUTF8(combined, maxBytes: maxBytes)
    }

    @concurrent
    func findDuplicates(meetingFolderName: String, date: Date?, title: String) async throws -> [KnowledgeBaseDuplicateMatch] {
        let cfg = try requireConfig()
        let token = try requireToken()

        let targetKey = meetingFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cql = Self.buildDuplicateCQL(spaceKey: cfg.spaceKey, meetingFolderName: targetKey, title: title)

        var candidates: [KnowledgeBasePageSummary] = []
        if let url = buildURL(base: cfg.baseURL,
                              path: "/wiki/rest/api/content/search",
                              queryItems: [
                                URLQueryItem(name: "cql", value: cql),
                                URLQueryItem(name: "limit", value: "25")
                              ]) {
            let req = try makeRequest(url: url, method: "GET", email: cfg.email, token: token, body: nil)
            let (data, status) = try await KnowledgeBaseCloudHTTP.send(req, using: transport, serviceName: "Confluence")
            if (200..<300).contains(status),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let results = object["results"] as? [[String: Any]] {
                for item in results {
                    if let summary = parseSearchResult(from: item, config: cfg, targetKey: targetKey) {
                        candidates.append(summary)
                    }
                }
            } else if status == 401 || status == 403 {
                try KnowledgeBaseCloudHTTP.checkStatus(status, serviceName: "Confluence")
            }
        }

        if candidates.isEmpty {
            candidates = try await listPages()
        }

        return LocalMarkdownKnowledgeBase.matchDuplicates(
            in: candidates,
            dedupKey: profile.effectiveDedupKey,
            meetingFolderName: meetingFolderName,
            date: date,
            title: title
        )
    }

    @concurrent
    func writePage(_ draft: KnowledgeBasePageDraft) async throws -> KnowledgeBaseWriteResult {
        guard !draft.markdown.utf8.contains(0) else {
            throw KnowledgeBaseStoreError.containsNUL
        }
        let cfg = try requireConfig()
        let token = try requireToken()

        let fallbackTitle = Self.fallbackTitle(from: draft.relativePath)
        let parsed = MarkdownFrontmatter.parse(draft.markdown, fallbackTitle: fallbackTitle)
        let pageTitle = parsed.title ?? fallbackTitle
        var storageHTML = ConfluenceStorageConverter.markdownToStorageHTML(parsed.body)
        if let dedupValue = parsed.frontmatter[profile.effectiveDedupKey], !dedupValue.isEmpty,
           !storageHTML.contains(dedupValue) {
            let escapedKey = ConfluenceStorageConverter.escapeXML(profile.effectiveDedupKey)
            let escapedVal = ConfluenceStorageConverter.escapeXML(dedupValue)
            storageHTML += "\n<p><code>\(escapedKey): \(escapedVal)</code></p>"
        }

        switch draft.mode {
        case .create:
            let space = try await resolveSpace(config: cfg, token: token)
            guard let url = buildURL(base: cfg.baseURL, path: "/wiki/api/v2/pages", queryItems: []) else {
                throw KnowledgeBaseStoreError.invalidConfiguration("Could not build Confluence create URL.")
            }
            var payload: [String: Any] = [
                "spaceId": space.id,
                "status": "current",
                "title": pageTitle,
                "body": [
                    "representation": "storage",
                    "value": storageHTML
                ]
            ]
            if let rawParent = profile.meetingsDestination?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawParent.isEmpty,
               let safeParent = KnowledgeBaseCloudHTTP.validatedIdentifier(rawParent) {
                payload["parentId"] = safeParent
            }
            let req = try makeRequest(url: url, method: "POST", email: cfg.email, token: token, body: payload)
            let (data, status) = try await KnowledgeBaseCloudHTTP.send(req, using: transport, serviceName: "Confluence")
            try KnowledgeBaseCloudHTTP.checkStatus(status, serviceName: "Confluence")

            guard let created = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let createdID = Self.stringID(created["id"]) else {
                throw KnowledgeBaseStoreError.invalidResponse("Confluence did not return a page identifier.")
            }
            let openURL = Self.webURL(from: created["_links"] as? [String: Any], baseURL: cfg.baseURL, pageID: createdID)
            return KnowledgeBaseWriteResult(id: KnowledgeBasePageID(createdID), openURL: openURL)

        case .update(let existingID):
            guard let safeID = KnowledgeBaseCloudHTTP.validatedIdentifier(existingID.rawValue) else {
                throw KnowledgeBaseStoreError.invalidPath(existingID.rawValue)
            }
            guard let pageURL = buildURL(base: cfg.baseURL, path: "/wiki/api/v2/pages/\(safeID)", queryItems: []) else {
                throw KnowledgeBaseStoreError.invalidConfiguration("Could not build Confluence page URL.")
            }
            let getReq = try makeRequest(url: pageURL, method: "GET", email: cfg.email, token: token, body: nil)
            let (existingData, existingStatus) = try await KnowledgeBaseCloudHTTP.send(getReq, using: transport, serviceName: "Confluence")
            try KnowledgeBaseCloudHTTP.checkStatus(existingStatus, serviceName: "Confluence")
            guard let existingObj = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any],
                  let versionObj = existingObj["version"] as? [String: Any],
                  let currentVersion = versionObj["number"] as? Int else {
                throw KnowledgeBaseStoreError.invalidResponse("Confluence did not return the current page version.")
            }

            let payload: [String: Any] = [
                "id": safeID,
                "status": "current",
                "title": pageTitle,
                "body": [
                    "representation": "storage",
                    "value": storageHTML
                ],
                "version": [
                    "number": currentVersion + 1,
                    "message": "Updated from Mysli"
                ]
            ]
            let putReq = try makeRequest(url: pageURL, method: "PUT", email: cfg.email, token: token, body: payload)
            let (updatedData, updatedStatus) = try await KnowledgeBaseCloudHTTP.send(putReq, using: transport, serviceName: "Confluence")
            try KnowledgeBaseCloudHTTP.checkStatus(updatedStatus, serviceName: "Confluence")

            let updatedObj = try? JSONSerialization.jsonObject(with: updatedData) as? [String: Any]
            let openURL = Self.webURL(from: updatedObj?["_links"] as? [String: Any], baseURL: cfg.baseURL, pageID: safeID)
            return KnowledgeBaseWriteResult(id: existingID, openURL: openURL)
        }
    }

    // MARK: Private Helpers

    private func requireToken() throws -> String {
        let found: String?
        do {
            found = try tokens.token(for: profile.id)
        } catch {
            throw KnowledgeBaseStoreError.missingCredentials("Could not read the Confluence token from Keychain.")
        }
        guard let found, !found.isEmpty else {
            throw KnowledgeBaseStoreError.missingCredentials("No Confluence API token is saved for \(profile.displayName).")
        }
        return found
    }

    private func resolveSpace(config: Config, token: String) async throws -> (id: String, name: String) {
        guard let url = buildURL(base: config.baseURL,
                                 path: "/wiki/api/v2/spaces",
                                 queryItems: [
                                    URLQueryItem(name: "keys", value: config.spaceKey),
                                    URLQueryItem(name: "limit", value: "1")
                                 ]) else {
            throw KnowledgeBaseStoreError.invalidConfiguration("Could not build Confluence spaces URL.")
        }
        let req = try makeRequest(url: url, method: "GET", email: config.email, token: token, body: nil)
        let (data, status) = try await KnowledgeBaseCloudHTTP.send(req, using: transport, serviceName: "Confluence")
        try KnowledgeBaseCloudHTTP.checkStatus(status, serviceName: "Confluence")

        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = object["results"] as? [[String: Any]] else {
            throw KnowledgeBaseStoreError.invalidResponse("Confluence returned an unreadable spaces reply.")
        }
        guard let first = results.first, let spaceID = Self.stringID(first["id"]) else {
            throw KnowledgeBaseStoreError.unavailable("Confluence space '\(config.spaceKey)' was not found.")
        }
        let name = (first["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (spaceID, (name?.isEmpty == false ? name! : config.spaceKey))
    }

    private func makeRequest(url: URL, method: String, email: String, token: String, body: [String: Any]?) throws -> URLRequest {
        var request = URLRequest(url: url, method: method, timeout: timeout)
        let basic = Data("\(email):\(token)".utf8).base64EncodedString()
        request.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
        }
        return request
    }

    private func buildURL(base: URL, path: String, queryItems: [URLQueryItem]) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        let prefix = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = prefix + path
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        return components.url
    }

    private func resolveNextURL(_ nextPath: String, baseURL: URL) -> URL? {
        if nextPath.lowercased().hasPrefix("https://") {
            guard let parsed = URL(string: nextPath), parsed.host == baseURL.host else { return nil }
            return parsed
        }
        let relative = nextPath.hasPrefix("/") ? nextPath : "/\(nextPath)"
        let full = relative.hasPrefix("/wiki/") ? relative : "/wiki\(relative)"
        return URL(string: full, relativeTo: baseURL)?.absoluteURL
    }

    private func parsePageSummary(from item: [String: Any], config: Config) -> KnowledgeBasePageSummary? {
        guard let pageID = Self.stringID(item["id"]) else { return nil }
        let rawTitle = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = rawTitle.isEmpty ? "Untitled" : rawTitle
        let storageHTML = ((item["body"] as? [String: Any])?["storage"] as? [String: Any])?["value"] as? String
        let markdown = storageHTML.map { ConfluenceStorageConverter.storageHTMLToMarkdown($0) } ?? ""
        let parsed = MarkdownFrontmatter.parse(markdown, fallbackTitle: title)
        var frontmatter = parsed.frontmatter
        if let dedupVal = Self.extractInlineKey(profile.effectiveDedupKey, from: markdown) {
            frontmatter[profile.effectiveDedupKey] = dedupVal
        }

        let version = item["version"] as? [String: Any]
        let modified = KnowledgeBaseCloudHTTP.parseISO8601Date(version?["createdAt"] as? String)
            ?? KnowledgeBaseCloudHTTP.parseISO8601Date(item["createdAt"] as? String)
        let openURL = Self.webURL(from: item["_links"] as? [String: Any], baseURL: config.baseURL, pageID: pageID)
        let excerpt = KnowledgeBaseContextProvider.truncateUTF8(markdown, maxBytes: 2_048)

        return KnowledgeBasePageSummary(
            id: KnowledgeBasePageID(pageID),
            knowledgeBaseID: profile.id,
            knowledgeBaseName: profile.displayName,
            title: title,
            relativePath: "\(config.spaceKey)/\(title)",
            openURL: openURL,
            headings: parsed.headings,
            tags: parsed.tags,
            frontmatter: frontmatter,
            searchableExcerpt: excerpt,
            modifiedAt: modified,
            byteCount: max(title.utf8.count, markdown.utf8.count)
        )
    }

    private func parseSearchResult(from item: [String: Any], config: Config, targetKey: String) -> KnowledgeBasePageSummary? {
        let content = (item["content"] as? [String: Any]) ?? item
        guard let pageID = Self.stringID(content["id"]) else { return nil }
        let rawTitle = (content["title"] as? String ?? item["title"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = rawTitle.isEmpty ? "Untitled" : rawTitle
        let excerpt = (item["excerpt"] as? String) ?? ""
        let plainExcerpt = ConfluenceStorageConverter.storageHTMLToMarkdown(excerpt)

        var frontmatter: [String: String] = [:]
        if !targetKey.isEmpty,
           (plainExcerpt.contains(targetKey) || title.contains(targetKey)) {
            frontmatter[profile.effectiveDedupKey] = targetKey
        }
        let links = (content["_links"] as? [String: Any]) ?? (item["_links"] as? [String: Any])
        let openURL = Self.webURL(from: links, baseURL: config.baseURL, pageID: pageID)
        let when = (item["lastModified"] as? String)
            ?? ((content["version"] as? [String: Any])?["when"] as? String)

        return KnowledgeBasePageSummary(
            id: KnowledgeBasePageID(pageID),
            knowledgeBaseID: profile.id,
            knowledgeBaseName: profile.displayName,
            title: title,
            relativePath: "\(config.spaceKey)/\(title)",
            openURL: openURL,
            headings: [],
            tags: [],
            frontmatter: frontmatter,
            searchableExcerpt: KnowledgeBaseContextProvider.truncateUTF8(plainExcerpt, maxBytes: 1_024),
            modifiedAt: KnowledgeBaseCloudHTTP.parseISO8601Date(when),
            byteCount: title.utf8.count + plainExcerpt.utf8.count
        )
    }

    static func buildDuplicateCQL(spaceKey: String, meetingFolderName: String, title: String) -> String {
        let escapedSpace = escapeCQL(spaceKey)
        var clauses: [String] = []
        let trimmedKey = meetingFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            clauses.append("text ~ \"\(escapeCQL(trimmedKey))\"")
        }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            clauses.append("title ~ \"\(escapeCQL(trimmedTitle))\"")
        }
        if clauses.isEmpty {
            return "space = \"\(escapedSpace)\" AND type = \"page\""
        }
        return "space = \"\(escapedSpace)\" AND type = \"page\" AND (\(clauses.joined(separator: " OR ")))"
    }

    private static func escapeCQL(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private static func webURL(from links: [String: Any]?, baseURL: URL, pageID: String) -> URL? {
        if let webui = links?["webui"] as? String, !webui.isEmpty {
            let trimmed = webui.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("https://") {
                if let parsed = URL(string: trimmed), parsed.host == baseURL.host {
                    return parsed
                }
            } else {
                let path = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
                let withWiki = path.hasPrefix("/wiki/") ? path : "/wiki\(path)"
                if let resolved = URL(string: withWiki, relativeTo: baseURL)?.absoluteURL,
                   resolved.scheme?.lowercased() == "https",
                   resolved.host == baseURL.host {
                    return resolved
                }
            }
        }
        return URL(string: "/wiki/pages/viewpage.action?pageId=\(pageID)", relativeTo: baseURL)?.absoluteURL
    }

    private static func stringID(_ value: Any?) -> String? {
        if let str = value as? String, !str.isEmpty { return str }
        if let num = value as? Int { return String(num) }
        return nil
    }

    private static func extractInlineKey(_ key: String, from markdown: String) -> String? {
        let prefix = "\(key):"
        for line in markdown.split(whereSeparator: \.isNewline) {
            let cleaned = line.trimmingCharacters(in: CharacterSet(charactersIn: " `*_-"))
            if cleaned.hasPrefix(prefix) {
                let value = cleaned.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    private static func fallbackTitle(from relativePath: String) -> String {
        let base = URL(fileURLWithPath: relativePath).deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? "Meeting Notes" : base
    }
}

/// Pure, deterministic converter between Confluence XHTML storage format and Markdown.
enum ConfluenceStorageConverter {
    static func storageHTMLToMarkdown(_ html: String) -> String {
        var text = html
        // Drop comments, scripts, and styles.
        text = replacing(text, pattern: #"(?s)<!--.*?-->"#, with: "")
        text = replacing(text, pattern: #"(?is)<(script|style)\b[^>]*>.*?</\1>"#, with: "")

        // Convert Confluence code macros before stripping generic tags.
        text = convertCodeMacros(text)
        // Convert Confluence task items.
        text = convertTaskItems(text)
        // Convert Confluence info/note/tip/warning callout macros.
        text = convertCalloutMacros(text)
        // Convert tables into Markdown rows.
        text = convertTables(text)
        // Convert ordered and unordered lists.
        text = convertLists(text)

        // Headings h1..h6
        for level in 1...6 {
            let hashes = String(repeating: "#", count: level)
            text = replacingMatches(text, pattern: #"(?is)<h\#(level)\b[^>]*>(.*?)</h\#(level)>"#) { groups in
                let inner = stripRemainingTags(groups[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                return inner.isEmpty ? "" : "\n\n\(hashes) \(inner)\n\n"
            }
        }

        // Blockquotes
        text = replacingMatches(text, pattern: #"(?is)<blockquote\b[^>]*>(.*?)</blockquote>"#) { groups in
            let inner = storageHTMLToMarkdown(groups[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inner.isEmpty else { return "" }
            let quoted = inner.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
            return "\n\n\(quoted)\n\n"
        }

        // Inline links
        text = replacingMatches(text, pattern: #"(?is)<a\b[^>]*href\s*=\s*"([^"]*)"[^>]*>(.*?)</a>"#) { groups in
            let href = decodeEntities(groups[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let label = stripRemainingTags(groups[2]).trimmingCharacters(in: .whitespacesAndNewlines)
            if href.isEmpty { return label }
            return "[\(label.isEmpty ? href : label)](\(href))"
        }

        // Inline formatting
        text = replacingMatches(text, pattern: #"(?is)<(strong|b)\b[^>]*>(.*?)</\1>"#) { "**\($0[2])**" }
        text = replacingMatches(text, pattern: #"(?is)<(em|i)\b[^>]*>(.*?)</\1>"#) { "*\($0[2])*" }
        text = replacingMatches(text, pattern: #"(?is)<code\b[^>]*>(.*?)</code>"#) { "`\($0[1])`" }
        text = replacingMatches(text, pattern: #"(?is)<(del|s)\b[^>]*>(.*?)</\1>"#) { "~~\($0[2])~~" }

        // Structural breaks
        text = replacing(text, pattern: #"(?is)<hr\b[^>]*/?>"#, with: "\n\n---\n\n")
        text = replacing(text, pattern: #"(?is)<br\b[^>]*/?>"#, with: "\n")
        text = replacing(text, pattern: #"(?is)</(p|div)>"#, with: "\n\n")
        text = replacing(text, pattern: #"(?is)<(p|div)\b[^>]*>"#, with: "")

        text = stripRemainingTags(text)
        text = decodeEntities(text)
        return normalizeWhitespace(text)
    }

    static func markdownToStorageHTML(_ markdown: String) -> String {
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var out: [String] = []
        var index = 0

        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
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
                let rawCode = codeLines.joined(separator: "\n").replacingOccurrences(of: "]]>", with: "]]]]><![CDATA[>")
                let langParam = language.isEmpty
                    ? ""
                    : "<ac:parameter ac:name=\"language\">\(escapeXML(language))</ac:parameter>"
                out.append("<ac:structured-macro ac:name=\"code\">\(langParam)<ac:plain-text-body><![CDATA[\(rawCode)]]></ac:plain-text-body></ac:structured-macro>")
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                out.append("<hr />")
                index += 1
                continue
            }

            if let heading = parseHeading(trimmed) {
                out.append("<h\(heading.level)>\(inlineMarkdownToHTML(heading.text))</h\(heading.level)>")
                index += 1
                continue
            }

            if trimmed.hasPrefix("- [ ] ") || trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ") {
                var taskItems: [String] = []
                var taskID = 1
                while index < lines.count {
                    let itemLine = lines[index].trimmingCharacters(in: .whitespaces)
                    if itemLine.hasPrefix("- [x] ") || itemLine.hasPrefix("- [X] ") {
                        let body = inlineMarkdownToHTML(String(itemLine.dropFirst(6)))
                        taskItems.append("<ac:task><ac:task-id>\(taskID)</ac:task-id><ac:task-status>complete</ac:task-status><ac:task-body>\(body)</ac:task-body></ac:task>")
                        taskID += 1
                        index += 1
                    } else if itemLine.hasPrefix("- [ ] ") {
                        let body = inlineMarkdownToHTML(String(itemLine.dropFirst(6)))
                        taskItems.append("<ac:task><ac:task-id>\(taskID)</ac:task-id><ac:task-status>incomplete</ac:task-status><ac:task-body>\(body)</ac:task-body></ac:task>")
                        taskID += 1
                        index += 1
                    } else {
                        break
                    }
                }
                out.append("<ac:task-list>\(taskItems.joined())</ac:task-list>")
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                var items: [String] = []
                while index < lines.count {
                    let itemLine = lines[index].trimmingCharacters(in: .whitespaces)
                    if itemLine.hasPrefix("- ") || itemLine.hasPrefix("* ") {
                        items.append("<li>\(inlineMarkdownToHTML(String(itemLine.dropFirst(2))))</li>")
                        index += 1
                    } else {
                        break
                    }
                }
                out.append("<ul>\(items.joined())</ul>")
                continue
            }

            if stripNumberedPrefix(trimmed) != nil {
                var items: [String] = []
                while index < lines.count {
                    let itemLine = lines[index].trimmingCharacters(in: .whitespaces)
                    if let body = stripNumberedPrefix(itemLine) {
                        items.append("<li>\(inlineMarkdownToHTML(body))</li>")
                        index += 1
                    } else {
                        break
                    }
                }
                out.append("<ol>\(items.joined())</ol>")
                continue
            }

            if trimmed.hasPrefix("> ") {
                var quoteLines: [String] = []
                while index < lines.count {
                    let qLine = lines[index].trimmingCharacters(in: .whitespaces)
                    if qLine.hasPrefix("> ") {
                        quoteLines.append(inlineMarkdownToHTML(String(qLine.dropFirst(2))))
                        index += 1
                    } else {
                        break
                    }
                }
                out.append("<blockquote><p>\(quoteLines.joined(separator: "<br />"))</p></blockquote>")
                continue
            }

            out.append("<p>\(inlineMarkdownToHTML(trimmed))</p>")
            index += 1
        }
        return out.joined(separator: "\n")
    }

    static func escapeXML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: Private Conversion Helpers

    private static func convertCodeMacros(_ html: String) -> String {
        let pattern = #"(?is)<ac:structured-macro\b[^>]*ac:name\s*=\s*"code"[^>]*>(.*?)</ac:structured-macro>"#
        return replacingMatches(html, pattern: pattern) { groups in
            let inner = groups[1]
            let lang = firstCapture(inner, pattern: #"(?is)<ac:parameter\b[^>]*ac:name\s*=\s*"language"[^>]*>(.*?)</ac:parameter>"#) ?? ""
            let body: String
            if let cdata = firstCapture(inner, pattern: #"(?s)<!\[CDATA\[(.*?)\]\]>"#) {
                body = cdata
            } else if let plain = firstCapture(inner, pattern: #"(?is)<ac:plain-text-body>(.*?)</ac:plain-text-body>"#) {
                body = decodeEntities(plain)
            } else {
                body = ""
            }
            return "\n\n```\(lang.trimmingCharacters(in: .whitespacesAndNewlines))\n\(body)\n```\n\n"
        }
    }

    private static func convertTaskItems(_ html: String) -> String {
        let pattern = #"(?is)<ac:task>(.*?)</ac:task>"#
        return replacingMatches(html, pattern: pattern) { groups in
            let inner = groups[1]
            let status = (firstCapture(inner, pattern: #"(?is)<ac:task-status>(.*?)</ac:task-status>"#) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let bodyRaw = firstCapture(inner, pattern: #"(?is)<ac:task-body>(.*?)</ac:task-body>"#) ?? ""
            let body = decodeEntities(stripRemainingTags(bodyRaw)).trimmingCharacters(in: .whitespacesAndNewlines)
            let mark = status == "complete" ? "x" : " "
            return "\n- [\(mark)] \(body)"
        }
    }

    private static func convertCalloutMacros(_ html: String) -> String {
        let pattern = #"(?is)<ac:structured-macro\b[^>]*ac:name\s*=\s*"(info|note|tip|warning)"[^>]*>(.*?)</ac:structured-macro>"#
        return replacingMatches(html, pattern: pattern) { groups in
            let inner = groups[2]
            let bodyRaw = firstCapture(inner, pattern: #"(?is)<ac:rich-text-body>(.*?)</ac:rich-text-body>"#) ?? inner
            let body = storageHTMLToMarkdown(bodyRaw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return "" }
            let quoted = body.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
            return "\n\n\(quoted)\n\n"
        }
    }

    private static func convertTables(_ html: String) -> String {
        let tablePattern = #"(?is)<table\b[^>]*>(.*?)</table>"#
        return replacingMatches(html, pattern: tablePattern) { groups in
            let rowMatches = allMatches(groups[1], pattern: #"(?is)<tr\b[^>]*>(.*?)</tr>"#)
            var mdRows: [String] = []
            for (rowIdx, row) in rowMatches.enumerated() {
                let cells = allMatches(row[1], pattern: #"(?is)<t[hd]\b[^>]*>(.*?)</t[hd]>"#)
                    .map { decodeEntities(stripRemainingTags($0[1])).trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: "\n", with: " ") }
                guard !cells.isEmpty else { continue }
                mdRows.append("| " + cells.joined(separator: " | ") + " |")
                if rowIdx == 0 {
                    mdRows.append("| " + cells.map { _ in "---" }.joined(separator: " | ") + " |")
                }
            }
            return mdRows.isEmpty ? "" : "\n\n" + mdRows.joined(separator: "\n") + "\n\n"
        }
    }

    private static func convertLists(_ html: String) -> String {
        var result = replacingMatches(html, pattern: #"(?is)<ol\b[^>]*>(.*?)</ol>"#) { groups in
            let items = allMatches(groups[1], pattern: #"(?is)<li\b[^>]*>(.*?)</li>"#)
            let lines = items.enumerated().map { idx, item -> String in
                let text = storageHTMLToMarkdown(item[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: " ")
                return "\(idx + 1). \(text)"
            }
            return lines.isEmpty ? "" : "\n\n" + lines.joined(separator: "\n") + "\n\n"
        }
        result = replacingMatches(result, pattern: #"(?is)<ul\b[^>]*>(.*?)</ul>"#) { groups in
            let items = allMatches(groups[1], pattern: #"(?is)<li\b[^>]*>(.*?)</li>"#)
            let lines = items.map { item -> String in
                let text = storageHTMLToMarkdown(item[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: " ")
                return "- \(text)"
            }
            return lines.isEmpty ? "" : "\n\n" + lines.joined(separator: "\n") + "\n\n"
        }
        return result
    }

    private static func inlineMarkdownToHTML(_ text: String) -> String {
        var escaped = escapeXML(text)
        escaped = replacingMatches(escaped, pattern: #"`([^`]+)`"#) { "<code>\($0[1])</code>" }
        escaped = replacingMatches(escaped, pattern: #"\*\*([^\*]+)\*\*"#) { "<strong>\($0[1])</strong>" }
        escaped = replacingMatches(escaped, pattern: #"(?<!\*)\*([^\*]+)\*(?!\*)"#) { "<em>\($0[1])</em>" }
        escaped = replacingMatches(escaped, pattern: #"~~([^~]+)~~"#) { "<del>\($0[1])</del>" }
        escaped = replacingMatches(escaped, pattern: #"\[([^\]]+)\]\((https?://[^\)]+)\)"#) {
            "<a href=\"\($0[2])\">\($0[1])</a>"
        }
        return escaped
    }

    private static func stripRemainingTags(_ text: String) -> String {
        replacing(text, pattern: #"(?s)<[^>]+>"#, with: "")
    }

    private static func decodeEntities(_ text: String) -> String {
        var result = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
        // Decode numeric decimal and hex entities.
        result = replacingMatches(result, pattern: #"&#(\d+);"#) { groups in
            guard let code = UInt32(groups[1]), let scalar = UnicodeScalar(code) else { return groups[0] }
            return String(scalar)
        }
        result = replacingMatches(result, pattern: #"&#x([0-9a-fA-F]+);"#) { groups in
            guard let code = UInt32(groups[1], radix: 16), let scalar = UnicodeScalar(code) else { return groups[0] }
            return String(scalar)
        }
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func normalizeWhitespace(_ text: String) -> String {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t")) }
        var collapsed: [String] = []
        var blankRun = 0
        for line in lines {
            if line.isEmpty {
                blankRun += 1
                if blankRun <= 1 && !collapsed.isEmpty {
                    collapsed.append("")
                }
            } else {
                blankRun = 0
                collapsed.append(line)
            }
        }
        while collapsed.last?.isEmpty == true { collapsed.removeLast() }
        return collapsed.joined(separator: "\n")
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

    private static func stripNumberedPrefix(_ line: String) -> String? {
        var idx = line.startIndex
        while idx < line.endIndex, line[idx].isNumber { idx = line.index(after: idx) }
        guard idx > line.startIndex, idx < line.endIndex, line[idx] == "." else { return nil }
        let afterDot = line.index(after: idx)
        guard afterDot < line.endIndex, line[afterDot] == " " else { return nil }
        return String(line[line.index(after: afterDot)...])
    }

    private static func replacing(_ text: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func replacingMatches(_ text: String, pattern: String, transform: ([String]) -> String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        var cursor = 0
        for match in matches {
            let range = match.range
            if range.location > cursor {
                result += ns.substring(with: NSRange(location: cursor, length: range.location - cursor))
            }
            var groups: [String] = []
            for idx in 0..<match.numberOfRanges {
                let r = match.range(at: idx)
                groups.append(r.location != NSNotFound ? ns.substring(with: r) : "")
            }
            result += transform(groups)
            cursor = range.location + range.length
        }
        if cursor < ns.length {
            result += ns.substring(from: cursor)
        }
        return result
    }

    private static func allMatches(_ text: String, pattern: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            (0..<match.numberOfRanges).map { idx in
                let r = match.range(at: idx)
                return r.location != NSNotFound ? ns.substring(with: r) : ""
            }
        }
    }

    private static func firstCapture(_ text: String, pattern: String) -> String? {
        allMatches(text, pattern: pattern).first.flatMap { $0.count > 1 ? $0[1] : nil }
    }
}
