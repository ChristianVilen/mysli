import Foundation

/// The models of the Ollama server on this Mac, for the AI page. In memory only. It asks the server only
/// at `refresh()`, never on a timer.
@MainActor
final class OllamaModels {
    enum State: Equatable {
        case idle
        /// With the list that the same port gave before, if any.
        case loading(last: [String]?)
        case loaded([String])
        case failed(OllamaError)

        /// Nil when no list is known.
        var names: [String]? {
            switch self {
            case .loaded(let names): names
            case .loading(let last): last
            case .idle, .failed: nil
            }
        }
    }

    private struct NoServer: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.cannotConnectToHost) }
    }

    /// For tests, previews, and the isolated UI-test app. A refresh sends no request and always fails. A new
    /// object for each use, because a refresh changes it.
    static var inert: OllamaModels { OllamaModels(transport: NoServer(), port: { OllamaChoice.defaultPort }) }

    private(set) var state: State = .idle
    private let client: OllamaClient
    private let port: () -> Int
    private var askedPort: Int?
    private var task: Task<Void, Never>?
    private var observers: [() -> Void] = []

    init(transport: HTTPTransport, port: @escaping () -> Int) {
        client = OllamaClient(transport: transport)
        self.port = port
    }

    func addObserver(_ observer: @escaping () -> Void) {
        observers.append(observer)
    }

    /// Asks the server at the current port. The answer of an earlier call never shows after this one.
    /// Returns the running task, so that tests can wait for it.
    @discardableResult
    func refresh() -> Task<Void, Never> {
        task?.cancel()
        let port = port()
        let last = port == askedPort ? state.names : nil
        askedPort = port
        show(.loading(last: last))
        let started = Task { [client] in
            let result: State
            do {
                result = .loaded(try await client.models(port: port))
            } catch let error as OllamaError {
                result = .failed(error)
            } catch {
                // A server that accepts the connection and never answers does not work either.
                result = .failed(.notRunning(port: port))
            }
            if !Task.isCancelled { show(result) }
        }
        task = started
        return started
    }

    private func show(_ state: State) {
        self.state = state
        for observer in observers { observer() }
    }
}
