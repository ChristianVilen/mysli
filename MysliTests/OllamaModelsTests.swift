import XCTest
@testable import Mysli

@MainActor
final class OllamaModelsTests: XCTestCase {
    /// Answers the first port only after `held` resumes, also when its task is cancelled.
    @MainActor
    private final class LateTransport: HTTPTransport {
        let held = DictationTestGate<Void>()
        let first = FakeOllamaTransport(tags: #"{"models":[{"name":"old"}]}"#)
        let second = FakeOllamaTransport(tags: #"{"models":[{"name":"new"}]}"#)

        nonisolated func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            guard request.url?.port == 1 else { return try await second.send(request) }
            if request.url?.path == "/api/tags" { await held.value() }
            return try await first.send(request)
        }
    }

    func testALateAnswerOfTheOldPortNeverShows() async {
        let transport = LateTransport()
        var port = 1
        let sut = OllamaModels(transport: transport, port: { port })
        let old = sut.refresh()
        XCTAssertEqual(sut.state, .loading(last: nil))
        await transport.held.waitUntilEntered()

        port = 2
        await sut.refresh().value
        XCTAssertEqual(sut.state, .loaded(["new"]))

        transport.held.resume(())
        await old.value
        XCTAssertEqual(sut.state, .loaded(["new"]))
    }

    func testTheLastListStaysDuringARefreshOfTheSamePortOnly() async {
        var port = 1
        let sut = OllamaModels(transport: FakeOllamaTransport(tags: #"{"models":[{"name":"a"}]}"#), port: { port })
        await sut.refresh().value
        sut.refresh()
        XCTAssertEqual(sut.state, .loading(last: ["a"]))
        await sut.refresh().value
        XCTAssertEqual(sut.state, .loaded(["a"]))

        port = 2
        let other = sut.refresh()
        XCTAssertEqual(sut.state, .loading(last: nil))
        await other.value
    }

    func testAServerThatDoesNotAnswerCountsAsNotRunning() async {
        for error in [URLError(.cannotConnectToHost), URLError(.timedOut)] {
            let transport = FakeOllamaTransport()
            transport.fail("/api/version", with: error)
            let sut = OllamaModels(transport: transport, port: { 11500 })
            await sut.refresh().value
            XCTAssertEqual(sut.state, .failed(.notRunning(port: 11500)))
        }
    }
}
