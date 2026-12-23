import XCTest
@testable import Mysli

final class OllamaClientTests: XCTestCase {
    private let prompt = "Secret transcript"

    private func generate(_ transport: FakeOllamaTransport, model: String? = "llama3.1:8b", prompt: String? = nil) async throws -> String {
        try await OllamaClient(transport: transport).generate(prompt: prompt ?? self.prompt,
                                                              choice: OllamaChoice(port: 11500, model: model))
    }

    private func assertFails(_ transport: FakeOllamaTransport, model: String? = "llama3.1:8b", prompt: String? = nil,
                             with expected: OllamaError, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let answer = try await generate(transport, model: model, prompt: prompt)
            XCTFail("answered \(answer)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? OllamaError, expected, "\(error)", file: file, line: line)
        }
    }

    private func assertNeverSentThePrompt(_ transport: FakeOllamaTransport, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(transport.paths.contains("/api/chat"), file: file, line: line)
        for request in transport.requests {
            XCTAssertFalse(String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains(prompt), file: file, line: line)
        }
    }

    func testTheChatAsksForACompleteUncutAnswerWithOnlyTheContextThatItNeeds() async throws {
        let transport = FakeOllamaTransport(chat: FakeOllamaTransport.stream(["Ship ", "Friday."]))

        let answer = try await generate(transport)

        XCTAssertEqual(answer, "Ship Friday.")
        XCTAssertEqual(transport.requests.map { $0.url?.absoluteString }, [
            "http://127.0.0.1:11500/api/version", "http://127.0.0.1:11500/api/show", "http://127.0.0.1:11500/api/chat",
        ])
        XCTAssertEqual(transport.requests.map(\.httpMethod), ["GET", "POST", "POST"])
        XCTAssertEqual(transport.requests.map(\.timeoutInterval), [10, 10, 600])
        XCTAssertEqual(try jsonObject(transport.requests[1].httpBody), try jsonObject(#"{"model": "llama3.1:8b"}"#))
        XCTAssertEqual(try jsonObject(transport.requests[2].httpBody), try jsonObject("""
            {"model": "llama3.1:8b", "messages": [{"role": "user", "content": "Secret transcript"}],
             "stream": true, "truncate": false, "shift": false, "think": false,
             "options": {"num_ctx": 12288, "num_predict": 8192}}
            """))
    }

    func testTheContextFitsThePromptAndTheReplyInStepsUpToTheMaximumOfTheModel() {
        let cases: [(bytes: Int, maximum: Int?, expected: Int?)] = [
            (8_192, 131_072, 12_288),
            (8_193, 131_072, 16_384),
            (8_193, 13_000, 13_000),
            (8_192, 12_288, 12_288),
            (8_193, 12_288, nil),
            (10_000_000, nil, 5_009_408),
        ]
        for (bytes, maximum, expected) in cases {
            XCTAssertEqual(OllamaClient.contextLength(promptBytes: bytes, replyTokens: 8_192, maximum: maximum), expected,
                           "\(bytes) bytes, maximum \(String(describing: maximum))")
        }
    }

    func testThinkingIsOffWhenTheModelAllowsItAndOtherwiseGoesToItsOwnField() async throws {
        let cases: [(details: String, think: NSObject, replyTokens: Int)] = [
            (#""capabilities":["completion"]"#, NSNumber(value: false), 8_192),
            (#""capabilities":["completion","thinking"],"thinking":{"values":[false,true]}"#, NSNumber(value: false), 8_192),
            (#""capabilities":["completion","thinking"],"thinking":{"values":["low","medium","high"]}"#, "low" as NSString, 16_384),
            (#""capabilities":["completion","thinking"],"thinking":{"values":[true]}"#, NSNumber(value: true), 16_384),
            (#""capabilities":["completion","thinking"]"#, NSNumber(value: true), 16_384),
        ]
        for (details, think, replyTokens) in cases {
            let transport = FakeOllamaTransport(show: "{\(details)}",
                                                chat: FakeOllamaTransport.stream(["Answer"], thinking: "Private thought"))
            let answer = try await generate(transport)
            XCTAssertEqual(answer, "Answer", details)
            let body = try jsonObject(transport.requests.last?.httpBody)
            XCTAssertEqual(body["think"] as? NSObject, think, details)
            XCTAssertEqual((body["options"] as? NSDictionary)?["num_predict"] as? Int, replyTokens, details)
        }
    }

    func testAPromptOverTheMaximumOfTheModelFailsBeforeTheChat() async {
        let transport = FakeOllamaTransport(
            show: #"{"capabilities":["completion"],"model_info":{"general.architecture":"llama","llama.context_length":8192}}"#)
        await assertFails(transport, with: .promptTooLong(model: "llama3.1:8b"))
        assertNeverSentThePrompt(transport)
    }

    func testAnAnswerThatDidNotEndNormallyIsAFailure() async {
        let part = #"{"message":{"role":"assistant","content":"Ship"},"done":false}"# + "\n"
        let cases: [(chat: String, error: OllamaError)] = [
            (FakeOllamaTransport.stream(["## Summary"], doneReason: "length"), .incomplete),
            (part, .connectionLost),
            ("", .connectionLost),
            (part + #"{"error":"the model runner stopped"}"#, .rejected(status: nil, message: "the model runner stopped")),
            (FakeOllamaTransport.stream(["## Summary"], doneReason: "load"), .unreadableReply),
            (part + #"{"done":true}"#, .unreadableReply),
            (part + "not JSON", .unreadableReply),
            (FakeOllamaTransport.stream(["<think>Hmm"]), .thinkingInAnswer(model: "llama3.1:8b")),
        ]
        for (chat, error) in cases {
            await assertFails(FakeOllamaTransport(chat: chat), with: error)
        }
    }

    /// The request in `generate` asks for a context of 12,288 tokens.
    func testAFullContextIsAFailureAndMissingCountsAreNot() async throws {
        await assertFails(FakeOllamaTransport(chat: FakeOllamaTransport.stream(["Answer"], promptTokens: 12_000, replyTokens: 288)),
                          with: .incomplete)
        for (promptTokens, replyTokens) in [(12_000, 287), (12_288, 0), (0, 12_288), (0, 0)] {
            let chat = FakeOllamaTransport.stream(["Answer"], promptTokens: promptTokens, replyTokens: replyTokens)
            let answer = try await generate(FakeOllamaTransport(chat: chat))
            XCTAssertEqual(answer, "Answer", "\(promptTokens) and \(replyTokens)")
        }
    }

    func testAnAnswerStaysAsItIsWhenTheThinkingHasItsOwnField() async throws {
        let content = "We talked.</think>\n## Summary\nUse <think>."
        let answer = try await generate(FakeOllamaTransport(chat: FakeOllamaTransport.stream([content], thinking: "Hmm")))
        XCTAssertEqual(answer, content)
    }

    func testACloudModelNeverGetsThePrompt() async {
        for name in ["gpt-oss:120b-cloud", "qwen3-coder:480B-Cloud", "kimi:cloud"] {
            let transport = FakeOllamaTransport()
            await assertFails(transport, model: name, with: .cloudModel(name))
            XCTAssertTrue(transport.requests.isEmpty, name)
        }
        for show in [#"{"capabilities":["completion"],"remote_host":"https://ollama.com:443"}"#,
                     #"{"capabilities":["completion"],"remote_model":"gpt-oss:120b"}"#] {
            let transport = FakeOllamaTransport(show: show)
            await assertFails(transport, model: "my-model", with: .cloudModel("my-model"))
            XCTAssertEqual(transport.paths, ["/api/version", "/api/show"])
            assertNeverSentThePrompt(transport)
        }
        for name in ["cloud", "my-cloud:8b", "localhost:5000/team-cloud"] {
            XCTAssertFalse(OllamaChoice.isCloudName(name), name)
        }
    }

    func testAnOldVersionIsRefusedBecauseItIgnoresTheFieldsThatStopACut() async throws {
        let old = FakeOllamaTransport(version: "0.12.5")
        await assertFails(old, with: .tooOld(version: "0.12.5"))
        XCTAssertEqual(old.paths, ["/api/version"])

        let candidate = FakeOllamaTransport(version: "0.13.0-rc1", chat: FakeOllamaTransport.stream(["Answer"]))
        let answer = try await generate(candidate)
        XCTAssertEqual(answer, "Answer")
    }

    func testAnotherProgramAtThePortCountsAsNoOllamaServer() async {
        for (status, body) in [(404, "<html>"), (500, #"{"error":"no"}"#), (200, "<html>"), (200, #"{"version":"nightly"}"#)] {
            let transport = FakeOllamaTransport()
            transport.reply("/api/version", status: status, body)
            await assertFails(transport, with: .notRunning(port: 11500))
            XCTAssertEqual(transport.paths, ["/api/version"], body)
        }
        let broken = FakeOllamaTransport()
        broken.reply("/api/show", "<html>")
        await assertFails(broken, with: .unreadableReply)
    }

    func testWithoutAChosenModelNothingIsSent() async {
        let transport = FakeOllamaTransport(tags: #"{"models":[{"name":"llama3.1:8b"}]}"#)
        await assertFails(transport, model: nil, with: .noModelChosen)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testAMissingModelAServerThatDoesNotRunAndALostConnectionAreDifferentFailures() async {
        let missing = FakeOllamaTransport()
        missing.reply("/api/show", status: 404, #"{"error":"model 'llama3.1:8b' not found"}"#)
        await assertFails(missing, with: .modelMissing("llama3.1:8b"))
        assertNeverSentThePrompt(missing)

        let stopped = FakeOllamaTransport()
        stopped.fail("/api/version", with: URLError(.cannotConnectToHost))
        await assertFails(stopped, with: .notRunning(port: 11500))

        let lost = FakeOllamaTransport()
        lost.fail("/api/chat", with: URLError(.networkConnectionLost))
        await assertFails(lost, with: .connectionLost)
    }

    func testTheListHasOnlyModelsThatWriteTextOnThisMac() async throws {
        let transport = FakeOllamaTransport(tags: """
            {"models":[{"name":"llama3.1:8b","model":"llama3.1:8b"},
             {"name":"qwen3:4b","capabilities":["completion","thinking"]},
             {"name":"nomic-embed-text:latest","capabilities":["embedding"]},
             {"name":"gpt-oss:120b-cloud"},
             {"name":"my-copy","remote_host":"https://ollama.com:443"},
             {"name":"my-other-copy","remote_model":"gpt-oss:120b"}]}
            """)
        let names = try await OllamaClient(transport: transport).models(port: 11500)
        XCTAssertEqual(names, ["llama3.1:8b", "qwen3:4b"])
        XCTAssertEqual(transport.paths, ["/api/version", "/api/tags"])
    }
}
