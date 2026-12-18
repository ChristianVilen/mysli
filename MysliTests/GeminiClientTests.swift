import XCTest
@testable import Mysli

final class GeminiClientTests: XCTestCase {
    private var transport: FakeHTTPTransport!
    private var client: GeminiClient!

    override func setUp() {
        super.setUp()
        transport = FakeHTTPTransport()
        transport.reply(status: 200, json: reply(parts: #"[{"text": "Done."}]"#))
        client = GeminiClient(transport: transport)
    }

    private func reply(parts: String, finishReason: String = "STOP") -> String {
        #"{"candidates": [{"content": {"role": "model", "parts": \#(parts)}, "finishReason": "\#(finishReason)"}]}"#
    }

    private func failure() async -> Error? {
        do {
            _ = try await client.send(GeminiRequest(model: .hydrogen, prompt: "Summarize this.", timeout: .seconds(600)), key: "AIza-test")
            return nil
        } catch {
            return error
        }
    }

    func testARequestHasTheContractHeadersAndBodyAndNoKeyInTheURL() async throws {
        for model in GeminiModel.allCases {
            _ = try await client.send(GeminiRequest(model: model, prompt: "Summarize this.", timeout: .seconds(600)), key: "AIza-test")

            let request = try XCTUnwrap(transport.requests.last)
            XCTAssertEqual(request.url?.absoluteString,
                           "https://generativelanguage.googleapis.com/v1beta/models/\(model.rawValue):generateContent")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(headers(request), ["content-type": "application/json", "x-goog-api-key": "AIza-test"])
            XCTAssertEqual(request.timeoutInterval, 600)
            XCTAssertEqual(try jsonObject(request.httpBody),
                           try jsonObject(#"{"contents": [{"role": "user", "parts": [{"text": "Summarize this."}]}]}"#))
        }
    }

    func testTheReplyIsTheTextOfThePartsThatAreNotThoughts() async throws {
        transport.reply(status: 200, json: reply(parts: """
            [{"text": "Planning the notes.", "thought": true}, {"text": "## Summary\\n"},
             {"text": "Ship Friday.", "thought": false}, {"functionCall": {"name": "x"}}]
            """))

        let text = try await client.send(GeminiRequest(model: .hydrogen, prompt: "Summarize this.", timeout: .seconds(600)),
                                         key: "AIza-test")

        XCTAssertEqual(text, "## Summary\nShip Friday.")
    }

    func testOnlyAStoppedCandidateIsAReply() async {
        let text = #"[{"text": "Half of the notes"}]"#
        let cases: [(String, LLMError)] = [
            (reply(parts: text, finishReason: "MAX_TOKENS"), .truncated),
            (reply(parts: text, finishReason: "SAFETY"), .refused),
            (reply(parts: text, finishReason: "RECITATION"), .refused),
            (#"{"candidates": []}"#, .refused),
            (#"{"promptFeedback": {"blockReason": "SAFETY"}}"#, .refused),
            (#"{"candidates": [{"content": {"parts": \#(text)}, "finishReason": "STOP"}], "promptFeedback": {"blockReason": "OTHER"}}"#,
             .refused),
            ("<html>Proxy</html>", .unreadableReply),
        ]
        for (json, expected) in cases {
            transport.reply(status: 200, json: json)

            let error = await failure()

            XCTAssertEqual(error as? LLMError, expected, json)
        }
    }

    func testEachErrorStatusMapsToItsFailure() async {
        func body(_ code: Int, _ message: String, _ status: String, details: String = "[]") -> String {
            #"{"error": {"code": \#(code), "message": "\#(message)", "status": "\#(status)", "details": \#(details)}}"#
        }
        let invalidKeyDetails = #"[{"@type": "type.googleapis.com/google.rpc.ErrorInfo", "reason": "API_KEY_INVALID", "domain": "googleapis.com"}]"#
        let expiredKeyDetails = #"[{"@type": "type.googleapis.com/google.rpc.ErrorInfo", "reason": "API_KEY_EXPIRED", "domain": "googleapis.com"}]"#
        let cases: [(Int, String, LLMError)] = [
            (401, body(401, "Unauthorized", "UNAUTHENTICATED"), .invalidKey),
            (403, body(403, "Permission denied", "PERMISSION_DENIED"), .invalidKey),
            (400, body(400, "API key not valid. Please pass a valid API key.", "INVALID_ARGUMENT"), .invalidKey),
            (400, body(400, "Bad key", "INVALID_ARGUMENT", details: invalidKeyDetails), .invalidKey),
            (400, body(400, "API key expired. Please renew the API key.", "INVALID_ARGUMENT"), .invalidKey),
            (400, body(400, "Key problem", "INVALID_ARGUMENT", details: expiredKeyDetails), .invalidKey),
            (400, body(400, "Request contains an invalid argument.", "INVALID_ARGUMENT"),
             .rejected(status: 400, message: "Request contains an invalid argument.")),
            (404, body(404, "models/gemini-x is not found", "NOT_FOUND"), .rejected(status: 404, message: "models/gemini-x is not found")),
            (429, body(429, "Resource has been exhausted", "RESOURCE_EXHAUSTED"), .rateLimited),
            (503, body(503, "The model is overloaded.", "UNAVAILABLE"), .unavailable(status: 503)),
        ]
        for (status, json, expected) in cases {
            transport.reply(status: status, json: json)

            let error = await failure()

            XCTAssertEqual(error as? LLMError, expected, json)
        }
    }

    func testSystemInstructionAndMaxOutputTokensAreEncodedAndSummarySetsSixteenThousandTokens() async throws {
        _ = try await client.send(
            GeminiRequest(model: .flashLite, system: "Clean only.", prompt: "hello", maxOutputTokens: 4096, timeout: .seconds(15)),
            key: "AIza-test"
        )

        let direct = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(direct.timeoutInterval, 15)
        XCTAssertEqual(try jsonObject(direct.httpBody), try jsonObject("""
            {"systemInstruction": {"parts": [{"text": "Clean only."}]},
             "contents": [{"role": "user", "parts": [{"text": "hello"}]}],
             "generationConfig": {"maxOutputTokens": 4096}}
            """))

        let clients = LLMClients(transport: transport)
        let summary = try await clients.summary(prompt: "Summarize.", model: .google(.hydrogen), key: "AIza-test", timeout: .seconds(300))
        XCTAssertEqual(summary, "Done.")
        let summaryRequest = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(summaryRequest.timeoutInterval, 300)
        XCTAssertEqual(try jsonObject(summaryRequest.httpBody), try jsonObject("""
            {"contents": [{"role": "user", "parts": [{"text": "Summarize."}]}],
             "generationConfig": {"maxOutputTokens": 16000}}
            """))
    }

    func testNetworkAndTimeoutErrorsMapToLLMErrorWhileCancellationStaysCancellation() async {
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

    func testTheKeyCheckAsksForOneModelWithTheKeyInAHeader() async throws {
        transport.reply(status: 200, json: #"{"models": [{"name": "models/gemini-4-hydrogen"}], "nextPageToken": "x"}"#)

        try await client.checkKey("AIza-test")

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(headers(request), ["x-goog-api-key": "AIza-test"])
    }
}
