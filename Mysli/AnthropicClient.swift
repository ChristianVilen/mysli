import Foundation

/// One user message to the Messages API, without streaming.
struct AnthropicRequest: Equatable, Sendable {
    enum Effort: String, Sendable {
        case low, medium, high
    }

    enum Thinking: String, Sendable {
        case disabled
        case betweenTools = "between_tools"
    }

    let model: AnthropicModel
    let system: String?
    let prompt: String
    let maxTokens: Int
    let effort: Effort
    /// With nil, the request has no `thinking` field, and the model decides how much to think.
    let thinking: Thinking?
    let timeout: Duration

    init(model: AnthropicModel, system: String? = nil, prompt: String, maxTokens: Int, effort: Effort,
         thinking: Thinking? = nil, timeout: Duration) {
        self.model = model
        self.system = system
        self.prompt = prompt
        self.maxTokens = maxTokens
        self.effort = effort
        self.thinking = thinking
        self.timeout = timeout
    }
}

/// The Claude API. It sends no `temperature`, `top_p`, `top_k`, or assistant prefill: some of the
/// models answer 400 to them.
struct AnthropicClient: Sendable {
    private static let messagesURL = URL(string: "https://api.anthropic.com/v1/messages")!
    private static let keyCheckURL = URL(string: "https://api.anthropic.com/v1/models?limit=1")!
    private static let version = "2026-10-21"

    private let transport: HTTPTransport

    init(transport: HTTPTransport) {
        self.transport = transport
    }

    /// The text of the reply. Throws `LLMError`, or `CancellationError` when the task is cancelled.
    @concurrent
    func send(_ request: AnthropicRequest, key: String) async throws -> String {
        var urlRequest = Self.request(Self.messagesURL, method: "POST", key: key, timeout: request.timeout)
        urlRequest.setValue("application/json", forHTTPHeaderField: "content-type")
        if request.model.hasServerSideFallback {
            // Without it, a decline by a safety classifier ends the request. With it, Anthropic
            // tries the request again on another Claude model in the same call.
            urlRequest.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        }
        urlRequest.httpBody = try JSONEncoder().encode(Body(request))
        let data = try await transport.exchange(urlRequest, failure: Self.failure)
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw LLMError.unreadableReply }
        switch reply.stop_reason {
        case "refusal": throw LLMError.refused
        case "max_tokens", "model_context_window_exceeded": throw LLMError.truncated
        default: return reply.content.filter { $0.type == "text" }.compactMap(\.text).joined()
        }
    }

    /// Returns when the key works. Throws `LLMError.invalidKey` when Anthropic does not accept it.
    @concurrent
    func checkKey(_ key: String, timeout: Duration = .seconds(30)) async throws {
        _ = try await transport.exchange(Self.request(Self.keyCheckURL, method: "GET", key: key, timeout: timeout),
                                         failure: Self.failure)
    }

    private static func request(_ url: URL, method: String, key: String, timeout: Duration) -> URLRequest {
        var request = URLRequest(url: url, method: method, timeout: timeout)
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue(version, forHTTPHeaderField: "anthropic-version")
        return request
    }

    private static func failure(status: Int, body: Data) -> LLMError {
        switch status {
        case 401, 403: .invalidKey
        case 429: .rateLimited
        case 500...599: .unavailable(status: status)
        default: .rejected(status: status, message: LLMError.providerMessage(in: body))
        }
    }

    private struct Body: Encodable {
        struct OutputConfig: Encodable { let effort: String }
        struct Thinking: Encodable { let type: String }
        struct Message: Encodable {
            let role = "user"
            let content: String
        }

        let model: String
        let max_tokens: Int
        let system: String?
        let output_config: OutputConfig
        let thinking: Thinking?
        let fallbacks: String?
        let messages: [Message]

        init(_ request: AnthropicRequest) {
            model = request.model.rawValue
            max_tokens = request.maxTokens
            system = request.system
            output_config = OutputConfig(effort: request.effort.rawValue)
            thinking = request.thinking.map { Thinking(type: $0.rawValue) }
            fallbacks = request.model.hasServerSideFallback ? "default" : nil
            messages = [Message(content: request.prompt)]
        }
    }

    private struct Reply: Decodable {
        struct Block: Decodable {
            let type: String
            let text: String?
        }

        let content: [Block]
        let stop_reason: String?
    }
}
