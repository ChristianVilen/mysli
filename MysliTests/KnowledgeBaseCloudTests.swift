import Cocoa
import os
import XCTest
@testable import Mysli

/// Routes requests to a handler closure while recording every sent `URLRequest` offline.
private final class RoutingHTTPTransport: HTTPTransport {
    typealias Handler = @Sendable (URLRequest) throws -> (status: Int, json: String)

    private struct State {
        var requests: [URLRequest] = []
        var handler: Handler
    }

    private let state: OSAllocatedUnfairLock<State>

    init(_ handler: @escaping Handler) {
        self.state = OSAllocatedUnfairLock(initialState: State(handler: handler))
    }

    var requests: [URLRequest] { state.withLock { $0.requests } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let handler = state.withLock { state -> Handler in
            state.requests.append(request)
            return state.handler
        }
        let reply = try handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(reply.json.utf8), response)
    }
}

/// Counts token reads per profile ID and supports simulated Keychain lock/denial errors.
private final class CountingKBTokenStore: KnowledgeBaseTokenStoring {
    struct Locked: Error {}

    let underlying: InMemoryKnowledgeBaseTokenStore
    private let counts = OSAllocatedUnfairLock(initialState: [UUID: Int]())
    private let locked = OSAllocatedUnfairLock(initialState: false)
    private let unreadable = OSAllocatedUnfairLock(initialState: Set<UUID>())

    init(_ tokens: [UUID: String] = [:]) {
        self.underlying = InMemoryKnowledgeBaseTokenStore(tokens)
    }

    var reads: [UUID: Int] { counts.withLock { $0 } }

    func setLocked(_ isLocked: Bool) { locked.withLock { $0 = isLocked } }
    func failReads(of ids: Set<UUID>) { unreadable.withLock { $0 = ids } }

    func token(for profileID: UUID) throws -> String? {
        counts.withLock { $0[profileID, default: 0] += 1 }
        if unreadable.withLock({ $0.contains(profileID) }) { throw Locked() }
        return underlying.token(for: profileID)
    }

    func save(_ token: String, for profileID: UUID) throws {
        if locked.withLock({ $0 }) { throw Locked() }
        try underlying.save(token, for: profileID)
    }

    func remove(for profileID: UUID) throws {
        if locked.withLock({ $0 }) { throw Locked() }
        try underlying.remove(for: profileID)
    }
}

final class KnowledgeBaseCloudTests: XCTestCase {

    // MARK: Codable & Factory

    func testCodableBackwardCompatibilityAndCloudKinds() throws {
        let legacyID = UUID()
        let legacyJSON = """
            {"id":"\(legacyID.uuidString)","name":"Local Docs","kind":{"localFolder":{"path":"/tmp/docs"}},"isEnabled":true,"isDefault":true,"instructionsFiles":["SKILL.md"],"glossaryFiles":["Glossary.md"],"dedupKey":"mysli_meeting","excludeFolders":[".git"],"useForSummaryContext":false,"useForAsk":true}
            """
        let decodedLocal = try JSONDecoder().decode(KnowledgeBaseProfile.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLocal.id, legacyID)
        XCTAssertEqual(decodedLocal.kind, .localFolder(path: "/tmp/docs"))
        XCTAssertFalse(decodedLocal.kind.isCloud)

        let notion = KnowledgeBaseProfile(
            name: "Product Notion",
            kind: .notion(workspaceName: "Product", rootID: "db-1234567890"),
            useForSummaryContext: true
        )
        let confluence = KnowledgeBaseProfile(
            name: "Engineering Wiki",
            kind: .confluence(baseURL: "https://example-team.atlassian.net", spaceKey: "ENG", email: "alex@example.com")
        )

        let encoded = try JSONEncoder().encode([notion, confluence])
        let encodedText = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(encodedText.contains("token"))
        XCTAssertFalse(encodedText.contains("secret"))

        let decoded = try JSONDecoder().decode([KnowledgeBaseProfile].self, from: encoded)
        XCTAssertEqual(decoded, [notion, confluence])
        XCTAssertTrue(notion.kind.isCloud)
        XCTAssertTrue(confluence.kind.isCloud)

        let tokens = InMemoryKnowledgeBaseTokenStore()
        let transport = FakeHTTPTransport()
        XCTAssertTrue(KnowledgeBaseStoreFactory.makeStore(for: decodedLocal, tokens: tokens, transport: transport) is LocalMarkdownKnowledgeBase)
        XCTAssertTrue(KnowledgeBaseStoreFactory.makeStore(for: notion, tokens: tokens, transport: transport) is NotionKnowledgeBase)
        XCTAssertTrue(KnowledgeBaseStoreFactory.makeStore(for: confluence, tokens: tokens, transport: transport) is ConfluenceKnowledgeBase)
    }

    // MARK: Token Store Cache Semantics

    func testCachedTokenStoreReadsOnceRetriesFailedReadsAndUpdatesOnSaveOrRemove() throws {
        XCTAssertEqual(KeychainKnowledgeBaseTokenStore.service, "io.github.christianvilen.mysli.kb-tokens")

        let idA = UUID()
        let idB = UUID()
        let wrapped = CountingKBTokenStore([idA: "secret-a"])
        let cached = CachedKnowledgeBaseTokenStore(wrapped)

        // Failed read is not cached as missing and retries on next call.
        wrapped.failReads(of: [idA])
        XCTAssertNil(cached.cachedToken(for: idA))
        XCTAssertEqual(wrapped.reads, [:])
        XCTAssertThrowsError(try cached.token(for: idA))
        XCTAssertNil(cached.cachedToken(for: idA))
        XCTAssertEqual(wrapped.reads[idA], 1)

        wrapped.failReads(of: [])
        XCTAssertEqual(try cached.token(for: idA), "secret-a")
        XCTAssertEqual(try cached.token(for: idA), "secret-a")
        XCTAssertEqual(cached.cachedToken(for: idA), "secret-a")
        XCTAssertEqual(wrapped.reads[idA], 2)

        // Save writes through, trims control characters, and needs no read.
        try cached.save(" token-b \r\n", for: idB)
        XCTAssertEqual(try cached.token(for: idB), "token-b")
        XCTAssertEqual(wrapped.underlying.token(for: idB), "token-b")
        XCTAssertNil(wrapped.reads[idB])

        // Failed write preserves existing cached token in memory.
        wrapped.setLocked(true)
        XCTAssertThrowsError(try cached.save("new-a", for: idA))
        XCTAssertThrowsError(try cached.remove(for: idA))
        XCTAssertEqual(try cached.token(for: idA), "secret-a")

        // Remove clears both underlying store and memory without another read.
        wrapped.setLocked(false)
        try cached.remove(for: idA)
        XCTAssertNil(try cached.token(for: idA))
        XCTAssertNil(wrapped.underlying.token(for: idA))
        XCTAssertEqual(wrapped.reads[idA], 2)
    }

    // MARK: Notion Adapter

    func testNotionVerifyHeadersDatabaseListingAndErrors() async throws {
        let profile = KnowledgeBaseProfile(
            name: "Team Notion",
            kind: .notion(workspaceName: "Team", rootID: "db-1111")
        )
        let tokens = InMemoryKnowledgeBaseTokenStore([profile.id: "ntn_test_token"])
        let transport = RoutingHTTPTransport { request in
            let path = request.url?.path ?? ""
            if path == "/v1/users/me" {
                return (200, #"{"object":"user","name":"Bot","bot":{"workspace_name":"Demo Workspace"}}"#)
            }
            if path == "/v1/databases/db-1111" {
                return (200, #"{"object":"database","id":"db-1111"}"#)
            }
            if path == "/v1/databases/db-1111/query" {
                return (200, """
                {
                  "results": [
                    {
                      "object": "page",
                      "id": "page-1",
                      "url": "https://www.notion.so/page1",
                      "last_edited_time": "2026-12-19T10:00:00.000Z",
                      "properties": {
                        "Name": {"type": "title", "title": [{"plain_text": "Release Planning"}]},
                        "Tags": {"type": "multi_select", "multi_select": [{"name": "release"}, {"name": "q4"}]},
                        "Date": {"type": "date", "date": {"start": "2026-12-19"}},
                        "mysli_meeting": {"type": "rich_text", "rich_text": [{"plain_text": "2026-12-19_10-00"}]}
                      }
                    }
                  ],
                  "has_more": false
                }
                """)
            }
            return (404, #"{"message":"not found"}"#)
        }

        let store = NotionKnowledgeBase(profile: profile, tokens: tokens, transport: transport)
        let connected = try await store.verifyConnection()
        XCTAssertEqual(connected, "Connected to Demo Workspace")

        let firstHeaders = headers(transport.requests[0])
        XCTAssertEqual(firstHeaders["authorization"], "Bearer ntn_test_token")
        XCTAssertEqual(firstHeaders["notion-version"], "2022-06-28")
        XCTAssertEqual(transport.requests[0].url?.absoluteString, "https://api.notion.com/v1/users/me")

        let pages = try await store.listPages()
        XCTAssertEqual(pages.count, 1)
        XCTAssertEqual(pages[0].id, KnowledgeBasePageID("page-1"))
        XCTAssertEqual(pages[0].title, "Release Planning")
        XCTAssertEqual(pages[0].tags, ["release", "q4"])
        XCTAssertEqual(pages[0].frontmatter["mysli_meeting"], "2026-12-19_10-00")
        XCTAssertEqual(pages[0].openURL?.absoluteString, "https://www.notion.so/page1")

        // Exact key duplicate match and same-date+title fallback.
        let exact = try await store.findDuplicates(meetingFolderName: "2026-12-19_10-00", date: nil, title: "Other")
        XCTAssertEqual(exact.count, 1)
        XCTAssertEqual(exact[0].reason, .exactKey("2026-12-19_10-00"))

        let dateTitle = try await store.findDuplicates(meetingFolderName: "2026-12-19_15-00", date: nil, title: "Release Planning Sync")
        XCTAssertEqual(dateTitle.count, 1)
        XCTAssertEqual(dateTitle[0].reason, .sameDateAndTitle)

        // Fallback to child_page blocks when rootID is a page rather than a database, and workspace search when rootID is empty.
        let pageRootProfile = KnowledgeBaseProfile(name: "Wiki", kind: .notion(workspaceName: "Team", rootID: "page-root"))
        let workspaceOnlyProfile = KnowledgeBaseProfile(name: "All Notion", kind: .notion(workspaceName: "Team", rootID: ""))
        let fallbackTokens = InMemoryKnowledgeBaseTokenStore([
            pageRootProfile.id: "ntn_page_root",
            workspaceOnlyProfile.id: "ntn_workspace"
        ])
        let fallbackTransport = RoutingHTTPTransport { request in
            let path = request.url?.path ?? ""
            if path == "/v1/databases/page-root/query" {
                return (400, #"{"code":"validation_error","message":"Not a database"}"#)
            }
            if path == "/v1/blocks/page-root/children" {
                return (200, #"{"results":[{"id":"child-1","type":"child_page","child_page":{"title":"Onboarding Guide"}}],"has_more":false}"#)
            }
            if path == "/v1/search" {
                return (200, #"{"results":[{"object":"page","id":"search-1","url":"https://www.notion.so/search1","properties":{"title":{"type":"title","title":[{"plain_text":"Shared Handbook"}]}}}],"has_more":false}"#)
            }
            return (404, "{}")
        }
        let childPages = try await NotionKnowledgeBase(profile: pageRootProfile, tokens: fallbackTokens, transport: fallbackTransport).listPages()
        XCTAssertEqual(childPages.map(\.title), ["Onboarding Guide"])

        let searchedPages = try await NotionKnowledgeBase(profile: workspaceOnlyProfile, tokens: fallbackTokens, transport: fallbackTransport).listPages()
        XCTAssertEqual(searchedPages.map(\.title), ["Shared Handbook"])

        // 401 maps cleanly to authenticationFailed.
        let unauthorized = FakeHTTPTransport()
        unauthorized.reply(status: 401, json: #"{"message":"invalid token"}"#)
        let badStore = NotionKnowledgeBase(profile: profile, tokens: tokens, transport: unauthorized)
        do {
            _ = try await badStore.verifyConnection()
            XCTFail("Expected authenticationFailed")
        } catch let error as KnowledgeBaseStoreError {
            if case .authenticationFailed = error {} else { XCTFail("Unexpected error: \(error)") }
        }
    }

    func testNotionBlockConversionBoundedReadAndPageCreateOrAppend() async throws {
        let profile = KnowledgeBaseProfile(
            name: "Team Notion",
            kind: .notion(workspaceName: "Team", rootID: "root-page-1")
        )
        let tokens = InMemoryKnowledgeBaseTokenStore([profile.id: "ntn_secret"])
        let transport = RoutingHTTPTransport { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "GET" && path == "/v1/blocks/page-abc/children" {
                return (200, """
                {
                  "results": [
                    {"type": "heading_1", "heading_1": {"rich_text": [{"plain_text": "Overview"}]}},
                    {"type": "heading_2", "heading_2": {"rich_text": [{"plain_text": "Details"}]}},
                    {"type": "paragraph", "paragraph": {"rich_text": [
                      {"plain_text": "Ship ", "annotations": {}},
                      {"plain_text": "v2", "annotations": {"bold": true}},
                      {"plain_text": " docs", "href": "https://example.com/docs", "annotations": {}}
                    ]}},
                    {"type": "bulleted_list_item", "bulleted_list_item": {"rich_text": [{"plain_text": "Bullet item"}]}},
                    {"type": "numbered_list_item", "numbered_list_item": {"rich_text": [{"plain_text": "Step one"}]}},
                    {"type": "numbered_list_item", "numbered_list_item": {"rich_text": [{"plain_text": "Step two"}]}},
                    {"type": "to_do", "to_do": {"checked": true, "rich_text": [{"plain_text": "Done task"}]}},
                    {"type": "to_do", "to_do": {"checked": false, "rich_text": [{"plain_text": "Open task"}]}},
                    {"type": "code", "code": {"language": "swift", "rich_text": [{"plain_text": "let x = 1"}]}},
                    {"type": "quote", "quote": {"rich_text": [{"plain_text": "Key quote"}]}},
                    {"type": "callout", "callout": {"icon": {"emoji": "💡"}, "rich_text": [{"plain_text": "Remember this"}]}}
                  ],
                  "has_more": false
                }
                """)
            }
            if request.httpMethod == "POST" && path == "/v1/pages" {
                // Reject database_id first to exercise page_id fallback.
                let body = (try? jsonObject(request.httpBody)) ?? [:]
                if (body["parent"] as? NSDictionary)?["database_id"] != nil {
                    return (400, #"{"code":"validation_error","message":"Provided ID is a page"}"#)
                }
                return (200, #"{"id":"new-page-9","url":"https://www.notion.so/newpage9"}"#)
            }
            if request.httpMethod == "PATCH" && path == "/v1/blocks/existing-7/children" {
                return (200, #"{"results":[]}"#)
            }
            return (404, "{}")
        }

        let store = NotionKnowledgeBase(profile: profile, tokens: tokens, transport: transport)
        let markdown = try await store.readPage(id: KnowledgeBasePageID("page-abc"), maxBytes: 8_192)
        let text = try XCTUnwrap(markdown)
        XCTAssertTrue(text.contains("# Overview"))
        XCTAssertTrue(text.contains("## Details"))
        XCTAssertTrue(text.contains("Ship **v2**[ docs](https://example.com/docs)"))
        XCTAssertTrue(text.contains("- Bullet item"))
        XCTAssertTrue(text.contains("1. Step one"))
        XCTAssertTrue(text.contains("2. Step two"))
        XCTAssertTrue(text.contains("- [x] Done task"))
        XCTAssertTrue(text.contains("- [ ] Open task"))
        XCTAssertTrue(text.contains("```swift\nlet x = 1\n```"))
        XCTAssertTrue(text.contains("> Key quote"))
        XCTAssertTrue(text.contains("> 💡 Remember this"))

        let bounded = try await store.readPage(id: KnowledgeBasePageID("page-abc"), maxBytes: 40)
        XCTAssertLessThanOrEqual(bounded?.utf8.count ?? 0, 40)

        // Special characters in start_cursor (&, =, +) are query-encoded properly.
        let cursorTransport = RoutingHTTPTransport { request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let cursor = items.first { $0.name == "start_cursor" }?.value
            if cursor == nil {
                return (200, #"{"results":[{"type":"paragraph","paragraph":{"rich_text":[{"plain_text":"First"}]}}],"has_more":true,"next_cursor":"abc&def=1+2"}"#)
            }
            if cursor == "abc&def=1+2" {
                return (200, #"{"results":[{"type":"paragraph","paragraph":{"rich_text":[{"plain_text":"Second"}]}}],"has_more":false}"#)
            }
            return (400, "{}")
        }
        let paged = try await NotionKnowledgeBase(profile: profile, tokens: tokens, transport: cursorTransport)
            .readPage(id: KnowledgeBasePageID("page-paged"), maxBytes: 4_096)
        XCTAssertEqual(paged, "First\n\nSecond")
        XCTAssertTrue(cursorTransport.requests[1].url?.absoluteString.contains("start_cursor=abc%26def%3D1+2") == true
            || cursorTransport.requests[1].url?.absoluteString.contains("start_cursor=abc%26def%3D1%2B2") == true)

        // Create page with fallback from database_id to page_id preserves dedupKey and maps H4 to heading_3.
        let created = try await store.writePage(KnowledgeBasePageDraft(
            relativePath: "Weekly Sync.md",
            markdown: "---\ntitle: Weekly Sync\nmysli_meeting: 2026-12-19_10-00\n---\n\n#### Deep Note\n\n- Action item\n- [ ] Follow up\n",
            mode: .create
        ))
        XCTAssertEqual(created.id, KnowledgeBasePageID("new-page-9"))
        XCTAssertEqual(created.openURL?.absoluteString, "https://www.notion.so/newpage9")
        let fallbackPost = try XCTUnwrap(transport.requests.last { $0.httpMethod == "POST" })
        let fallbackJSON = try jsonObject(fallbackPost.httpBody)
        let fallbackChildren = try XCTUnwrap(fallbackJSON["children"] as? [[String: Any]])
        XCTAssertEqual(fallbackChildren.first?["type"] as? String, "heading_3")
        let fallbackBodyText = String(decoding: try XCTUnwrap(fallbackPost.httpBody), as: UTF8.self)
        XCTAssertTrue(fallbackBodyText.contains("mysli_meeting: 2026-12-19_10-00"))

        // Append blocks to existing page.
        let updated = try await store.writePage(KnowledgeBasePageDraft(
            relativePath: "Weekly Sync.md",
            markdown: "## Addendum\n\nNew detail.\n",
            mode: .update(existingID: KnowledgeBasePageID("existing-7"))
        ))
        XCTAssertEqual(updated.id, KnowledgeBasePageID("existing-7"))
        let patchRequest = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(patchRequest.httpMethod, "PATCH")
        let patchJSON = try jsonObject(patchRequest.httpBody)
        let children = try XCTUnwrap(patchJSON["children"] as? [[String: Any]])
        XCTAssertEqual(children.count, 2)
        XCTAssertEqual(children[0]["type"] as? String, "heading_2")
        XCTAssertEqual(children[1]["type"] as? String, "paragraph")
    }

    // MARK: Confluence Adapter

    func testConfluenceHTTPSValidationAndBasicAuthEndpoints() async throws {
        XCTAssertEqual(
            ConfluenceKnowledgeBase.validatedBaseURL("https://example-team.atlassian.net/wiki/")?.absoluteString,
            "https://example-team.atlassian.net"
        )
        XCTAssertNil(ConfluenceKnowledgeBase.validatedBaseURL("http://example-team.atlassian.net"))
        XCTAssertNil(ConfluenceKnowledgeBase.validatedBaseURL("file:///etc/passwd"))
        XCTAssertNil(ConfluenceKnowledgeBase.validatedBaseURL("https://user:pass@example-team.atlassian.net"))
        XCTAssertNil(ConfluenceKnowledgeBase.validatedBaseURL("https://example-team.atlassian.net?foo=bar"))
        XCTAssertNil(KnowledgeBaseCloudHTTP.validatedHTTPSURL("https://user:pass@www.notion.so/page"))

        // Same-origin URL resolver blocks protocol-relative, cross-host, cross-port, HTTP, and credentialed URLs.
        let base = try XCTUnwrap(ConfluenceKnowledgeBase.validatedBaseURL("https://example-team.atlassian.net"))
        XCTAssertEqual(
            ConfluenceKnowledgeBase.resolveSameOriginURL("/api/v2/spaces/1/pages?cursor=abc", baseURL: base)?.absoluteString,
            "https://example-team.atlassian.net/wiki/api/v2/spaces/1/pages?cursor=abc"
        )
        XCTAssertNil(ConfluenceKnowledgeBase.resolveSameOriginURL("//evil.example/wiki/api", baseURL: base))
        XCTAssertNil(ConfluenceKnowledgeBase.resolveSameOriginURL("http://example-team.atlassian.net/wiki/api", baseURL: base))
        XCTAssertNil(ConfluenceKnowledgeBase.resolveSameOriginURL("https://example-team.atlassian.net:8443/wiki/api", baseURL: base))
        XCTAssertNil(ConfluenceKnowledgeBase.resolveSameOriginURL("https://other.example.com/wiki/api", baseURL: base))
        XCTAssertNil(ConfluenceKnowledgeBase.resolveSameOriginURL("https://user:pass@example-team.atlassian.net/wiki/api", baseURL: base))

        // Rejects ':' in Confluence email (would break Basic auth) and invalid destination IDs.
        XCTAssertNotNil(ConfluenceKnowledgeBase.validateConfiguration(
            baseURL: "https://example-team.atlassian.net",
            spaceKey: "ENG",
            email: "bad:email@example.com",
            meetingsDestination: nil
        ))
        XCTAssertNotNil(ConfluenceKnowledgeBase.validateConfiguration(
            baseURL: "https://example-team.atlassian.net",
            spaceKey: "ENG",
            email: "alex@example.com",
            meetingsDestination: "../bad"
        ))

        // Storage HTML <-> Markdown preserves angle brackets and entities inside code blocks & inline code.
        let trickyHTML = #"<p>Use <code>Array&lt;String&gt;</code> and check:</p><ac:structured-macro ac:name="code"><ac:parameter ac:name="language">swift</ac:parameter><ac:plain-text-body><![CDATA[if a < b && c > d { print("<tag>&amp;") }]]></ac:plain-text-body></ac:structured-macro>"#
        let trickyMD = ConfluenceStorageConverter.storageHTMLToMarkdown(trickyHTML)
        XCTAssertTrue(trickyMD.contains("`Array<String>`"))
        XCTAssertTrue(trickyMD.contains(#"if a < b && c > d { print("<tag>&amp;") }"#))

        let inlineCodeHTML = ConfluenceStorageConverter.markdownToStorageHTML("Use `foo*bar*baz` and *italic*.")
        XCTAssertTrue(inlineCodeHTML.contains("<code>foo*bar*baz</code>"))
        XCTAssertTrue(inlineCodeHTML.contains("<em>italic</em>"))

        let profile = KnowledgeBaseProfile(
            name: "Engineering Wiki",
            kind: .confluence(baseURL: "https://example-team.atlassian.net/wiki", spaceKey: "ENG", email: "alex@example.com"),
            meetingsDestination: "parent-42"
        )
        let tokens = InMemoryKnowledgeBaseTokenStore([profile.id: "conf-api-token"])
        let transport = RoutingHTTPTransport { request in
            let url = request.url!
            let path = url.path
            if request.httpMethod == "GET" && path == "/wiki/api/v2/spaces" {
                return (200, #"{"results":[{"id":"9001","key":"ENG","name":"Engineering"}]}"#)
            }
            if request.httpMethod == "GET" && path == "/wiki/api/v2/spaces/9001/pages" {
                return (200, """
                {
                  "results": [
                    {
                      "id": "555",
                      "title": "Architecture Notes",
                      "version": {"number": 3, "createdAt": "2026-12-19T09:00:00.000Z"},
                      "_links": {"webui": "/spaces/ENG/pages/555/Architecture+Notes"}
                    }
                  ]
                }
                """)
            }
            if request.httpMethod == "GET" && path == "/wiki/api/v2/pages/555" {
                return (200, """
                {
                  "id": "555",
                  "title": "Architecture Notes",
                  "version": {"number": 3},
                  "body": {
                    "storage": {
                      "value": "<h2>Summary</h2><p>Use <strong>HTTPS</strong> &amp; <code>TLS 1.3</code>.</p><ul><li>First item</li><li>Second item</li></ul><ac:task-list><ac:task><ac:task-status>complete</ac:task-status><ac:task-body>Verify certs</ac:task-body></ac:task></ac:task-list><ac:structured-macro ac:name=\\"code\\"><ac:parameter ac:name=\\"language\\">bash</ac:parameter><ac:plain-text-body><![CDATA[echo ok]]></ac:plain-text-body></ac:structured-macro>"
                    }
                  },
                  "_links": {"webui": "/spaces/ENG/pages/555/Architecture+Notes"}
                }
                """)
            }
            if request.httpMethod == "GET" && path == "/wiki/rest/api/content/search" {
                return (200, """
                {
                  "results": [
                    {
                      "content": {
                        "id": "777",
                        "title": "2026-12-19 Weekly Sync",
                        "_links": {"webui": "/spaces/ENG/pages/777/Weekly+Sync"}
                      },
                      "excerpt": "mysli_meeting: 2026-12-19_11-00"
                    }
                  ]
                }
                """)
            }
            if request.httpMethod == "POST" && path == "/wiki/api/v2/pages" {
                return (200, #"{"id":"888","_links":{"webui":"/spaces/ENG/pages/888/New+Meeting"}}"#)
            }
            if request.httpMethod == "PUT" && path == "/wiki/api/v2/pages/555" {
                return (200, #"{"id":"555","version":{"number":4},"_links":{"webui":"/spaces/ENG/pages/555/Architecture+Notes"}}"#)
            }
            return (404, "{}")
        }

        let store = ConfluenceKnowledgeBase(profile: profile, tokens: tokens, transport: transport)
        let verified = try await store.verifyConnection()
        XCTAssertEqual(verified, "Connected to Engineering")

        let expectedAuth = "Basic " + Data("alex@example.com:conf-api-token".utf8).base64EncodedString()
        XCTAssertEqual(headers(transport.requests[0])["authorization"], expectedAuth)
        XCTAssertEqual(transport.requests[0].url?.absoluteString, "https://example-team.atlassian.net/wiki/api/v2/spaces?keys=ENG&limit=1")

        let pages = try await store.listPages()
        XCTAssertEqual(pages.count, 1)
        XCTAssertEqual(pages[0].title, "Architecture Notes")
        XCTAssertEqual(pages[0].openURL?.absoluteString, "https://example-team.atlassian.net/wiki/spaces/ENG/pages/555/Architecture+Notes")

        let readMarkdown = try await store.readPage(id: KnowledgeBasePageID("555"), maxBytes: 8_192)
        let markdown = try XCTUnwrap(readMarkdown)
        XCTAssertTrue(markdown.hasPrefix("# Architecture Notes"))
        XCTAssertTrue(markdown.contains("## Summary"))
        XCTAssertTrue(markdown.contains("Use **HTTPS** & `TLS 1.3`."))
        XCTAssertTrue(markdown.contains("- First item"))
        XCTAssertTrue(markdown.contains("- [x] Verify certs"))
        XCTAssertTrue(markdown.contains("```bash\necho ok\n```"))

        let duplicates = try await store.findDuplicates(meetingFolderName: "2026-12-19_11-00", date: nil, title: "Weekly Sync")
        XCTAssertEqual(duplicates.count, 1)
        XCTAssertEqual(duplicates[0].page.id, KnowledgeBasePageID("777"))
        XCTAssertEqual(duplicates[0].reason, .exactKey("2026-12-19_11-00"))

        let created = try await store.writePage(KnowledgeBasePageDraft(
            relativePath: "New Meeting.md",
            markdown: "---\ntitle: New Meeting\nmysli_meeting: 2026-12-19_14-00\n---\n\n## Decisions\n\n- Ship release\n",
            mode: .create
        ))
        XCTAssertEqual(created.id, KnowledgeBasePageID("888"))
        XCTAssertEqual(created.openURL?.absoluteString, "https://example-team.atlassian.net/wiki/spaces/ENG/pages/888/New+Meeting")
        let postReq = try XCTUnwrap(transport.requests.first { $0.httpMethod == "POST" })
        let postBody = try jsonObject(postReq.httpBody)
        XCTAssertEqual(postBody["spaceId"] as? String, "9001")
        XCTAssertEqual(postBody["parentId"] as? String, "parent-42")
        let storageVal = ((postBody["body"] as? NSDictionary)?["value"] as? String) ?? ""
        XCTAssertTrue(storageVal.contains("<h2>Decisions</h2>"))
        XCTAssertTrue(storageVal.contains("mysli_meeting: 2026-12-19_14-00"))

        // Update increments version from 3 -> 4.
        let updated = try await store.writePage(KnowledgeBasePageDraft(
            relativePath: "Architecture Notes.md",
            markdown: "# Architecture Notes\n\nUpdated body.\n",
            mode: .update(existingID: KnowledgeBasePageID("555"))
        ))
        XCTAssertEqual(updated.id, KnowledgeBasePageID("555"))
        let putReq = try XCTUnwrap(transport.requests.first { $0.httpMethod == "PUT" })
        let putBody = try jsonObject(putReq.httpBody)
        XCTAssertEqual((putBody["version"] as? NSDictionary)?["number"] as? Int, 4)
    }

    // MARK: Inbound Cloud Context & Ask Integration

    func testCloudKnowledgeBaseFeedsSummaryContextAndAskWithBrowserURLs() async throws {
        let profile = KnowledgeBaseProfile(
            name: "Team Notion",
            kind: .notion(workspaceName: "Team", rootID: "db-ctx"),
            glossaryFiles: ["page-glossary"],
            useForSummaryContext: true,
            useForAsk: true
        )
        let tokens = InMemoryKnowledgeBaseTokenStore([profile.id: "ntn_ctx"])
        let transport = RoutingHTTPTransport { request in
            let path = request.url?.path ?? ""
            if path == "/v1/databases/db-ctx/query" {
                return (200, """
                {
                  "results": [
                    {
                      "object": "page",
                      "id": "page-glossary",
                      "url": "https://www.notion.so/glossary",
                      "properties": {
                        "Name": {"type": "title", "title": [{"plain_text": "Glossary"}]}
                      }
                    },
                    {
                      "object": "page",
                      "id": "page-deploy",
                      "url": "https://www.notion.so/deploy",
                      "properties": {
                        "Name": {"type": "title", "title": [{"plain_text": "Deployment Checklist"}]}
                      }
                    }
                  ],
                  "has_more": false
                }
                """)
            }
            if path == "/v1/blocks/page-glossary/children" {
                return (200, #"{"results":[{"type":"bulleted_list_item","bulleted_list_item":{"rich_text":[{"plain_text":"Nimbus — internal deployment pipeline"}]}}],"has_more":false}"#)
            }
            if path == "/v1/blocks/page-deploy/children" {
                return (200, #"{"results":[{"type":"paragraph","paragraph":{"rich_text":[{"plain_text":"Run smoke checks before promoting Nimbus releases."}]}}],"has_more":false}"#)
            }
            return (404, "{}")
        }

        let maker = KnowledgeBaseStoreFactory.maker(tokens: tokens, transport: transport)
        let provider = KnowledgeBaseContextProvider(makeStore: maker)
        let context = await provider.collectContext(
            profiles: [profile],
            title: "Deployment Review",
            transcript: "We should update the deployment checklist for Nimbus.",
            typedNotes: ""
        )
        XCTAssertNotNil(context)
        XCTAssertTrue(context?.contains("Glossary") == true)
        XCTAssertTrue(context?.contains("Deployment Checklist") == true)

        let selected = await MeetingAskSelector.selectKnowledgeBasePages(
            question: "What checks run before deployment?",
            profiles: [profile],
            makeStore: maker
        )
        XCTAssertFalse(selected.documents.isEmpty)
        let deployDoc = try XCTUnwrap(selected.documents.first { $0.title == "Deployment Checklist" })
        if case .knowledgeBasePage(let kbName, _, let url) = deployDoc.target {
            XCTAssertEqual(kbName, "Team Notion")
            XCTAssertEqual(url?.absoluteString, "https://www.notion.so/deploy")
        } else {
            XCTFail("Expected knowledgeBasePage target")
        }
    }

    // MARK: Settings Cloud UI & Token Lifecycle

    @MainActor
    func testCloudEditorSheetNeverPreFillsTokenAndTestsConnectionWithoutWriting() async throws {
        let suite = "Mysli.KBCloudTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults, loginItem: InertLoginItem())

        let existingID = UUID()
        let existingProfile = KnowledgeBaseProfile(
            id: existingID,
            name: "Engineering Wiki",
            kind: .confluence(baseURL: "https://example-team.atlassian.net", spaceKey: "ENG", email: "alex@example.com")
        )
        let tokens = InMemoryKnowledgeBaseTokenStore([existingID: "saved-secret"])
        let transport = RoutingHTTPTransport { request in
            if request.url?.path == "/wiki/api/v2/spaces" {
                return (200, #"{"results":[{"id":"42","key":"ENG","name":"Engineering"}]}"#)
            }
            return (404, "{}")
        }

        // Rejects non-cloud profiles at initialization.
        XCTAssertNil(KnowledgeBaseCloudEditorSheetController(
            profile: KnowledgeBaseProfile(name: "Local", kind: .localFolder(path: "/tmp/docs")),
            isNew: false,
            tokens: tokens,
            transport: transport,
            onSave: { _ in },
            onDismiss: { _ in }
        ))

        var dismissed = false
        let editSheet = try XCTUnwrap(KnowledgeBaseCloudEditorSheetController(
            profile: existingProfile,
            isNew: false,
            tokens: tokens,
            transport: transport,
            onSave: { _ in },
            onDismiss: { _ in dismissed = true }
        ))
        await editSheet.loadTokenTask?.value

        // Never pre-fills saved token; shows saved state and Replace/Remove controls.
        XCTAssertEqual(editSheet.tokenField.stringValue, "")
        XCTAssertEqual(editSheet.tokenState, .saved)
        XCTAssertTrue(editSheet.tokenField.isHidden)
        XCTAssertFalse(editSheet.tokenStateLabel.isHidden)
        XCTAssertEqual(transport.requests.count, 0)

        // Test Connection verifies without writing preferences or mutating tokens.
        await editSheet.runTestConnection().value
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertTrue(editSheet.statusLabel.stringValue.contains("Connected to Engineering"))
        XCTAssertTrue(settings.knowledgeBases.isEmpty)

        // Replace reveals an empty secure field without displaying the saved secret.
        editSheet.replaceTokenButton.performClick(nil)
        XCTAssertFalse(editSheet.tokenField.isHidden)
        XCTAssertEqual(editSheet.tokenField.stringValue, "")

        // Bounded width and Esc dismissal.
        let sheetWindow = try XCTUnwrap(editSheet.window)
        sheetWindow.layoutIfNeeded()
        XCTAssertLessThanOrEqual(sheetWindow.frame.width, 660)
        editSheet.cancelOperation(nil)
        XCTAssertTrue(dismissed)
    }

    @MainActor
    func testCloudEditorSaveValidationAndSettingsRemovalDeletesStoredToken() async throws {
        let suite = "Mysli.KBCloudTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults, loginItem: InertLoginItem())

        let tokens = InMemoryKnowledgeBaseTokenStore()
        let newTransport = FakeHTTPTransport()
        newTransport.reply(status: 200, json: #"{"results":[{"id":"42","key":"ENG","name":"Engineering"}]}"#)
        var savedNew: KnowledgeBaseProfile?
        let newSheet = try XCTUnwrap(KnowledgeBaseCloudEditorSheetController(
            profile: KnowledgeBaseProfile(name: "", kind: .confluence(baseURL: "", spaceKey: "", email: "")),
            isNew: true,
            tokens: tokens,
            transport: newTransport,
            onSave: { savedNew = $0 },
            onDismiss: { _ in }
        ))
        newSheet.baseURLField.stringValue = "http://insecure.example.com"
        newSheet.emailField.stringValue = "alex@example.com"
        newSheet.spaceKeyField.stringValue = "ENG"
        newSheet.tokenField.stringValue = "new-token"
        await newSheet.runSave().value
        XCTAssertNil(savedNew)
        XCTAssertEqual(newTransport.requests.count, 0)
        XCTAssertTrue(newSheet.statusLabel.stringValue.contains("HTTPS"))

        // Valid HTTPS URL verifies, saves token to store, clears field, and saves profile.
        newSheet.baseURLField.stringValue = "https://example-team.atlassian.net"
        await newSheet.runSave().value
        let createdProfile = try XCTUnwrap(savedNew)
        XCTAssertEqual(newTransport.requests.count, 1)
        XCTAssertEqual(tokens.token(for: createdProfile.id), "new-token")
        XCTAssertEqual(newSheet.tokenField.stringValue, "")

        // Removing a cloud KB in Settings view deletes its stored token cleanly.
        settings.knowledgeBases = [createdProfile]
        let view = KnowledgeBasesSettingsView(
            settings: settings,
            apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            detector: InertKnowledgeBaseSetupDetector(),
            knownWordsFile: KnownWordsFile(url: { FileManager.default.temporaryDirectory.appendingPathComponent("kw-\(UUID().uuidString).md") }),
            tokens: tokens,
            transport: newTransport
        )
        let removeButton = try XCTUnwrap(
            view.controls.compactMap { $0 as? NSButton }.first { $0.title == "Remove" }
        )
        removeButton.performClick(nil)
        await view.lastTokenRemovalTask?.value

        XCTAssertTrue(settings.knowledgeBases.isEmpty)
        XCTAssertNil(tokens.token(for: createdProfile.id))
    }

    @MainActor
    func testCloudEditorRetriesUnreadableKeychainTokenOnTestConnectionAndAllowsNonCredentialRename() async throws {
        let profileID = UUID()
        let existing = KnowledgeBaseProfile(
            id: profileID,
            name: "Docs",
            kind: .notion(workspaceName: "Team", rootID: "")
        )
        let counting = CountingKBTokenStore([profileID: "ntn_saved"])
        counting.failReads(of: [profileID])
        let cached = CachedKnowledgeBaseTokenStore(counting)
        let transport = FakeHTTPTransport()
        transport.reply(status: 200, json: #"{"object":"user","bot":{"workspace_name":"Demo"}}"#)

        var saved: KnowledgeBaseProfile?
        let sheet = try XCTUnwrap(KnowledgeBaseCloudEditorSheetController(
            profile: existing,
            isNew: false,
            tokens: cached,
            transport: transport,
            onSave: { saved = $0 },
            onDismiss: { _ in }
        ))
        await sheet.loadTokenTask?.value
        XCTAssertEqual(sheet.tokenState, .unreadable)

        // Non-credential rename succeeds without blocking on Keychain or network.
        sheet.nameField.stringValue = "Renamed Docs"
        await sheet.runSave().value
        XCTAssertEqual(saved?.name, "Renamed Docs")
        XCTAssertEqual(transport.requests.count, 0)

        // Once Keychain access is granted, Test Connection retries and recovers `.saved` state.
        counting.failReads(of: [])
        await sheet.runTestConnection().value
        XCTAssertEqual(sheet.tokenState, .saved)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertTrue(sheet.statusLabel.stringValue.contains("Connected to Demo"))
    }

    @MainActor
    func testFilingSheetAdaptsLabelsAndBrowserActionsForCloudKnowledgeBase() async throws {
        let tempMeetingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mysli-kb-cloud-filing-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("2026-12-20_10-00", isDirectory: true)
        try FileManager.default.createDirectory(at: tempMeetingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempMeetingDir.deletingLastPathComponent()) }
        try "# Summary\n\nShipped cloud adapters.\n".write(
            to: tempMeetingDir.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8
        )

        let cloudProfile = KnowledgeBaseProfile(
            name: "Team Notion",
            kind: .notion(workspaceName: "Team", rootID: "db-outbound"),
            isDefault: true
        )
        let tokens = InMemoryKnowledgeBaseTokenStore([cloudProfile.id: "ntn_outbound"])
        let transport = RoutingHTTPTransport { request in
            let path = request.url?.path ?? ""
            if path == "/v1/databases/db-outbound/query" {
                return (200, #"{"results":[],"has_more":false}"#)
            }
            if request.httpMethod == "POST" && path == "/v1/pages" {
                return (200, #"{"id":"filed-99","url":"https://www.notion.so/filed99"}"#)
            }
            return (404, "{}")
        }

        var openedURL: URL?
        var savedCallbackResult: KnowledgeBaseWriteResult?
        let sheet = KnowledgeBaseFilingSheetController(
            meeting: MeetingFolder(url: tempMeetingDir),
            meetingTitle: "Cloud Adapters Sync",
            profiles: [cloudProfile],
            defaultProfile: cloudProfile,
            filer: InertKnowledgeBaseFiler(),
            callbacks: .init(
                summaryEngines: { [] },
                summaryToolTitle: { "Automatic" },
                knownWords: { KnownWordsList.empty },
                addKnownWord: { _ in },
                makeStore: KnowledgeBaseStoreFactory.maker(tokens: tokens, transport: transport),
                checkWords: { _ in },
                openURL: { openedURL = $0 },
                showInFinder: { _ in XCTFail("showInFinder must not be called for cloud URLs") },
                copy: { _ in },
                onSaved: { _, result in savedCallbackResult = result },
                onDismiss: { _ in }
            )
        )
        await sheet.preflightTask?.value

        XCTAssertEqual(sheet.pathTitleLabel.stringValue, "Target page title:")
        sheet.relativePathField.stringValue = "2026-12-20 Cloud Adapters Sync"
        sheet.markdownTextView.string = "---\nmysli_meeting: 2026-12-20_10-00\n---\n\n# Cloud Adapters Sync\n\nDone.\n"
        await sheet.saveDraft()?.value

        XCTAssertEqual(savedCallbackResult?.id, KnowledgeBasePageID("filed-99"))
        XCTAssertEqual(sheet.openSavedButton.title, "Open in Browser")
        XCTAssertTrue(sheet.openSavedButton.isEnabled)
        XCTAssertTrue(sheet.revealSavedButton.isHidden)
        XCTAssertFalse(sheet.revealSavedButton.isEnabled)

        sheet.openSavedButton.performClick(nil)
        XCTAssertEqual(openedURL?.absoluteString, "https://www.notion.so/filed99")
    }
}

private struct InertLoginItem: LoginItemManaging {
    var isEnabled: Bool { false }
    func setEnabled(_ enabled: Bool) throws {}
}
