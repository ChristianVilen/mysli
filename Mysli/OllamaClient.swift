import Foundation

/// Talks to the Ollama server on this Mac through its own API, not the OpenAI-compatible one, because only
/// its own API can ask for a context length and refuse a prompt that is too long. By default Ollama cuts
/// such a prompt without a sign.
struct OllamaClient: Sendable {
    /// The first version that knows `truncate` and `shift`. An older one ignores them and cuts a long prompt.
    static let minimumVersion = SemanticVersion(0, 12, 6)

    static let lookupTimeout: Duration = .seconds(10)
    /// Time without data, not the total time. The server sends nothing while it loads the model and reads
    /// the prompt, which can take minutes. Then each streamed word starts the time again.
    static let chatTimeout: Duration = .seconds(600)

    private let transport: HTTPTransport

    init(transport: HTTPTransport) {
        self.transport = transport
    }

    /// The names of the installed models that can write text on this Mac. Throws `OllamaError`,
    /// `LLMError.timedOut`, or `CancellationError`.
    @concurrent
    func models(port: Int) async throws -> [String] {
        try await checkVersion(port: port)
        let tags: Tags = try decode(try await lookUp("/api/tags", port: port))
        return tags.models.filter { !$0.isCloud }.map(\.model).filter { model in
            let capabilities = model.capabilities ?? []
            return !OllamaChoice.isCloudName(model.name) && (capabilities.isEmpty || capabilities.contains("completion"))
        }.map(\.name)
    }

    /// The complete answer without the thinking of the model. Throws the same errors as `models(port:)`.
    /// The prompt is only in the last request, after every check of the server and the model.
    @concurrent
    func generate(prompt: String, choice: OllamaChoice) async throws -> String {
        guard let model = choice.model else { throw OllamaError.noModelChosen }
        guard !OllamaChoice.isCloudName(model) else { throw OllamaError.cloudModel(model) }
        try await checkVersion(port: choice.port)
        let shown: Hosted<ModelDetails> = try decode(try await lookUp("/api/show", port: choice.port, model: model))
        guard !shown.isCloud else { throw OllamaError.cloudModel(model) }

        let details = shown.model
        let thinking = details.thinkingChoice
        let replyTokens = thinking == .off ? 8_192 : 16_384
        guard let context = Self.contextLength(promptBytes: prompt.utf8.count, replyTokens: replyTokens,
                                               maximum: details.contextLength) else {
            throw OllamaError.promptTooLong(model: model)
        }
        var request = Self.request("/api/chat", port: choice.port, timeout: Self.chatTimeout)
        request.httpBody = try JSONEncoder().encode(
            ChatBody(model: model, messages: [.init(content: prompt)], think: thinking,
                     options: .init(num_ctx: context, num_predict: replyTokens)))
        let data = try await exchange(request, model: model, noReply: .connectionLost)
        return try OllamaReply.text(in: data, model: model, context: context)
    }

    /// The context to ask for, or nil when `maximum` is too small. A context uses memory, so this is only
    /// what the prompt and the reply need, in steps, so that similar jobs use the model that is already loaded.
    /// The estimate is one token for each 2 bytes. That is more than most text needs, also in languages that
    /// need more tokens than English. The server does the exact check. For an MLX model it ignores this value
    /// and checks only the maximum of the model.
    static func contextLength(promptBytes: Int, replyTokens: Int, maximum: Int?) -> Int? {
        let needed = (promptBytes + 1) / 2 + replyTokens
        let step = 4_096
        let rounded = (needed + step - 1) / step * step
        guard let maximum else { return rounded }
        return needed > maximum ? nil : min(rounded, maximum)
    }

    private func checkVersion(port: Int) async throws {
        struct Reply: Decodable { let version: String }
        let reply: Reply
        do {
            reply = try decode(try await lookUp("/api/version", port: port))
        } catch is OllamaError {
            // Another program can use the port, and it answers with an HTTP error or a web page.
            throw OllamaError.notRunning(port: port)
        }
        guard let version = SemanticVersion(reply.version) else { throw OllamaError.notRunning(port: port) }
        guard version >= Self.minimumVersion else { throw OllamaError.tooOld(version: reply.version) }
    }

    private func lookUp(_ path: String, port: Int, model: String? = nil) async throws -> Data {
        var request = Self.request(path, port: port, timeout: Self.lookupTimeout)
        if let model { request.httpBody = try JSONEncoder().encode(["model": model]) }
        request.httpMethod = model == nil ? "GET" : "POST"
        return try await exchange(request, model: model, noReply: .notRunning(port: port))
    }

    private static func request(_ path: String, port: Int, timeout: Duration) -> URLRequest {
        var request = URLRequest(url: OllamaChoice.url(port: port, path: path), method: "POST", timeout: timeout)
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        return request
    }

    private func exchange(_ request: URLRequest, model: String?, noReply: OllamaError) async throws -> Data {
        do {
            return try await transport.exchange(request) { status, body in
                .rejected(status: status, message: Self.errorText(in: body))
            }
        } catch LLMError.network {
            throw noReply
        } catch LLMError.rejected(let status, let message) {
            guard let model else { throw OllamaError.rejected(status: status, message: message) }
            if status == 404 { throw OllamaError.modelMissing(model) }
            throw OllamaReply.failure(status: status, message: message, model: model)
        }
    }

    private static func errorText(in body: Data) -> String {
        struct Body: Decodable { let error: String }
        return (try? JSONDecoder().decode(Body.self, from: body))?.error ?? ""
    }

    private func decode<Reply: Decodable>(_ data: Data) throws -> Reply {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw OllamaError.unreadableReply }
        return reply
    }

    private struct Tags: Decodable {
        struct Model: Decodable {
            let name: String
            let capabilities: [String]?
        }
        let models: [Hosted<Model>]
    }

    /// A model of any reply, and whether Ollama runs it on another server.
    private struct Hosted<Model: Decodable>: Decodable {
        let model: Model
        let isCloud: Bool

        private enum CodingKeys: CodingKey { case remote_host, remote_model }

        init(from decoder: Decoder) throws {
            model = try Model(from: decoder)
            let remote = try decoder.container(keyedBy: CodingKeys.self)
            isCloud = try [CodingKeys.remote_host, .remote_model].contains {
                try remote.decodeIfPresent(String.self, forKey: $0)?.isEmpty == false
            }
        }
    }

    private struct ModelDetails: Decodable {
        struct Thinking: Decodable { let values: [Scalar]? }
        let capabilities: [String]?
        let model_info: [String: Scalar]?
        let thinking: Thinking?

        var contextLength: Int? {
            guard case .text(let architecture)? = model_info?["general.architecture"],
                  case .integer(let length)? = model_info?["\(architecture).context_length"], length > 0 else { return nil }
            return length
        }

        /// Off when the model can turn its thinking off. For a model that cannot, `false` also turns off the
        /// parser of Ollama, and the thinking would come as a part of the answer.
        var thinkingChoice: ThinkingChoice {
            guard capabilities?.contains("thinking") == true else { return .off }
            let values = thinking?.values ?? []
            if values.contains(.bool(false)) { return .off }
            for case .text(let level) in values { return .level(level) }
            return .on
        }
    }

    /// `model_info` and the thinking values mix types.
    private enum Scalar: Decodable, Equatable {
        case bool(Bool), integer(Int), text(String), other

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(Bool.self) { self = .bool(value) }
            else if let value = try? container.decode(Int.self) { self = .integer(value) }
            else if let value = try? container.decode(String.self) { self = .text(value) }
            else { self = .other }
        }
    }

    private enum ThinkingChoice: Encodable, Equatable {
        case off, on, level(String)

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .off: try container.encode(false)
            case .on: try container.encode(true)
            case .level(let level): try container.encode(level)
            }
        }
    }

    private struct ChatBody: Encodable {
        struct Message: Encodable {
            let role = "user"
            let content: String
        }
        struct Options: Encodable {
            let num_ctx: Int
            let num_predict: Int
        }

        let model: String
        let messages: [Message]
        /// Keeps `chatTimeout` a limit for silence. Without it, the server sends its first byte at the end.
        let stream = true
        /// With both off, Ollama refuses a prompt that does not fit, and never drops its start.
        let truncate = false
        let shift = false
        let think: ThinkingChoice
        let options: Options
    }
}

/// Reads the streamed reply of `/api/chat`: one JSON object on each line.
enum OllamaReply {
    private struct Line: Decodable {
        struct Message: Decodable {
            let content: String?
            let thinking: String?
        }
        let message: Message?
        let done: Bool?
        let done_reason: String?
        let prompt_eval_count: Int?
        let eval_count: Int?
        let error: String?
    }

    /// Only a reply that Ollama marks as finished counts, so that a cut answer never becomes a short summary.
    /// A full `context` counts as cut too, in case a server drops a part of the text and still says "stop".
    static func text(in data: Data, model: String, context: Int) throws -> String {
        var content = ""
        var thinkingHasItsOwnField = false
        var contextIsFull = false
        var doneReason: String??
        for bytes in data.split(separator: UInt8(ascii: "\n")) {
            guard let line = try? JSONDecoder().decode(Line.self, from: bytes) else { throw OllamaError.unreadableReply }
            if let error = line.error { throw failure(status: nil, message: error, model: model) }
            content += line.message?.content ?? ""
            if line.message?.thinking?.isEmpty == false { thinkingHasItsOwnField = true }
            if line.done == true {
                doneReason = .some(line.done_reason)
                if let read = line.prompt_eval_count, let written = line.eval_count { contextIsFull = read + written >= context }
            }
        }
        guard let doneReason else { throw OllamaError.connectionLost }
        switch doneReason {
        case "stop": break
        case "length": throw OllamaError.incomplete
        default: throw OllamaError.unreadableReply
        }
        if contextIsFull { throw OllamaError.incomplete }
        if thinkingHasItsOwnField { return content }
        guard let answer = OllamaThinking.removed(from: content) else { throw OllamaError.thinkingInAnswer(model: model) }
        return answer
    }

    /// The texts of the different Ollama engines for a prompt that does not fit all have one of these words.
    /// The status is no help: it is 400 for most of them and can be 500 for MLX models.
    static func failure(status: Int?, message: String, model: String) -> OllamaError {
        let tooLong = ["context length", "context size"].contains { message.localizedCaseInsensitiveContains($0) }
        return tooLong ? .promptTooLong(model: model) : .rejected(status: status, message: message)
    }
}
