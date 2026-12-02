import Foundation

/// Sends a key check or a summary request to the client of the provider. Dictation uses
/// `AnthropicClient` directly, because it uses only Claude.
struct LLMClients: Sendable {
    private let anthropic: AnthropicClient
    private let gemini: GeminiClient

    init(transport: HTTPTransport) {
        anthropic = AnthropicClient(transport: transport)
        gemini = GeminiClient(transport: transport)
    }

    /// Returns when the provider accepts the key. Throws `LLMError`, or `CancellationError`.
    func checkKey(_ key: String, for provider: LLMProvider) async throws {
        switch provider {
        case .anthropic: try await anthropic.checkKey(key)
        case .google: try await gemini.checkKey(key)
        }
    }

    /// The text of the reply. Throws `LLMError`, or `CancellationError`.
    func summary(prompt: String, model: LLMModel, key: String, timeout: Duration) async throws -> String {
        switch model {
        case .anthropic(let model):
            let request = AnthropicRequest(model: model, prompt: prompt, maxTokens: 16_000, effort: .medium, timeout: timeout)
            return try await anthropic.send(request, key: key)
        case .google(let model):
            return try await gemini.send(GeminiRequest(model: model, prompt: prompt, timeout: timeout), key: key)
        }
    }
}
