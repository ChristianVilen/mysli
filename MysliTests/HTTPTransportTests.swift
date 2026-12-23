import XCTest
@testable import Mysli

final class HTTPTransportTests: XCTestCase {
    func testARequestToThisMacUsesNoProxyAndFollowsNoRedirectAndOtherRequestsKeepTheirSession() async throws {
        let transport = URLSessionTransport()
        let local = URLRequest(url: OllamaChoice.url(port: 11434, path: "/api/chat"))
        let loopback = transport.session(for: local)
        XCTAssertEqual(try XCTUnwrap(loopback.configuration.connectionProxyDictionary).count, 0)

        let delegate = try XCTUnwrap(loopback.delegate as? RedirectRefuser)
        let elsewhere = URLRequest(url: URL(string: "https://example.com/")!)
        let response = try XCTUnwrap(HTTPURLResponse(url: local.url!, statusCode: 307, httpVersion: nil, headerFields: nil))
        // The task never starts, so this sends nothing.
        let next = await delegate.urlSession(loopback, task: loopback.dataTask(with: local),
                                             willPerformHTTPRedirection: response, newRequest: elsewhere)
        XCTAssertNil(next)

        for url in ["https://api.anthropic.com/v1/messages", "http://127.0.0.1.example.com/"] {
            let other = transport.session(for: URLRequest(url: URL(string: url)!))
            XCTAssertFalse(other === loopback, url)
            XCTAssertNil(other.delegate)
        }
    }
}
