import Foundation

/// Sends a key check or a summary request to the client of the provider. Dictation calls
/// `AnthropicClient` and `GeminiClient` directly through `DictationAPIChild`.
struct LLMClients: Sendable {
    private let anthropic: AnthropicClient
    private let gemini: GeminiClient

    init(transport: HTTPTransport) {
        anthropic = AnthropicClient(transport: transport)
        gemini = GeminiClient(transport: transport)
    }

    func checkKey(_ key: String, for provider: LLMProvider) async throws {
        switch provider {
        case .anthropic: try await anthropic.checkKey(key)
        case .google: try await gemini.checkKey(key)
        }
    }

    func summary(prompt: String, model: LLMModel, effort: AnthropicRequest.Effort = .medium,
                 key: String, timeout: Duration) async throws -> String {
        switch model {
        case .anthropic(let model):
            let request = AnthropicRequest(model: model, prompt: prompt, maxTokens: 16_000, effort: effort, timeout: timeout)
            return try await anthropic.send(request, key: key)
        case .google(let model):
            let request = GeminiRequest(model: model, prompt: prompt, maxOutputTokens: 16_000, timeout: timeout)
            return try await gemini.send(request, key: key)
        }
    }
}
