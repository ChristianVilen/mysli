import Foundation

protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func sendWithoutRedirects(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// No cache, no cookies, and no stored credentials, so a request carries only what Mysli puts in it,
/// and no reply stays on disk. A request to 127.0.0.1 stays on this Mac: it uses no proxy, and it follows no
/// redirect, so a 3xx reply comes back as it is. Only that exact host gets this session, not "localhost".
struct URLSessionTransport: HTTPTransport {
    private let session: URLSession
    private static let direct = URLSession(configuration: configuration(), delegate: RedirectRefuser(), delegateQueue: nil)
    private let loopbackSession: URLSession

    init() {
        session = URLSession(configuration: Self.configuration())
        let loopback = Self.configuration()
        // An empty dictionary means no proxy. Nil means the proxy settings of macOS.
        loopback.connectionProxyDictionary = [:]
        loopbackSession = URLSession(configuration: loopback, delegate: RedirectRefuser(), delegateQueue: nil)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session(for: request).data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, response)
    }

    func sendWithoutRedirects(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let session = request.url?.host() == OllamaChoice.host ? loopbackSession : Self.direct
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, response)
    }

    func session(for request: URLRequest) -> URLSession {
        request.url?.host() == OllamaChoice.host ? loopbackSession : session
    }

    private static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        return configuration
    }
}

final class RedirectRefuser: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

extension HTTPTransport {
    /// Test transports return the reply directly.
    func sendWithoutRedirects(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await send(request)
    }

    /// The body of a 2xx reply. Throws `CancellationError` when the task is cancelled, and otherwise
    /// `LLMError`: `.timedOut` or `.network` when no reply came, and `failure(status, body)` for
    /// any other status.
    func exchange(_ request: URLRequest, followRedirects: Bool = true, failure: (_ status: Int, _ body: Data) -> LLMError) async throws -> Data {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await (followRedirects ? send(request) : sendWithoutRedirects(request))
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
