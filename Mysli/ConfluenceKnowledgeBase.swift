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

    static func validateConfiguration(baseURL: String,
                                      spaceKey: String,
                                      email: String,
                                      meetingsDestination: String?) -> String? {
        guard validatedBaseURL(baseURL) != nil else {
            return "Confluence site URL must be a valid HTTPS URL (for example, https://your-site.atlassian.net)."
        }
        guard KnowledgeBaseCloudHTTP.validatedIdentifier(spaceKey) != nil else {
            return "Enter a valid Confluence space key (for example, DOCS)."
        }
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbiddenEmailChars = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: ":"))
        guard !trimmedEmail.isEmpty, trimmedEmail.contains("@"),
              trimmedEmail.rangeOfCharacter(from: forbiddenEmailChars) == nil else {
            return "Enter a valid email address for your Confluence API token."
        }
        let trimmedDest = meetingsDestination?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedDest.isEmpty && KnowledgeBaseCloudHTTP.validatedIdentifier(trimmedDest) == nil {
            return "Meetings destination ID contains invalid characters."
        }
        return nil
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
        if let error = Self.validateConfiguration(baseURL: rawBaseURL,
                                                  spaceKey: rawSpaceKey,
                                                  email: rawEmail,
                                                  meetingsDestination: nil) {
            throw KnowledgeBaseStoreError.invalidConfiguration(error)
        }
        guard let baseURL = Self.validatedBaseURL(rawBaseURL),
              let safeSpace = KnowledgeBaseCloudHTTP.validatedIdentifier(rawSpaceKey) else {
            throw KnowledgeBaseStoreError.invalidConfiguration("Invalid Confluence configuration.")
        }
        return Config(baseURL: baseURL, spaceKey: safeSpace, email: rawEmail.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @concurrent
    @discardableResult
    func verifyConnection() async throws -> String {
        let cfg = try requireConfig()
        let token = try KnowledgeBaseCloudHTTP.requireToken(for: profile, from: tokens, serviceName: "Confluence")
        let space = try await resolveSpace(config: cfg, token: token)
        return "Connected to \(space.name)"
    }

    @concurrent
    func listPages() async throws -> [KnowledgeBasePageSummary] {
        let cfg = try requireConfig()
        let token = try KnowledgeBaseCloudHTTP.requireToken(for: profile, from: tokens, serviceName: "Confluence")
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

            let object = try KnowledgeBaseCloudHTTP.decodeJSONObject(data, serviceName: "Confluence", context: "pages")
            guard let results = object["results"] as? [[String: Any]] else {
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
                nextURL = Self.resolveSameOriginURL(nextPath, baseURL: cfg.baseURL)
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
        let token = try KnowledgeBaseCloudHTTP.requireToken(for: profile, from: tokens, serviceName: "Confluence")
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

        let object = try KnowledgeBaseCloudHTTP.decodeJSONObject(data, serviceName: "Confluence", context: "page")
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
        let token = try KnowledgeBaseCloudHTTP.requireToken(for: profile, from: tokens, serviceName: "Confluence")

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
        let token = try KnowledgeBaseCloudHTTP.requireToken(for: profile, from: tokens, serviceName: "Confluence")

        let fallbackTitle = KnowledgeBaseCloudHTTP.fallbackTitle(from: draft.relativePath)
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

            let created = try KnowledgeBaseCloudHTTP.decodeJSONObject(data, serviceName: "Confluence", context: "create page")
            guard let createdID = Self.stringID(created["id"]) else {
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
            let existingObj = try KnowledgeBaseCloudHTTP.decodeJSONObject(existingData, serviceName: "Confluence", context: "page")
            guard let versionObj = existingObj["version"] as? [String: Any],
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

    // MARK: URL & Parsing Helpers

    /// Resolves a relative or absolute Confluence link and verifies it stays on the exact HTTPS
    /// origin (scheme, host, port, and no embedded credentials) before sending Basic auth or opening.
    static func resolveSameOriginURL(_ raw: String, baseURL: URL) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("//") else { return nil }

        let candidate: URL?
        if trimmed.contains("://") {
            candidate = URL(string: trimmed)
        } else {
            let path = trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
            let withWiki = path.hasPrefix("/wiki/") ? path : "/wiki\(path)"
            candidate = URL(string: withWiki, relativeTo: baseURL)?.absoluteURL
        }
        guard let url = candidate,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == baseURL.host?.lowercased(),
              components.port == baseURL.port,
              components.user == nil, components.password == nil else {
            return nil
        }
        return components.url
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

        let object = try KnowledgeBaseCloudHTTP.decodeJSONObject(data, serviceName: "Confluence", context: "spaces")
        guard let results = object["results"] as? [[String: Any]] else {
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
        if let webui = links?["webui"] as? String,
           let resolved = resolveSameOriginURL(webui, baseURL: baseURL) {
            return resolved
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
}
