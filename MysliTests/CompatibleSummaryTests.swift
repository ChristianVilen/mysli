import XCTest
@testable import Mysli

final class CompatibleSummaryTests: XCTestCase {
    func testOnlyAnHTTPSBaseWithoutCredentialsOrQueryCanBeSaved() {
        for url in ["http://example.org/v1", "https://user@localhost", "https://example.org?key=value",
                    "https://example.org/#part", "https://example.org/v1/chat/completions", "https://"] {
            XCTAssertNil(CompatibleModel(base: url, id: "summary"), url)
        }
        XCTAssertNil(CompatibleModel(base: "https://example.org", id: "  "))
    }

    func testSummaryKeepsTheBasePathAndTheExactModelAndPrompt() async throws {
        let transport = FakeHTTPTransport()
        transport.reply(status: 200, json: #"{"choices":[{"finish_reason":"stop","message":{"content":"Notes"}}]}"#)
        let client = LLMClients(transport: transport)
        let model = try XCTUnwrap(CompatibleModel(base: "https://example.org/api/v1/", id: "org/summary"))
        let key = try model.credential("test")
        let prompt = String(repeating: "회의 🐑 日本語\n", count: 200)
        let notes = try await client.summary(prompt: prompt, model: .compatible(model), key: key, timeout: .seconds(50))
        XCTAssertEqual(notes, "Notes")
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://example.org/api/v1/chat/completions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test")
        let data = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "org/summary")
        XCTAssertEqual(body["messages"] as? [[String: String]], [["role": "user", "content": prompt]])
    }

    func testChangingEvenThePathRequiresANewKey() async throws {
        let transport = FakeHTTPTransport()
        let client = LLMClients(transport: transport)
        let first = try XCTUnwrap(CompatibleModel(base: "https://example.org/a", id: "a"))
        let key = try first.credential("test")
        for base in ["https://example.org/b", "https://other.example.org/a"] {
            let next = try XCTUnwrap(CompatibleModel(base: base, id: "a"))
            do {
                _ = try await client.summary(prompt: "Notes", model: .compatible(next), key: key, timeout: .seconds(50))
                XCTFail("The saved key belongs to another server.")
            } catch LLMError.invalidKey {}
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testRefusalAndIncompleteRepliesNeverBecomeNotes() async throws {
        let transport = FakeHTTPTransport()
        let model = try XCTUnwrap(CompatibleModel(base: "https://example.org", id: "test"))
        let cases: [(String, LLMError)] = [("length", .truncated), ("content_filter", .refused),
                                           ("tool_calls", .unreadableReply)]
        for (reason, expected) in cases {
            transport.reply(status: 200, json: #"{"choices":[{"finish_reason":"\#(reason)","message":{"content":"partial"}}]}"#)
            do {
                _ = try await LLMClients(transport: transport).summary(
                    prompt: "Notes", model: .compatible(model), key: model.credential("test"), timeout: .seconds(50))
                XCTFail("Expected an error.")
            } catch let error as LLMError {
                XCTAssertEqual(error, expected)
            }
        }
    }
}

extension CompatibleSummaryTests {
    @MainActor
    func testSavingRejectingAndRemovingAConnection() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        let transport = FakeHTTPTransport()
        let store = InMemoryAPIKeyStore()
        let keys = APIKeys(store: store, check: APIKeyEntry.providerCheck(transport: transport))
        await keys.load()
        let view = CompatibleSettingsView(settings: settings, keys: keys)
        XCTAssertTrue(transport.requests.isEmpty)
        view.base.stringValue = "https://example.org/v1"
        view.model.stringValue = "summary"
        view.key.stringValue = "test"
        transport.reply(status: 200, json: #"{"data":[]}"#)
        await view.saveConnection()
        XCTAssertEqual(transport.requests.first?.url?.absoluteString, "https://example.org/v1/models")
        XCTAssertEqual(transport.requests.first?.httpMethod, "GET")
        XCTAssertNil(transport.requests.first?.httpBody)
        XCTAssertTrue(view.key.stringValue.isEmpty)
        XCTAssertEqual(defaults.stringArray(forKey: "compatibleSummary"), ["https://example.org/v1", "summary"])
        let old = try XCTUnwrap(store.key(for: .compatible))
        let saved = try XCTUnwrap(settings.compatibleModel)
        XCTAssertEqual(settings.summaryTool, .automatic)
        XCTAssertEqual(settings.summaryEngines, [.cli(.antigravity), .cli(.claude)])
        settings.summaryTool = .compatible
        XCTAssertEqual(settings.summaryEngines, [.api(.compatible(saved))])
        XCTAssertNil(settings.summaryTool.matchingPolishTool)

        view.base.stringValue = "https://new.example.org/v1"
        view.key.stringValue = "different"
        transport.reply(status: 401, json: "{}")
        await view.saveConnection()
        XCTAssertEqual(settings.compatibleModel, saved)
        XCTAssertEqual(store.key(for: .compatible), old)
        await view.removeConnection()
        XCTAssertNil(settings.compatibleModel)
        XCTAssertNil(store.key(for: .compatible))
        XCTAssertEqual(settings.summaryTool, .compatible)
    }

    func testKeyCheckAndSummaryErrorsOmitTheBody() async throws {
        let transport = FakeHTTPTransport()
        let client = LLMClients(transport: transport)
        let model = try XCTUnwrap(CompatibleModel(base: "https://example.org", id: "a"))
        let key = try model.credential("test")
        for (status, expected) in [(401, LLMError.invalidKey), (429, .rateLimited), (503, .unavailable(status: 503))] {
            transport.reply(status: status, json: #"{"error":{"message":"do not repeat"}}"#)
            do {
                try await client.checkKey(key, for: .compatible)
                XCTFail("Expected an error.")
            } catch let error as LLMError {
                XCTAssertEqual(error, expected)
            }
        }
        transport.fail(with: URLError(.timedOut))
        do {
            _ = try await client.summary(prompt: "Notes", model: .compatible(model), key: key, timeout: .seconds(1))
            XCTFail("Expected a timeout.")
        } catch LLMError.timedOut {}
    }
}
