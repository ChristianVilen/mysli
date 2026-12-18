import Foundation

/// One user message to `generateContent`, with optional system instructions and output limit.
struct GeminiRequest: Equatable, Sendable {
    let model: GeminiModel
    let system: String?
    let prompt: String
    let maxOutputTokens: Int?
    let timeout: Duration

    init(model: GeminiModel, system: String? = nil, prompt: String, maxOutputTokens: Int? = nil, timeout: Duration) {
        self.model = model
        self.system = system
        self.prompt = prompt
        self.maxOutputTokens = maxOutputTokens
        self.timeout = timeout
    }
}

/// The Gemini API. The key goes in a header, never in the URL, so it is not in a URL log.
struct GeminiClient: Sendable {
    private static let modelsURL = "https://generativelanguage.googleapis.com/v1beta/models"
    private static let keyCheckURL = URL(string: modelsURL + "?pageSize=1")!

    private let transport: HTTPTransport

    init(transport: HTTPTransport) {
        self.transport = transport
    }

    @concurrent
    func send(_ request: GeminiRequest, key: String) async throws -> String {
        let url = URL(string: "\(Self.modelsURL)/\(request.model.rawValue):generateContent")!
        var urlRequest = Self.request(url, method: "POST", key: key, timeout: request.timeout)
        urlRequest.setValue("application/json", forHTTPHeaderField: "content-type")
        let body = Body(
            systemInstruction: request.system.map { .init(parts: [.init(text: $0)]) },
            contents: [.init(parts: [.init(text: request.prompt)])],
            generationConfig: request.maxOutputTokens.map { .init(maxOutputTokens: $0) }
        )
        urlRequest.httpBody = try JSONEncoder().encode(body)
        let data = try await transport.exchange(urlRequest, failure: Self.failure)
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw LLMError.unreadableReply }
        guard reply.promptFeedback?.blockReason == nil, let candidate = reply.candidates?.first else { throw LLMError.refused }
        switch candidate.finishReason {
        case "STOP": return (candidate.content?.parts ?? []).filter { $0.thought != true }.compactMap(\.text).joined()
        case "MAX_TOKENS": throw LLMError.truncated
        default: throw LLMError.refused
        }
    }

    @concurrent
    func checkKey(_ key: String, timeout: Duration = .seconds(30)) async throws {
        _ = try await transport.exchange(Self.request(Self.keyCheckURL, method: "GET", key: key, timeout: timeout),
                                         failure: Self.failure)
    }

    private static func request(_ url: URL, method: String, key: String, timeout: Duration) -> URLRequest {
        var request = URLRequest(url: url, method: method, timeout: timeout)
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    /// Google answers 400, not 401, to a key that does not exist or has expired.
    private static func failure(status: Int, body: Data) -> LLMError {
        let text = String(decoding: body, as: UTF8.self)
        switch status {
        case 401, 403: return .invalidKey
        case 400 where text.contains("API_KEY_INVALID") || text.contains("API key not valid")
            || text.contains("API_KEY_EXPIRED") || text.contains("API key expired"):
            return .invalidKey
        case 429: return .rateLimited
        case 500...599: return .unavailable(status: status)
        default: return .rejected(status: status, message: LLMError.providerMessage(in: body))
        }
    }

    private struct Body: Encodable {
        struct SystemInstruction: Encodable {
            let parts: [Content.Part]
        }

        struct Content: Encodable {
            struct Part: Encodable { let text: String }
            let role = "user"
            let parts: [Part]
        }

        struct GenerationConfig: Encodable {
            let maxOutputTokens: Int
        }

        let systemInstruction: SystemInstruction?
        let contents: [Content]
        let generationConfig: GenerationConfig?
    }

    private struct Reply: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable {
                struct Part: Decodable {
                    let text: String?
                    let thought: Bool?
                }

                let parts: [Part]?
            }

            let content: Content?
            let finishReason: String?
        }

        struct PromptFeedback: Decodable { let blockReason: String? }

        let candidates: [Candidate]?
        let promptFeedback: PromptFeedback?
    }
}
