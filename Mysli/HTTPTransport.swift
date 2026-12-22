import Foundation

protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// No cache, no cookies, and no stored credentials, so a request carries only what Mysli puts in it,
/// and no reply stays on disk.
struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, response)
    }
}

extension HTTPTransport {
    /// The body of a 2xx reply. Throws `CancellationError` when the task is cancelled, and otherwise
    /// `LLMError`: `.timedOut` or `.network` when no reply came, and `failure(status, body)` for
    /// any other status.
    func exchange(_ request: URLRequest, failure: (_ status: Int, _ body: Data) -> LLMError) async throws -> Data {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await send(request)
        } catch {
            // URLSession reports a cancelled task as URLError(.cancelled), not CancellationError.
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            Log.app.error("Request to \(request.url?.host() ?? "no host", privacy: .public) got no reply: \(ErrorTag(error))")
            if (error as? URLError)?.code == .timedOut { throw LLMError.timedOut }
            throw LLMError.network(error.localizedDescription)
        }
        guard (200..<300).contains(response.statusCode) else { throw failure(response.statusCode, data) }
        return data
    }
}

extension URLRequest {
    init(url: URL, method: String, timeout: Duration) {
        self.init(url: url)
        httpMethod = method
        // URLSession counts this as time without data, not as total time. A reply without streaming
        // sends its data only at the end, so this also limits the whole request.
        timeoutInterval = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
    }
}

extension LLMError {
    /// The `error.message` of an error body. Anthropic and Google both put it there.
    static func providerMessage(in body: Data) -> String {
        struct Body: Decodable {
            struct Detail: Decodable { let message: String? }
            let error: Detail?
        }
        return (try? JSONDecoder().decode(Body.self, from: body))?.error?.message ?? ""
    }
}
