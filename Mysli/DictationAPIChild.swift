import Foundation

/// One Claude API or Gemini API request in place of one `claude` process. It sends with the key
/// that is saved at the send, and tells `APIKeys` whether the API accepted that key.
@MainActor
final class DictationAPIChild: DictationClaudeChild {
    let provider: LLMProvider
    private let sendRequest: @Sendable (String, String) async throws -> String
    private let keys: APIKeys
    private var task: Task<Void, Never>?
    private var retired = false

    init(client: AnthropicClient, model: @escaping @MainActor () -> AnthropicModel, keys: APIKeys) {
        provider = .anthropic
        self.keys = keys
        sendRequest = { content, key in
            let selected = await model()
            let thinking: AnthropicRequest.Thinking? = switch selected {
            case .haiku: .disabled
            // Sonnet 5.5 answers HTTP 400 to `disabled`.
            case .sonnet: .betweenTools
            case .opus, .fable: nil
            }
            // The 2.5 s deadline of DictationPolisher cancels the request first. This limit only keeps a lost
            // request from hanging.
            let request = AnthropicRequest(model: selected, system: DictationClaudeWire.instructions, prompt: content,
                                           maxTokens: 4096, effort: .low, thinking: thinking, timeout: .seconds(5))
            return try await client.send(request, key: key)
        }
    }

    init(client: GeminiClient, model: @escaping @MainActor () -> GeminiModel, keys: APIKeys) {
        provider = .google
        self.keys = keys
        sendRequest = { content, key in
            let selected = await model()
            let request = GeminiRequest(model: selected, system: DictationClaudeWire.instructions, prompt: content,
                                        maxOutputTokens: 4096, timeout: .seconds(5))
            return try await client.send(request, key: key)
        }
    }

    func send(_ content: String, receive: @escaping @MainActor (Result<String, Error>) -> Void) {
        guard !retired, task == nil else { receive(.failure(DictationClaudeFailure.unavailable)); return }
        let provider = self.provider
        let sendRequest = self.sendRequest
        task = Task { [keys] in
            let key = await savedAPIKey(for: provider, in: keys.store)
            guard !Task.isCancelled else { return }
            guard let key else { receive(.failure(DictationPolishFailure.notReady)); return }
            let result: Result<String, Error>
            do { result = .success(try DictationClaudeWire.checkedReply(try await sendRequest(content, key))) }
            catch {
                if case LLMError.rejected(let status, let message) = error {
                    Log.dictation.error("The \(provider.title, privacy: .public) did not accept the request (HTTP \(status)): \(message)")
                }
                if let llmError = error as? LLMError, llmError == .invalidKey {
                    result = .failure(DictationPolishFailure.keyRejected(provider))
                } else {
                    result = .failure(error)
                }
            }
            await Self.mark(keys, provider: provider, after: result, of: key)
            guard !Task.isCancelled else { return }
            receive(result)
        }
    }

    func retire(_ reaped: @escaping @MainActor () -> Void) {
        retired = true
        task?.cancel()
        // Like a process exit, `reaped` waits until the request ends, so DictationPolisher counts the
        // request in its limit of two children.
        Task { [task] in
            await task?.value
            reaped()
        }
    }

    private static func mark(_ keys: APIKeys, provider: LLMProvider, after result: Result<String, Error>, of sentKey: String) async {
        let accepted: Bool
        switch result {
        case .success: accepted = true
        case .failure(let error as DictationPolishFailure) where error == .keyRejected(provider): accepted = false
        case .failure: return
        }
        // A key saved or removed during the request makes the answer about a key that is no longer saved.
        guard await savedAPIKey(for: provider, in: keys.store) == sentKey, !Task.isCancelled else { return }
        if accepted { keys.markKeyAccepted(for: provider) } else { keys.markKeyRejected(for: provider) }
    }
}

/// Inert child used when the user chose Local only, so no background CLI process is spawned.
@MainActor
final class DictationLocalOnlyChild: DictationClaudeChild {
    func send(_ content: String, receive: @escaping @MainActor (Result<String, Error>) -> Void) {
        receive(.failure(DictationPolishFailure.notReady))
    }

    func retire(_ reaped: @escaping @MainActor () -> Void) {
        reaped()
    }
}

/// Launches each dictation child for the explicitly selected `DictationPolishTool`.
/// A failed API request never falls back to a CLI, and saving an API key never switches the tool.
@MainActor
final class DictationPolishLauncher {
    var onPathChange: (@MainActor () -> Void)?
    private let keys: APIKeys
    private let anthropic: AnthropicClient
    private let gemini: GeminiClient
    private let tool: () -> DictationPolishTool
    private let model: (LLMProvider) -> LLMModel
    private let launchProcess: () async throws -> any DictationClaudeChild
    private var currentTool: DictationPolishTool?

    init(keys: APIKeys, transport: HTTPTransport, tool: @escaping () -> DictationPolishTool,
         model: @escaping (LLMProvider) -> LLMModel,
         launchProcess: @escaping () async throws -> any DictationClaudeChild) {
        self.keys = keys
        anthropic = AnthropicClient(transport: transport)
        gemini = GeminiClient(transport: transport)
        self.tool = tool
        self.model = model
        self.launchProcess = launchProcess
    }

    func launch() async throws -> any DictationClaudeChild {
        let selected = tool()
        currentTool = selected
        switch selected {
        case .claudeAPI:
            await keys.load()
            return DictationAPIChild(client: anthropic, model: { [model] in
                if case .anthropic(let chosen) = model(.anthropic) { return chosen }
                return .haiku
            }, keys: keys)
        case .geminiAPI:
            await keys.load()
            return DictationAPIChild(client: gemini, model: { [model] in
                if case .google(let chosen) = model(.google) { return chosen }
                return .flashLite
            }, keys: keys)
        case .claudeCode:
            return try await launchProcess()
        case .localOnly:
            return DictationLocalOnlyChild()
        }
    }

    func toolChanged() {
        let selected = tool()
        let changed = currentTool != nil && currentTool != selected
        currentTool = selected
        if changed { onPathChange?() }
    }
}

// The first read of a key can wait while macOS asks the user for access, so it never runs on the main actor.
@concurrent
private func savedAPIKey(for provider: LLMProvider, in store: APIKeyStoring) async -> String? {
    try? store.key(for: provider)
}
