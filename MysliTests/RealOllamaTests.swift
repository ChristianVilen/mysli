import os
import XCTest
@testable import Mysli

// TEST_RUNNER_MYSLI_OLLAMA_PORT=11434 TEST_RUNNER_MYSLI_OLLAMA_MODEL=<model> xcodebuild -project Mysli.xcodeproj -scheme Mysli test -only-testing:MysliTests/RealOllamaTests
// It talks to the Ollama server on this Mac and sends only made-up text.
final class RealOllamaTests: XCTestCase {
    private var choice: OllamaChoice!
    private var model: String!
    private let transport = RecordingTransport()

    override func setUpWithError() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let port = environment["MYSLI_OLLAMA_PORT"].flatMap(Int.init),
              let name = environment["MYSLI_OLLAMA_MODEL"], !name.isEmpty else {
            throw XCTSkip("Opt-in: needs a real Ollama server and an installed model.")
        }
        model = name
        choice = OllamaChoice(port: port, model: name)
    }

    func testTheListHasTheInstalledModel() async throws {
        let models = try await OllamaClient(transport: transport).models(port: choice.port)

        print("Ollama models: \(models)")
        XCTAssertTrue(models.contains(model), "\(models)")
    }

    func testAMadeUpMeetingGetsACompleteSummaryWithoutThinking() async throws {
        let engine = SummaryEngine.ollama(choice)
        let summarizer = Summarizer(keys: InMemoryAPIKeyStore(), transport: transport, shellPaths: .inert)
        let clock = ContinuousClock()
        let start = clock.now

        let result = await summarizer.summarize(transcript: Self.meeting, knownWords: .none, engines: [engine])

        print("Ollama summary took \(clock.now - start)")
        guard case .written(let markdown, _, let by, let after) = result else {
            return XCTFail("No summary: \(result)")
        }
        print("Ollama summary:\n\(markdown)")
        XCTAssertEqual(by, engine)
        XCTAssertEqual(after, [])
        for marker in ["<think>", "</think>", "[THINK]", "[/THINK]"] {
            XCTAssertFalse(markdown.contains(marker), marker)
        }

        let chat = try XCTUnwrap(transport.replies(to: "/api/chat").last)
        let think = try jsonObject(chat.request)["think"]
        let lines = try chat.body.split(separator: UInt8(ascii: "\n")).map { try jsonObject(Data($0)) }
        let last = try XCTUnwrap(lines.last)
        print("Ollama think: \(String(describing: think)), last line: \(last)")
        if think as? Bool == false {
            let thoughts = lines.compactMap { ($0["message"] as? NSDictionary)?["thinking"] as? String }
            XCTAssertEqual(thoughts.filter { !$0.isEmpty }, [])
        }
        XCTAssertEqual(last["done_reason"] as? String, "stop")
        XCTAssertNotNil(last["prompt_eval_count"] as? Int)
        XCTAssertNotNil(last["eval_count"] as? Int)
    }

    func testAPromptOverTheRealMaximumIsRefusedByTheServer() async throws {
        var show = URLRequest(url: OllamaChoice.url(port: choice.port, path: "/api/show"), method: "POST",
                              timeout: OllamaClient.lookupTimeout)
        show.httpBody = try JSONEncoder().encode(["model": model])
        let (shown, _) = try await transport.send(show)
        let info = try XCTUnwrap(try jsonObject(shown)["model_info"] as? NSDictionary)
        let key = try XCTUnwrap(info.allKeys.compactMap { $0 as? String }.first { $0.hasSuffix(".context_length") })
        let maximum = try XCTUnwrap(info[key] as? Int)
        print("Ollama context length of the model: \(maximum)")

        // Digits, because many models read each digit as one token. So a prompt can pass the estimate of the
        // client, which is 2 bytes for each token, and still not fit.
        let client = OllamaClient(transport: transport)
        _ = try await client.generate(prompt: Self.digits(2_000) + "\nAnswer with OK.", choice: choice)
        let probe = try XCTUnwrap(transport.replies(to: "/api/chat").last)
        let probeLine = try XCTUnwrap(probe.body.split(separator: UInt8(ascii: "\n")).last)
        let read = try XCTUnwrap(try jsonObject(Data(probeLine))["prompt_eval_count"] as? Int)
        print("Ollama read 2,000 digits as \(read) tokens")
        if read < 2_000 {
            throw XCTSkip("This model reads more than one digit as one token, so the prompt could fit and run for a long time.")
        }

        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await client.generate(prompt: Self.digits(maximum + 1_000), choice: choice)
            XCTFail("The server did not refuse the prompt")
        } catch {
            XCTAssertEqual(error as? OllamaError, .promptTooLong(model: model), "\(error)")
        }
        print("Ollama long prompt took \(clock.now - start)")

        let chats = transport.replies(to: "/api/chat")
        XCTAssertEqual(chats.count, 2, "The client refused the prompt by itself")
        if chats.count == 2 {
            print("Ollama refusal: status \(chats[1].status), body \(String(decoding: chats[1].body.prefix(2_000), as: UTF8.self))")
        }
    }

    func testACancelDuringTheReplyEndsAtOnce() async throws {
        let client = OllamaClient(transport: transport)
        _ = try await client.generate(prompt: "Answer with OK.", choice: choice)
        let summarizer = Summarizer(keys: InMemoryAPIKeyStore(), transport: transport, shellPaths: .inert)
        let engines = [SummaryEngine.ollama(choice)]

        let task = Task {
            await summarizer.answerQuestion(prompt: "Write a story of 3,000 words about a boat.", engines: engines,
                                            feature: .ask, parse: { $0 })
        }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(60)
        while transport.sent("/api/chat") < 2, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(transport.sent("/api/chat"), 2)
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(transport.replies(to: "/api/chat").count, 1, "The reply ended before the cancel")

        let cancelled = clock.now
        task.cancel()
        let result = await task.value
        let elapsed = clock.now - cancelled

        print("Ollama cancel took \(elapsed)")
        XCTAssertEqual(result, .cancelled)
        XCTAssertLessThan(elapsed, .seconds(1))

        // A long time here means that the server still wrote the old reply.
        let next = clock.now
        _ = try await client.generate(prompt: "Answer with OK.", choice: choice)
        print("Ollama next short reply after the cancel took \(clock.now - next)")
    }

    private func jsonObject(_ data: Data) throws -> NSDictionary {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }

    private static func digits(_ count: Int) -> String {
        String(String(repeating: "1234567890", count: count / 10 + 1).prefix(count))
    }

    private static let meeting = """
        **[00:00:01] Me:** Let's plan the repair of the small boat shed before the spring.
        **[00:00:09] Them:** The roof leaks in the north corner, and two wall boards are rotten.
        **[00:00:18] Me:** Do we repair the roof or replace the whole thing?
        **[00:00:24] Them:** A full replacement is too expensive. A patch with new felt is enough.
        **[00:00:33] Me:** Agreed. We decide to patch the roof and not to replace it.
        **[00:00:41] Them:** And the door? It sticks every time.
        **[00:00:46] Me:** The door can wait until summer. The wall boards come first.
        **[00:00:55] Them:** Fine. So the second decision is that the door waits until summer.
        **[00:01:04] Me:** I will order the roofing felt and the nails on Monday.
        **[00:01:12] Them:** I will measure the rotten boards tomorrow evening.
        **[00:01:20] Me:** Somebody must ask the harbour office if we can use their ladder.
        **[00:01:28] Them:** Alex from our team can do that this week.
        **[00:01:35] Me:** Good. We plan the work for the first dry weekend in April.
        **[00:01:44] Them:** If it rains, we move it one week.
        **[00:01:50] Me:** That is all for today.
        """
}

private final class RecordingTransport: HTTPTransport {
    struct Reply {
        let path: String
        let request: Data
        let status: Int
        let body: Data
    }

    private struct State {
        var sent: [String] = []
        var replies: [Reply] = []
    }

    private let real = URLSessionTransport()
    private let state = OSAllocatedUnfairLock(initialState: State())

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        state.withLock { $0.sent.append(path) }
        let (data, response) = try await real.send(request)
        let reply = Reply(path: path, request: request.httpBody ?? Data(), status: response.statusCode, body: data)
        state.withLock { $0.replies.append(reply) }
        return (data, response)
    }

    func sent(_ path: String) -> Int {
        state.withLock { $0.sent.filter { $0 == path }.count }
    }

    func replies(to path: String) -> [Reply] {
        state.withLock { $0.replies.filter { $0.path == path } }
    }
}
