import Foundation

/// Only the base URL and the model ID belong in preferences. Even two paths on one host can
/// belong to different tenants, so the Keychain value binds the key to the entire base URL.
struct CompatibleModel: Equatable, Sendable {
    let base: URL
    let id: String

    init?(base: String, id: String) {
        let name = id.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        guard !name.isEmpty, !text.lowercased().hasSuffix("/chat/completions"),
              let url = URL(string: text, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", let host = url.host(), !host.isEmpty,
              url.user() == nil, url.password() == nil, url.query() == nil, url.fragment() == nil else { return nil }
        self.base = url
        self.id = name
    }

    func credential(_ key: String) throws -> String {
        guard let key = trimmedKey(key), !key.contains(where: { $0.isWhitespace }) else { throw LLMError.invalidKey }
        let data = try JSONEncoder().encode(CompatibleCredential(base: base.absoluteString, key: key))
        return String(decoding: data, as: UTF8.self)
    }
}

private struct CompatibleCredential: Codable {
    let base: String
    let key: String

    static func read(_ value: String) throws -> Self {
        guard let stored = try? JSONDecoder().decode(Self.self, from: Data(value.utf8)) else { throw LLMError.invalidKey }
        return stored
    }
}

/// HTTPS Chat Completions. Never echo an error body, which can include the transcript or the key.
struct CompatibleClient: Sendable {
    let transport: HTTPTransport

    func checkKey(_ value: String) async throws {
        let saved = try CompatibleCredential.read(value)
        guard let model = CompatibleModel(base: saved.base, id: "check") else { throw LLMError.invalidKey }
        var request = URLRequest(url: model.base.appending(path: "models"), method: "GET", timeout: .seconds(30))
        request.setValue("Bearer " + saved.key, forHTTPHeaderField: "Authorization")
        _ = try await transport.exchange(request, followRedirects: false, failure: Self.failure)
    }

    func send(_ prompt: String, model: CompatibleModel?, key: String, timeout: Duration) async throws -> String {
        let saved = try CompatibleCredential.read(key)
        guard let model, model.base.absoluteString == saved.base else { throw LLMError.invalidKey }
        var request = URLRequest(url: model.base.appending(path: "chat/completions"), method: "POST", timeout: timeout)
        request.setValue("Bearer " + saved.key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model.id, "messages": [["role": "user", "content": prompt]], "stream": false
        ])
        let data = try await transport.exchange(request, followRedirects: false, failure: Self.failure)
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              let choice = reply.choices.first else { throw LLMError.unreadableReply }
        if choice.message.refusal != nil || choice.finish_reason == "content_filter" { throw LLMError.refused }
        if choice.finish_reason == "length" { throw LLMError.truncated }
        guard choice.finish_reason == "stop", let text = choice.message.content,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LLMError.unreadableReply }
        return text
    }

    private struct Reply: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
                let refusal: String?
            }

            let message: Message
            let finish_reason: String
        }

        let choices: [Choice]
    }

    private static func failure(_ status: Int, _: Data) -> LLMError {
        switch status {
        case 401, 403: .invalidKey
        case 429: .rateLimited
        case 500...599: .unavailable(status: status)
        default: .rejected(status: status, message: "Check the HTTPS base URL and model ID.")
        }
    }
}
