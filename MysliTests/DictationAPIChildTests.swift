import XCTest
@testable import Mysli

private func answer(_ transport: FakeHTTPTransport, with text: String) {
    let body: [String: Any] = ["content": [["type": "text", "text": text]], "stop_reason": "end_turn"]
    transport.reply(status: 200, json: String(decoding: try! JSONSerialization.data(withJSONObject: body), as: UTF8.self))
}

@MainActor
private func reply(of child: any DictationClaudeChild, to content: String = #"{"dictated_text_data":"hello"}"#)
    async -> Result<String, Error> {
    await withCheckedContinuation { continuation in
        child.send(content) { continuation.resume(returning: $0) }
    }
}

@MainActor
private func retire(_ child: any DictationClaudeChild) async {
    await withCheckedContinuation { continuation in child.retire { continuation.resume() } }
}

/// Saves another Claude key while the request is out, then answers like `replies`.
private final class KeyChangingTransport: HTTPTransport {
    let replies = FakeHTTPTransport()
    private let store: APIKeyStoring
    private let newKey: String

    init(store: APIKeyStoring, newKey: String) {
        self.store = store
        self.newKey = newKey
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try store.save(newKey, for: .anthropic)
        return try await replies.send(request)
    }
}

@MainActor
final class DictationAPIChildTests: XCTestCase {
    private var transport: FakeHTTPTransport!
    private var keys: APIKeys!
    private var model = AnthropicModel.haiku

    override func setUp() {
        super.setUp()
        transport = FakeHTTPTransport()
        answer(transport, with: "Please send the draft before lunch.")
        keys = APIKeys(store: InMemoryAPIKeyStore([.anthropic: "sk-test"]), check: { _, _ in })
        model = .haiku
    }

    private func child(transport: HTTPTransport? = nil) -> DictationAPIChild {
        DictationAPIChild(client: AnthropicClient(transport: transport ?? self.transport),
                          model: { [unowned self] in model }, keys: keys)
    }

    func testAHaikuRequestCarriesTheInstructionsAndTheContentWithThinkingOffAndTheReplyIsReceived() async throws {
        let content = #"{"dictated_text_data":"please send the draft before lunch"}"#

        let result = await reply(of: child(), to: content)

        XCTAssertEqual(try result.get(), "Please send the draft before lunch.")
        let sent = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(headers(sent)["x-api-key"], "sk-test")
        XCTAssertEqual(sent.timeoutInterval, 5)
        let body = try XCTUnwrap(try jsonObject(sent.httpBody).mutableCopy() as? NSMutableDictionary)
        XCTAssertEqual(body["messages"] as? [[String: String]], [["role": "user", "content": content]])
        body["messages"] = nil
        XCTAssertEqual(body, [
            "model": "claude-haiku-5-5", "max_tokens": 4096, "system": DictationClaudeWire.instructions,
            "output_config": ["effort": "low"], "thinking": ["type": "disabled"]
        ] as NSDictionary)
    }

    func testTheModelIsReadAtSendAndSonnetKeepsThinking() async throws {
        let child = child()
        model = .sonnet

        _ = await reply(of: child)

        let body = try jsonObject(transport.requests.first?.httpBody)
        XCTAssertEqual(body["model"] as? String, "claude-sonnet-5-5")
        XCTAssertNil(body["thinking"])
    }

    func testABlankOrOversizedReplyIsMalformed() async {
        for text in [" \n", String(repeating: "a", count: 65_537)] {
            answer(transport, with: text)

            let result = await reply(of: child())

            XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? DictationClaudeFailure, .malformed) }
        }
    }

    func testAnInvalidKeyMarksTheKeyRejectedUntilAReplyWorks() async {
        await keys.load()
        transport.reply(status: 401, json: #"{"error":{"message":"invalid x-api-key"}}"#)

        let result = await reply(of: child())

        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? LLMError, .invalidKey) }
        XCTAssertEqual(keys.claudeKey, .rejected)
        answer(transport, with: "Please send the draft before lunch.")
        _ = await reply(of: child())
        XCTAssertEqual(keys.claudeKey, .saved)
    }

    func testAnAnswerAboutAKeyThatIsNoLongerSavedMarksNothing() async {
        await keys.load()
        let rejecting = KeyChangingTransport(store: keys.store, newKey: "sk-new")
        rejecting.replies.reply(status: 401, json: #"{"error":{"message":"invalid x-api-key"}}"#)

        _ = await reply(of: child(transport: rejecting))

        XCTAssertEqual(keys.claudeKey, .saved)
        keys.markClaudeKeyRejected()
        let working = KeyChangingTransport(store: keys.store, newKey: "sk-newer")
        answer(working.replies, with: "Please send the draft before lunch.")
        _ = await reply(of: child(transport: working))
        XCTAssertEqual(keys.claudeKey, .rejected)
    }

    func testAKeyReplacedAfterLaunchIsTheKeyThatIsSent() async {
        let child = child()
        _ = await keys.save("sk-new", for: .anthropic)

        _ = await reply(of: child)

        XCTAssertEqual(transport.requests.first.map(headers)?["x-api-key"], "sk-new")
    }

    func testAKeyRemovedBeforeTheSendSendsNothingAndIsNotReady() async throws {
        let child = child()
        try await keys.remove(for: .anthropic)

        let result = await reply(of: child)

        XCTAssertThrowsError(try result.get()) { XCTAssertEqual(DictationPolishFailure($0), .notReady) }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testRetireCancelsTheRequestAndNothingIsReceivedAfterIt() async {
        let hanging = HangingHTTPTransport()
        let child = child(transport: hanging)
        var received = false
        child.send("{}") { _ in received = true }
        await hanging.waitForRequest()

        await retire(child)

        XCTAssertTrue(hanging.isCancelled)
        XCTAssertFalse(received)
    }

    func testARetireBeforeTheRequestStartsSendsNothing() async {
        let child = child()
        var received = false
        child.send("{}") { _ in received = true }

        await retire(child)

        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertFalse(received)
    }
}

@MainActor
final class DictationClaudeLauncherTests: XCTestCase {
    private final class ProcessChild: DictationClaudeChild {
        func send(_ content: String, receive: @escaping @MainActor (Result<String, Error>) -> Void) {}
        func retire(_ reaped: @escaping @MainActor () -> Void) { reaped() }
    }

    private var transport: FakeHTTPTransport!
    private var keys: APIKeys!
    private var launcher: DictationClaudeLauncher!
    private var processLaunches = 0
    private var pathChanges = 0

    private func makeLauncher(_ saved: [LLMProvider: String]) {
        transport = FakeHTTPTransport()
        keys = APIKeys(store: InMemoryAPIKeyStore(saved), check: { _, _ in })
        processLaunches = 0
        pathChanges = 0
        launcher = DictationClaudeLauncher(keys: keys, transport: transport, model: { .haiku }, launchProcess: { [unowned self] in
            processLaunches += 1
            return ProcessChild()
        })
        launcher.onPathChange = { [unowned self] in pathChanges += 1 }
    }

    func testWithoutAnAnthropicKeyTheProcessLaunches() async throws {
        for saved in [[:], [LLMProvider.google: "AIza-test"]] {
            makeLauncher(saved)

            let child = try await launcher.launch()

            XCTAssertTrue(child is ProcessChild, "\(saved.keys)")
            XCTAssertEqual(processLaunches, 1)
        }
    }

    func testAfterTheFirstReadAnAnthropicKeyGivesAnAPIChildThatSendsWithIt() async throws {
        makeLauncher([.anthropic: "sk-test"])
        XCTAssertFalse(keys.hasLoaded)

        let child = try await launcher.launch()

        XCTAssertTrue(child is DictationAPIChild)
        XCTAssertEqual(processLaunches, 0)
        answer(transport, with: "Hello.")
        _ = await reply(of: child)
        XCTAssertEqual(transport.requests.first.map(headers)?["x-api-key"], "sk-test")
    }

    func testOnlyASaveOrARemoveOfTheAnthropicKeyChangesThePath() async throws {
        makeLauncher([.anthropic: "sk-test"])
        await keys.load()
        keys.markClaudeKeyRejected()
        keys.markClaudeKeyAccepted()
        _ = await keys.save("AIza-test", for: .google)
        XCTAssertEqual(pathChanges, 0)

        try await keys.remove(for: .anthropic)
        XCTAssertEqual(pathChanges, 1)
        try await keys.remove(for: .google)
        _ = await keys.save("sk-test", for: .anthropic)
        XCTAssertEqual(pathChanges, 2)
    }
}
