import XCTest
import os
@testable import Mysli

private struct LockedKeychain: APIKeyStoring {
    struct Locked: LocalizedError {
        var errorDescription: String? { "The keychain is locked." }
    }

    func key(for provider: LLMProvider) -> String? { nil }
    func save(_ key: String, for provider: LLMProvider) throws { throw Locked() }
    func remove(for provider: LLMProvider) throws { throw Locked() }
}

final class APIKeyEntryTests: XCTestCase {
    private var store: InMemoryAPIKeyStore!
    private var checks: OSAllocatedUnfairLock<[String]>!

    override func setUp() {
        super.setUp()
        store = InMemoryAPIKeyStore()
        checks = OSAllocatedUnfairLock(initialState: [])
    }

    private func entry(failing failure: Error? = nil, store: APIKeyStoring? = nil) -> APIKeyEntry {
        let checks = checks!
        return APIKeyEntry(store: store ?? self.store, check: { provider, key in
            checks.withLock { $0.append("\(provider.rawValue) \(key)") }
            if let failure { throw failure }
        })
    }

    private var checked: [String] { checks.withLock { $0 } }

    func testAKeyThatWorksIsSavedForItsProvider() async {
        let result = await entry().save("sk-works", for: .anthropic)

        XCTAssertEqual(result, .works)
        XCTAssertEqual(checked, ["anthropic sk-works"])
        XCTAssertEqual(store.key(for: .anthropic), "sk-works")
        XCTAssertNil(store.key(for: .google))
    }

    func testAKeyThatTheProviderDoesNotAcceptIsNotSaved() async {
        let result = await entry(failing: LLMError.invalidKey).save("AIza-wrong", for: .google)

        XCTAssertEqual(result, .rejected)
        XCTAssertNil(store.key(for: .google))
    }

    func testAKeyIsSavedWhenTheCheckFailsForAnotherReason() async throws {
        for failure in [LLMError.rateLimited, .network("offline"), .timedOut, .unavailable(status: 503),
                        .rejected(status: 400, message: "bad request")] {
            try store.remove(for: .google)
            let result = await entry(failing: failure).save("AIza-key", for: .google)

            XCTAssertEqual(result, .savedUnchecked(failure))
            XCTAssertEqual(store.key(for: .google), "AIza-key", "\(failure)")
        }
    }

    func testAStoreErrorSavesNothingAndSaysWhy() async {
        let works = await entry(store: LockedKeychain()).save("sk-key", for: .anthropic)
        let unchecked = await entry(failing: LLMError.timedOut, store: LockedKeychain()).save("sk-key", for: .anthropic)

        XCTAssertEqual(works, .notSaved("The keychain is locked."))
        XCTAssertEqual(unchecked, .notSaved("The keychain is locked."))
    }

    func testACancelledCheckSavesNothing() async {
        let result = await entry(failing: CancellationError()).save("sk-key", for: .anthropic)

        XCTAssertEqual(result, .skipped)
        XCTAssertNil(store.key(for: .anthropic))
    }

    func testTheKeyIsTrimmedAndBlankTextNeitherChecksNorRemovesTheSavedKey() async {
        let padded = await entry().save("  sk-padded \n", for: .anthropic)
        let blank = await entry().save(" \n\t", for: .anthropic)

        XCTAssertEqual(padded, .works)
        XCTAssertEqual(blank, .skipped)
        XCTAssertEqual(checked, ["anthropic sk-padded"])
        XCTAssertEqual(store.key(for: .anthropic), "sk-padded")
    }

    func testRemoveDeletesOnlyThatKeyWithoutACheck() async throws {
        try store.save("sk-key", for: .anthropic)
        try store.save("AIza-key", for: .google)

        try await entry().remove(for: .anthropic)

        XCTAssertNil(store.key(for: .anthropic))
        XCTAssertEqual(store.key(for: .google), "AIza-key")
        XCTAssertEqual(checked, [])
    }
}
