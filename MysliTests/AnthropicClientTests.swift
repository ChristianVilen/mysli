import XCTest
@testable import Mysli

final class AnthropicClientTests: XCTestCase {
    private var transport: FakeHTTPTransport!
    private var client: AnthropicClient!

    override func setUp() {
        super.setUp()
        transport = FakeHTTPTransport()
        transport.reply(status: 200, json: #"{"content":[{"type":"text","text":"Done."}],"stop_reason":"end_turn"}"#)
        client = AnthropicClient(transport: transport)
    }

    private func summaryRequest(_ model: AnthropicModel = .haiku) -> AnthropicRequest {
        AnthropicRequest(model: model, prompt: "Summarize this.", maxTokens: 16_000, effort: .medium, timeout: .seconds(600))
    }

    private func failure(of request: AnthropicRequest? = nil) async -> Error? {
        do {
            _ = try await client.send(request ?? summaryRequest(), key: "sk-test")
            return nil
        } catch {
            return error
        }
    }

    func testASummaryRequestHasTheContractHeadersAndBody() async throws {
        _ = try await client.send(summaryRequest(), key: "sk-test")

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(headers(request),
                       ["content-type": "application/json", "x-api-key": "sk-test", "anthropic-version": "2026-10-21"])
        XCTAssertEqual(request.timeoutInterval, 600)
        XCTAssertEqual(try jsonObject(request.httpBody), try jsonObject("""
            {"model": "claude-haiku-5-5", "max_tokens": 16000, "output_config": {"effort": "medium"},
             "messages": [{"role": "user", "content": "Summarize this."}]}
            """))
    }

    func testOnlySonnetOpusAndFableAskForServerSideFallback() async throws {
        for model in AnthropicModel.allCases {
            _ = try await client.send(summaryRequest(model), key: "sk-test")

            let request = try XCTUnwrap(transport.requests.last)
            let body = try jsonObject(request.httpBody)
            XCTAssertEqual(body["model"] as? String, model.rawValue)
            let fallback = model != .haiku
            XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-beta"), fallback ? "server-side-fallback-2026-07-01" : nil,
                           model.rawValue)
            XCTAssertEqual(body["fallbacks"] as? String, fallback ? "default" : nil, model.rawValue)
        }
        XCTAssertEqual(transport.requests.map { $0.url?.absoluteString }, Array(repeating: "https://api.anthropic.com/v1/messages",
                                                                               count: AnthropicModel.allCases.count))
    }

    func testASystemTextDisabledThinkingAndAnotherEffortGoInTheBody() async throws {
        let request = AnthropicRequest(model: .haiku, system: "Clean the text.", prompt: "um hello", maxTokens: 1024,
                                       effort: .low, disablesThinking: true, timeout: .seconds(10))

        _ = try await client.send(request, key: "sk-test")

        let sent = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(sent.timeoutInterval, 10)
        XCTAssertEqual(try jsonObject(sent.httpBody), try jsonObject("""
            {"model": "claude-haiku-5-5", "max_tokens": 1024, "system": "Clean the text.",
             "output_config": {"effort": "low"}, "thinking": {"type": "disabled"},
             "messages": [{"role": "user", "content": "um hello"}]}
            """))
    }

    func testTheReplyIsTheTextOfTheTextBlocksOnly() async throws {
        transport.reply(status: 200, json: """
            {"content": [
                {"type": "thinking", "thinking": "", "signature": "x"},
                {"type": "fallback", "from": {"model": "claude-sonnet-5-5"}, "to": {"model": "claude-sonnet-5"}},
                {"type": "text", "text": "## Summary\\n"},
                {"type": "a-future-block"},
                {"type": "text", "text": "Ship Friday."}
             ],
             "stop_reason": "end_turn"}
            """)

        let text = try await client.send(summaryRequest(), key: "sk-test")

        XCTAssertEqual(text, "## Summary\nShip Friday.")
    }

    func testARefusedOrCutOffReplyFailsEvenWithText() async {
        for (stopReason, expected) in [("refusal", LLMError.refused), ("max_tokens", .truncated)] {
            transport.reply(status: 200, json: #"{"content":[{"type":"text","text":"Half of the notes"}],"stop_reason":"\#(stopReason)"}"#)

            let error = await failure()

            XCTAssertEqual(error as? LLMError, expected, stopReason)
        }
    }

    func testEachErrorStatusAndAnUnreadableReplyMapToTheirFailure() async {
        let body = #"{"type":"error","error":{"type":"invalid_request_error","message":"max_tokens: too large"}}"#
        let cases: [(Int, String, LLMError)] = [
            (401, body, .invalidKey),
            (403, body, .invalidKey),
            (429, body, .rateLimited),
            (500, body, .unavailable(status: 500)),
            (529, #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#, .unavailable(status: 529)),
            (400, body, .rejected(status: 400, message: "max_tokens: too large")),
            (404, "<html>Not found</html>", .rejected(status: 404, message: "")),
            (200, "<html>Proxy</html>", .unreadableReply),
        ]
        for (status, json, expected) in cases {
            transport.reply(status: status, json: json)

            let error = await failure()

            XCTAssertEqual(error as? LLMError, expected, "\(status)")
        }
    }

    func testANetworkErrorFailsAndACancellationStaysACancellation() async {
        let offline = URLError(.notConnectedToInternet)
        let cases: [(Error, LLMError?)] = [
            (offline, .network(offline.localizedDescription)),
            (URLError(.timedOut), .timedOut),
            (URLError(.cancelled), nil),
            (CancellationError(), nil),
        ]
        for (thrown, expected) in cases {
            transport.fail(with: thrown)

            let error = await failure()

            if let expected {
                XCTAssertEqual(error as? LLMError, expected)
            } else {
                XCTAssertTrue(error is CancellationError, "\(thrown)")
            }
        }
    }

    func testTheKeyCheckAsksForOneModelWithTheKey() async throws {
        transport.reply(status: 200, json: #"{"data":[{"id":"claude-haiku-5-5"}],"has_more":true}"#)

        try await client.checkKey("sk-test")

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/models?limit=1")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(headers(request), ["x-api-key": "sk-test", "anthropic-version": "2026-10-21"])
        XCTAssertNil(request.httpBody)

        transport.reply(status: 401, json: #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#)
        do {
            try await client.checkKey("sk-wrong")
            XCTFail("A 401 key check must fail")
        } catch {
            XCTAssertEqual(error as? LLMError, .invalidKey)
        }
    }
}
