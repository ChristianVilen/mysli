import Foundation

/// One Claude API request in place of one `claude` process. It sends with the key that is saved at the
/// send, and tells `APIKeys` whether the API accepted that key.
@MainActor
final class DictationAPIChild: DictationClaudeChild {
    private let client: AnthropicClient
    private let model: () -> AnthropicModel
    private let keys: APIKeys
    private var task: Task<Void, Never>?
    private var retired = false

    init(client: AnthropicClient, model: @escaping () -> AnthropicModel, keys: APIKeys) {
        self.client = client
        self.model = model
        self.keys = keys
    }

    func send(_ content: String, receive: @escaping @MainActor (Result<String, Error>) -> Void) {
        guard !retired, task == nil else { receive(.failure(DictationClaudeFailure.unavailable)); return }
        let selected = model()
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
        task = Task { [client, keys] in
            let key = await savedClaudeKey(in: keys.store)
            guard !Task.isCancelled else { return }
            guard let key else { receive(.failure(DictationPolishFailure.notReady)); return }
            let result: Result<String, Error>
            do { result = .success(try DictationClaudeWire.checkedReply(try await client.send(request, key: key))) }
            catch {
                if case LLMError.rejected(let status, let message) = error {
                    Log.dictation.error("The Claude API did not accept the request (HTTP \(status)): \(message)")
                }
                result = .failure(error)
            }
            await Self.mark(keys, after: result, of: key)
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

    private static func mark(_ keys: APIKeys, after result: Result<String, Error>, of sentKey: String) async {
        let accepted: Bool
        switch result {
        case .success: accepted = true
        case .failure(let error as LLMError) where error == .invalidKey: accepted = false
        case .failure: return
        }
        // A key saved or removed during the request makes the answer about a key that is no longer saved.
        guard await savedClaudeKey(in: keys.store) == sentKey, !Task.isCancelled else { return }
        if accepted { keys.markClaudeKeyAccepted() } else { keys.markClaudeKeyRejected() }
    }
}

/// Launches each dictation child: a Claude API request while an Anthropic key is saved, else a `claude`
/// process. A Google key never changes the path.
@MainActor
final class DictationClaudeLauncher {
    var onPathChange: (@MainActor () -> Void)?
    private let keys: APIKeys
    private let client: AnthropicClient
    private let model: () -> AnthropicModel
    private let launchProcess: () async throws -> any DictationClaudeChild
    /// Nil until the first read of the keys ends. A launch waits for that read, so the read itself
    /// never changes the path of a child.
    private var usesAPI: Bool?

    init(keys: APIKeys, transport: HTTPTransport, model: @escaping () -> AnthropicModel,
         launchProcess: @escaping () async throws -> any DictationClaudeChild) {
        self.keys = keys
        client = AnthropicClient(transport: transport)
        self.model = model
        self.launchProcess = launchProcess
        usesAPI = keys.hasLoaded ? keys.saved.contains(.anthropic) : nil
        keys.addObserver { [weak self] in self?.keysChanged() }
    }

    func launch() async throws -> any DictationClaudeChild {
        await keys.load()
        if keys.saved.contains(.anthropic) {
            return DictationAPIChild(client: client, model: model, keys: keys)
        }
        return try await launchProcess()
    }

    private func keysChanged() {
        let usesAPI = keys.saved.contains(.anthropic)
        let changed = self.usesAPI != nil && self.usesAPI != usesAPI
        self.usesAPI = usesAPI
        if changed { onPathChange?() }
    }
}

// The first read of a key can wait while macOS asks the user for access, so it never runs on the main actor.
@concurrent
private func savedClaudeKey(in store: APIKeyStoring) async -> String? {
    try? store.key(for: .anthropic)
}
