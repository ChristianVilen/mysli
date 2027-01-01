import os
import XCTest
@testable import Mysli

private func answerAnthropic(_ transport: FakeHTTPTransport, with text: String) {
    let body: [String: Any] = ["content": [["type": "text", "text": text]], "stop_reason": "end_turn"]
    transport.reply(status: 200, json: String(decoding: try! JSONSerialization.data(withJSONObject: body), as: UTF8.self))
}

private func answerGemini(_ transport: FakeHTTPTransport, with text: String) {
    let body: [String: Any] = ["candidates": [["content": ["parts": [["text": text]]], "finishReason": "STOP"]]]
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

/// Saves another key while the request is out, then answers like `replies`.
private final class KeyChangingTransport: HTTPTransport {
    let replies = FakeHTTPTransport()
    private let store: APIKeyStoring
    private let provider: LLMProvider
    private let newKey: String

    init(store: APIKeyStoring, provider: LLMProvider = .anthropic, newKey: String) {
        self.store = store
        self.provider = provider
        self.newKey = newKey
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try store.save(newKey, for: provider)
        return try await replies.send(request)
    }
}

@MainActor
final class DictationAPIChildTests: XCTestCase {
    private var transport: FakeHTTPTransport!
    private var keys: APIKeys!
    private var anthropicModel = AnthropicModel.haiku
    private var geminiModel = GeminiModel.flashLite

    override func setUp() {
        super.setUp()
        transport = FakeHTTPTransport()
        answerAnthropic(transport, with: "Please send the draft before lunch.")
        keys = APIKeys(store: InMemoryAPIKeyStore([.anthropic: "sk-test", .google: "AIza-test"]), check: { _, _ in })
        anthropicModel = .haiku
        geminiModel = .flashLite
    }

    private func anthropicChild(transport: HTTPTransport? = nil) -> DictationAPIChild {
        DictationAPIChild(client: AnthropicClient(transport: transport ?? self.transport),
                          model: { [unowned self] in anthropicModel }, keys: keys)
    }

    private func geminiChild(transport: HTTPTransport? = nil) -> DictationAPIChild {
        DictationAPIChild(client: GeminiClient(transport: transport ?? self.transport),
                          model: { [unowned self] in geminiModel }, keys: keys)
    }

    func testAHaikuRequestCarriesTheInstructionsAndTheContentWithThinkingOffAndTheReplyIsReceived() async throws {
        let content = #"{"dictated_text_data":"please send the draft before lunch"}"#

        let result = await reply(of: anthropicChild(), to: content)

        XCTAssertEqual(try result.get(), "Please send the draft before lunch.")
        let sent = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(headers(sent)["x-api-key"], "sk-test")
        XCTAssertEqual(sent.timeoutInterval, 15)
        let body = try XCTUnwrap(try jsonObject(sent.httpBody).mutableCopy() as? NSMutableDictionary)
        XCTAssertEqual(body["messages"] as? [[String: String]], [["role": "user", "content": content]])
        body["messages"] = nil
        XCTAssertEqual(body, [
            "model": "claude-haiku-5-5", "max_tokens": 4096, "system": DictationClaudeWire.instructions,
            "output_config": ["effort": "low"], "thinking": ["type": "disabled"]
        ] as NSDictionary)
    }

    func testTheModelIsReadAtSendAndSonnetThinksOnlyBetweenTools() async throws {
        let child = anthropicChild()
        anthropicModel = .sonnet

        _ = await reply(of: child)

        let body = try jsonObject(transport.requests.first?.httpBody)
        XCTAssertEqual(body["model"] as? String, "claude-sonnet-5-5")
        XCTAssertEqual(body["thinking"] as? NSDictionary, ["type": "between_tools"])
    }

    func testAGeminiRequestCarriesSystemInstructionAndMaxOutputTokensAndTracksGoogleKeyState() async throws {
        await keys.load()
        answerGemini(transport, with: "Hei maailma.")
        let content = #"{"dictated_text_data":"hei maailma"}"#
        let child = geminiChild()
        geminiModel = .hydrogen

        let result = await reply(of: child, to: content)

        XCTAssertEqual(try result.get(), "Hei maailma.")
        let sent = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(headers(sent)["x-goog-api-key"], "AIza-test")
        XCTAssertEqual(sent.url?.lastPathComponent, "gemini-4-hydrogen:generateContent")
        XCTAssertEqual(sent.timeoutInterval, 15)
        let body = try jsonObject(sent.httpBody)
        XCTAssertEqual(body["systemInstruction"] as? NSDictionary, ["parts": [["text": DictationClaudeWire.instructions]]])
        XCTAssertEqual(body["contents"] as? NSArray, [["role": "user", "parts": [["text": content]]]])
        XCTAssertEqual(body["generationConfig"] as? NSDictionary, ["maxOutputTokens": 4096])

        transport.reply(status: 400, json: #"{"error":{"status":"INVALID_ARGUMENT","message":"API key not valid."}}"#)
        let failed = await reply(of: geminiChild())
        XCTAssertThrowsError(try failed.get()) { XCTAssertEqual($0 as? DictationPolishFailure, .keyRejected(.google)) }
        XCTAssertEqual(keys.keyState(for: .google), .rejected)
        XCTAssertEqual(keys.keyState(for: .anthropic), .saved)

        answerGemini(transport, with: "Recovered.")
        _ = await reply(of: geminiChild())
        XCTAssertEqual(keys.keyState(for: .google), .saved)
    }

    func testABlankOrOversizedReplyIsMalformed() async {
        for text in [" \n", String(repeating: "a", count: 65_537)] {
            answerAnthropic(transport, with: text)

            let result = await reply(of: anthropicChild())

            XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? DictationClaudeFailure, .malformed) }
        }
    }

    func testAnInvalidKeyMarksTheKeyRejectedUntilAReplyWorks() async {
        await keys.load()
        transport.reply(status: 401, json: #"{"error":{"message":"invalid x-api-key"}}"#)

        let result = await reply(of: anthropicChild())

        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? DictationPolishFailure, .keyRejected(.anthropic)) }
        XCTAssertEqual(keys.keyState(for: .anthropic), .rejected)
        answerAnthropic(transport, with: "Please send the draft before lunch.")
        _ = await reply(of: anthropicChild())
        XCTAssertEqual(keys.keyState(for: .anthropic), .saved)
    }

    func testAnAnswerAboutAKeyThatIsNoLongerSavedMarksNothing() async {
        await keys.load()
        let rejecting = KeyChangingTransport(store: keys.store, newKey: "sk-new")
        rejecting.replies.reply(status: 401, json: #"{"error":{"message":"invalid x-api-key"}}"#)

        _ = await reply(of: anthropicChild(transport: rejecting))

        XCTAssertEqual(keys.keyState(for: .anthropic), .saved)
        keys.markKeyRejected(for: .anthropic)
        let working = KeyChangingTransport(store: keys.store, newKey: "sk-newer")
        answerAnthropic(working.replies, with: "Please send the draft before lunch.")
        _ = await reply(of: anthropicChild(transport: working))
        XCTAssertEqual(keys.keyState(for: .anthropic), .rejected)
    }

    func testAKeyReplacedAfterLaunchIsTheKeyThatIsSent() async {
        let child = anthropicChild()
        _ = await keys.save("sk-new", for: .anthropic)

        _ = await reply(of: child)

        XCTAssertEqual(transport.requests.first.map(headers)?["x-api-key"], "sk-new")
    }

    func testAKeyRemovedBeforeTheSendSendsNothingAndIsNotReady() async throws {
        let child = anthropicChild()
        try await keys.remove(for: .anthropic)

        let result = await reply(of: child)

        XCTAssertThrowsError(try result.get()) { XCTAssertEqual(DictationPolishFailure($0), .notReady) }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testRetireCancelsTheRequestAndNothingIsReceivedAfterIt() async {
        let hanging = HangingHTTPTransport()
        let child = anthropicChild(transport: hanging)
        var received = false
        child.send("{}") { _ in received = true }
        await hanging.waitForRequest()

        await retire(child)

        XCTAssertTrue(hanging.isCancelled)
        XCTAssertFalse(received)
    }

    func testARetireBeforeTheRequestStartsSendsNothing() async {
        let child = anthropicChild()
        var received = false
        child.send("{}") { _ in received = true }

        await retire(child)

        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertFalse(received)
    }

    func testAnUnreadableKeyAtLoadIsNeverRetriedAtDictationUntilAnotherReaderLoadsIt() async throws {
        final class UnreadableStore: APIKeyStoring {
            struct Denied: Error {}
            private let readsLock = OSAllocatedUnfairLock(initialState: [LLMProvider: Int]())
            private let denyLock = OSAllocatedUnfairLock(initialState: true)
            var reads: [LLMProvider: Int] { readsLock.withLock { $0 } }
            func allowReads() { denyLock.withLock { $0 = false } }
            func key(for provider: LLMProvider) throws -> String? {
                readsLock.withLock { $0[provider, default: 0] += 1 }
                if denyLock.withLock({ $0 }) { throw Denied() }
                return provider == .anthropic ? "sk-recovered" : "AIza-recovered"
            }
            func save(_ key: String, for provider: LLMProvider) throws {}
            func remove(for provider: LLMProvider) throws {}
        }

        let backing = UnreadableStore()
        keys = APIKeys(store: backing, check: { _, _ in })
        await keys.load()
        XCTAssertEqual(keys.unreadable, [.anthropic, .google, .compatible])
        XCTAssertEqual(backing.reads, [.anthropic: 1, .google: 1, .compatible: 1])

        // Even after the Keychain would succeed, dictation must not call it.
        backing.allowReads()
        let firstAttempt = await reply(of: anthropicChild())
        let secondAttempt = await reply(of: geminiChild())
        XCTAssertThrowsError(try firstAttempt.get()) { XCTAssertEqual(DictationPolishFailure($0), .notReady) }
        XCTAssertThrowsError(try secondAttempt.get()) { XCTAssertEqual(DictationPolishFailure($0), .notReady) }
        XCTAssertEqual(backing.reads, [.anthropic: 1, .google: 1, .compatible: 1])
        XCTAssertTrue(transport.requests.isEmpty)

        // Once a summary job or window retry reads the store, dictation uses the cached key without re-reading.
        let updated = DictationTestGate<Void>()
        keys.addObserver { updated.resume(()) }
        let keyStore = keys.store
        _ = try await Task.detached { try keyStore.key(for: .anthropic) }.value
        await updated.value()

        let recovered = await reply(of: anthropicChild())
        XCTAssertEqual(try recovered.get(), "Please send the draft before lunch.")
        XCTAssertEqual(transport.requests.last.map(headers)?["x-api-key"], "sk-recovered")
        XCTAssertEqual(backing.reads, [.anthropic: 2, .google: 1, .compatible: 1])
    }
}

@MainActor
final class DictationPolishLauncherTests: XCTestCase {
    private final class ProcessChild: DictationClaudeChild {
        func send(_ content: String, receive: @escaping @MainActor (Result<String, Error>) -> Void) {}
        func retire(_ reaped: @escaping @MainActor () -> Void) { reaped() }
    }

    private final class StubOnDevicePolisher: OnDeviceLanguageModeling, @unchecked Sendable {
        var isAvailable: Bool
        var contextSize: Int { 4096 }
        init(isAvailable: Bool) { self.isAvailable = isAvailable }
        func respond(instructions: String, prompt: String) async throws -> String { "Polished." }
    }

    private var transport: FakeHTTPTransport!
    private var keys: APIKeys!
    private var selectedTool: DictationPolishTool? = .claudeCode
    private var launcher: DictationPolishLauncher!
    private var onDevicePolisher = StubOnDevicePolisher(isAvailable: true)
    private var processLaunches = 0
    private var pathChanges = 0

    private func makeLauncher(_ saved: [LLMProvider: String], tool: DictationPolishTool?, onDeviceAvailable: Bool = true) {
        transport = FakeHTTPTransport()
        keys = APIKeys(store: InMemoryAPIKeyStore(saved), check: { _, _ in })
        selectedTool = tool
        onDevicePolisher = StubOnDevicePolisher(isAvailable: onDeviceAvailable)
        processLaunches = 0
        pathChanges = 0
        launcher = DictationPolishLauncher(
            keys: keys, transport: transport,
            chosenTool: { [unowned self] in selectedTool },
            anthropicModel: { .haiku },
            geminiModel: { .flashLite },
            onDevicePolisher: onDevicePolisher,
            launchProcess: { [unowned self] in
                processLaunches += 1
                return ProcessChild()
            }
        )
        launcher.onPathChange = { [unowned self] in pathChanges += 1 }
    }

    func testEachExplicitToolLaunchesOnlyItsOwnChildAndSavingKeysNeverSwitchesIt() async throws {
        makeLauncher([.anthropic: "sk-test", .google: "AIza-test"], tool: .claudeCode)
        let cli = try await launcher.launch()
        XCTAssertTrue(cli is ProcessChild)
        XCTAssertEqual(processLaunches, 1)

        makeLauncher([:], tool: .claudeAPI)
        let claude = try await launcher.launch()
        XCTAssertEqual((claude as? DictationAPIChild)?.provider, .anthropic)
        XCTAssertEqual(processLaunches, 0, "API tool never falls back to CLI")

        makeLauncher([:], tool: .geminiAPI)
        let gemini = try await launcher.launch()
        XCTAssertEqual((gemini as? DictationAPIChild)?.provider, .google)
        XCTAssertEqual(processLaunches, 0, "API tool never falls back to CLI")

        makeLauncher([.anthropic: "sk-test"], tool: .appleOnDevice, onDeviceAvailable: false)
        let onDevice = try await launcher.launch()
        XCTAssertTrue(onDevice is DictationOnDeviceChild)
        XCTAssertEqual(processLaunches, 0, "Unavailable on-device model never falls back to CLI or API")

        makeLauncher([.anthropic: "sk-test"], tool: .localOnly)
        let local = try await launcher.launch()
        XCTAssertTrue(local is DictationLocalOnlyChild)
        XCTAssertEqual(processLaunches, 0)
    }

    func testOnlyToolChangeNotifiesPathChange() async throws {
        makeLauncher([.anthropic: "sk-test"], tool: .claudeAPI)
        _ = try await launcher.launch()
        _ = await keys.save("AIza-test", for: .google)
        try await keys.remove(for: .anthropic)
        launcher.toolChanged()
        XCTAssertEqual(pathChanges, 0)

        selectedTool = .geminiAPI
        launcher.toolChanged()
        XCTAssertEqual(pathChanges, 1)

        selectedTool = .appleOnDevice
        launcher.toolChanged()
        XCTAssertEqual(pathChanges, 2)

        selectedTool = .localOnly
        launcher.toolChanged()
        XCTAssertEqual(pathChanges, 3)
    }

    func testWithoutAStoredChoiceTheAnthropicKeyPicksTheChildAndItsChangeReplacesTheIdleChild() async throws {
        makeLauncher([.anthropic: "sk-test"], tool: nil)
        let api = try await launcher.launch()
        XCTAssertEqual((api as? DictationAPIChild)?.provider, .anthropic)
        XCTAssertEqual(processLaunches, 0)

        try await keys.remove(for: .anthropic)
        XCTAssertEqual(pathChanges, 1)
        let cli = try await launcher.launch()
        XCTAssertTrue(cli is ProcessChild)

        _ = await keys.save("sk-new", for: .anthropic)
        XCTAssertEqual(pathChanges, 2)
    }
}
