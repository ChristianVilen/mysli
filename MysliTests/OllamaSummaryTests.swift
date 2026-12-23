import os
import XCTest
@testable import Mysli

final class OllamaSummaryTests: XCTestCase {
    private let choice = OllamaChoice(port: 11434, model: "llama3.1:8b")
    private let transcript = "**[00:00:01] Them:** Let's ship on Friday"
    private var engine: SummaryEngine { .ollama(choice) }

    private func summarize(_ transport: HTTPTransport, runner: FakeCommandRunner = FakeCommandRunner(),
                           waitToRetry: @escaping @Sendable () async throws -> Void = {}) async -> SummaryResult {
        await Summarizer(runner: runner, keys: InMemoryAPIKeyStore([.anthropic: "sk-test"]), transport: transport,
                         shellPaths: .inert, home: URL(fileURLWithPath: "/Users/test"), isExecutable: { _ in true },
                         waitToRetry: waitToRetry)
            .summarize(transcript: transcript, knownWords: .none, engines: [engine])
    }

    func testOllamaRunsOnlyWhenItIsTheChosenToolAndThenAlone() {
        let model: (LLMProvider) -> LLMModel = LLMModel.summaryDefault
        for tool in SummaryTool.allCases {
            for engines in [tool.engines(model: model, ollama: choice), tool.backgroundEngines(model: model, ollama: choice)] {
                if tool == .ollama { XCTAssertEqual(engines, [engine]) } else { XCTAssertFalse(engines.contains(engine), tool.rawValue) }
            }
        }
        XCTAssertNil(SummaryTool.ollama.matchingPolishTool)
    }

    func testTheSummaryAndTheOtherFeaturesUseTheChosenModel() async throws {
        let transport = FakeOllamaTransport(chat: FakeOllamaTransport.stream([defaultNotes]))

        let result = await summarize(transport)
        let answer = await Summarizer(keys: InMemoryAPIKeyStore(), transport: transport, shellPaths: .inert)
            .answerQuestion(prompt: "When do we ship?", engines: [engine], feature: .ask, parse: { $0 })

        XCTAssertEqual(result, .written(markdown: defaultNotes, suspects: [], by: engine, after: []))
        XCTAssertEqual(answer, .answered(defaultNotes))
        let chats = try transport.requests.filter { $0.url?.path == "/api/chat" }.map { try jsonObject($0.httpBody) }
        XCTAssertEqual(chats.map { $0["model"] as? String }, ["llama3.1:8b", "llama3.1:8b"])
        XCTAssertEqual(chats.map { ($0["messages"] as? [NSDictionary])?.first?["content"] as? String },
                       [SummaryPrompt.make(transcript: transcript, knownWords: .none), "When do we ship?"])
    }

    /// The text of the MLX runner with status 400 was seen in a real run of 0.40.25 on 2026-12-23. The others are
    /// from the source of Ollama 0.12.6, the source of 2026-12-23, and llama-server.
    func testEveryWayThatOllamaRefusesALongPromptTellsTheUserThatTheTextIsTooLong() async {
        let refusals: [(status: Int, body: String)] = [
            (400, #"{"error":"the input length exceeds the context length"}"#),
            (400, #"{"error":"the prompt is longer than the context length currently available to the model; shorten the prompt"}"#),
            (400, #"{"error":"request (9000 tokens) exceeds the available context size (8192 tokens), try increasing it"}"#),
            (400, #"{"error":"input length (1049599 tokens) exceeds the model's maximum context length (1048576 tokens)"}"#),
            (500, #"{"error":"input length (9000 tokens) exceeds the model's maximum context length (8192 tokens)"}"#),
            (200, #"{"error":"the input length exceeds the context length"}"#),
        ]
        let expected = [SummaryFailure(engine: engine, reason: .ollama(.promptTooLong(model: "llama3.1:8b")))]
        for (status, body) in refusals {
            let transport = FakeOllamaTransport()
            transport.reply("/api/chat", status: status, body)
            let result = await summarize(transport)
            XCTAssertEqual(result, .failed(expected), body)
        }
        XCTAssertEqual(expected.first?.description,
                       "This text is too long for the Ollama model llama3.1:8b. Choose a model with a larger context, "
                           + "or another summary tool, in Settings → AI, then try again.")
        XCTAssertEqual(expected.shortReason, "This text is too long for the Ollama model llama3.1:8b")
    }

    func testAFailedOllamaTriesNothingElseAndNotAgain() async {
        let errors: [(Error, SummaryFailure.Reason)] = [
            (URLError(.networkConnectionLost), .ollama(.connectionLost)),
            (URLError(.timedOut), .timedOut),
        ]
        for (error, reason) in errors {
            let transport = FakeOllamaTransport()
            transport.fail("/api/chat", with: error)
            let runner = FakeCommandRunner()
            let waits = OSAllocatedUnfairLock(initialState: 0)

            let result = await summarize(transport, runner: runner, waitToRetry: { waits.withLock { $0 += 1 } })

            XCTAssertEqual(result, .failed([SummaryFailure(engine: engine, reason: reason)]))
            XCTAssertEqual(transport.paths, ["/api/version", "/api/show", "/api/chat"])
            XCTAssertEqual(waits.withLock { $0 }, 0)
            XCTAssertTrue(runner.calls.isEmpty)
        }
    }

    func testACancelledRequestIsNoFailure() async {
        let transport = HangingHTTPTransport()
        let task = Task { await summarize(transport) }
        await transport.waitForRequest()
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result, .cancelled)
    }

    func testTheNextStepSaysWhatToDoBeforeANewTry() {
        let needsAction: [OllamaError] = [.notRunning(port: 11434), .tooOld(version: "0.9.0"), .noModelChosen,
                                          .modelMissing("m"), .cloudModel("m"), .promptTooLong(model: "m"),
                                          .thinkingInAnswer(model: "m")]
        for error in needsAction {
            guard case .doFirst = [SummaryFailure(engine: engine, reason: .ollama(error))].nextStep else {
                XCTFail(error.kind)
                continue
            }
        }
        XCTAssertEqual([SummaryFailure(engine: engine, reason: .ollama(.connectionLost))].nextStep, .retry)
        XCTAssertEqual(SummaryFailure(engine: engine, reason: .ollama(.notRunning(port: 11434))).description,
                       "No Ollama server answers at port 11434 on this Mac. Open Ollama, or check its port, then try again.")
    }

    func testTheLogHidesTheModelNameAndTheTextOfTheServer() {
        let errors: [OllamaError] = [.promptTooLong(model: "secret"), .modelMissing("secret"), .cloudModel("secret"),
                                     .tooOld(version: "secret"), .thinkingInAnswer(model: "secret"),
                                     .rejected(status: 500, message: "secret"), .rejected(status: nil, message: "secret")]
        for error in errors {
            let text = SummaryFailure(engine: engine, reason: .ollama(error)).logMessage.text
            XCTAssertFalse(text.contains("secret"), text)
            XCTAssertTrue(text.contains(error.kind), text)
        }
        XCTAssertFalse(engine.logLabel.contains("llama3.1"))
    }
}
