import Network
import os
import XCTest
@testable import Mysli

// Run with: just test-contract
// Or directly: TEST_RUNNER_MYSLI_CONTRACT_TESTS=1 xcodebuild -project Mysli.xcodeproj -scheme Mysli -only-testing:MysliTests/URLSessionTransportContractTests test
//
// Sends one real request to a listener of this test on 127.0.0.1. Nothing leaves this Mac, and macOS asks for
// no permission.
final class URLSessionTransportContractTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        guard ProcessInfo.processInfo.environment["MYSLI_CONTRACT_TESTS"] == "1" else {
            throw XCTSkip("Opt-in macOS contract test. Run with `just test-contract`.")
        }
    }

    func testARedirectOfAServerOnThisMacComesBackAndIsNotFollowed() async throws {
        let server = try RedirectingServer()
        defer { server.stop() }
        let port = try await server.start()
        var request = URLRequest(url: OllamaChoice.url(port: port, path: "/api/chat"), method: "POST", timeout: .seconds(5))
        request.httpBody = Data("text".utf8)

        let (_, response) = try await URLSessionTransport().send(request)

        XCTAssertEqual(response.statusCode, 307)
        XCTAssertEqual(server.requestCount, 1)
    }
}

/// Answers each request with a 307 to itself.
private final class RedirectingServer: Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "RedirectingServer")
    private let requests = OSAllocatedUnfairLock(initialState: 0)

    var requestCount: Int { requests.withLock { $0 } }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// The port that the system picked.
    func start() async throws -> Int {
        listener.newConnectionHandler = { [self] in answer($0) }
        let states = AsyncStream<NWListener.State> { continuation in
            listener.stateUpdateHandler = { continuation.yield($0) }
        }
        listener.start(queue: queue)
        for await state in states {
            switch state {
            case .ready: return Int(try XCTUnwrap(listener.port).rawValue)
            case .failed(let error): throw error
            default: continue
            }
        }
        throw CancellationError()
    }

    func stop() { listener.cancel() }

    private func answer(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, _, _ in
            guard data != nil, let port = listener.port else { return connection.cancel() }
            requests.withLock { $0 += 1 }
            let reply = "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:\(port.rawValue)/api/chat\r\n"
                + "Content-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
