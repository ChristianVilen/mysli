import os
import XCTest
@testable import Mysli

/// Counts the reads of each provider, so a test can see how often Mysli would read the Keychain.
private final class CountingKeyStore: APIKeyStoring {
    struct Locked: Error {}

    /// The saved keys. Reading them here is not counted.
    let keys: InMemoryAPIKeyStore
    private let counts = OSAllocatedUnfairLock(initialState: [LLMProvider: Int]())
    private let locked = OSAllocatedUnfairLock(initialState: false)

    init(_ keys: [LLMProvider: String] = [:]) { self.keys = InMemoryAPIKeyStore(keys) }

    var reads: [LLMProvider: Int] { counts.withLock { $0 } }

    func lock() { locked.withLock { $0 = true } }

    func key(for provider: LLMProvider) -> String? {
        counts.withLock { $0[provider, default: 0] += 1 }
        return keys.key(for: provider)
    }

    func save(_ key: String, for provider: LLMProvider) throws {
        if locked.withLock({ $0 }) { throw Locked() }
        try keys.save(key, for: provider)
    }

    func remove(for provider: LLMProvider) throws {
        if locked.withLock({ $0 }) { throw Locked() }
        try keys.remove(for: provider)
    }
}

@MainActor
final class APIKeysTests: XCTestCase {
    private var store: CountingKeyStore!
    private var keys: APIKeys!
    private var changes = 0

    override func setUp() {
        super.setUp()
        makeKeys(CountingKeyStore([.anthropic: "sk-saved"]))
    }

    private func makeKeys(_ store: CountingKeyStore, check: @escaping APIKeyEntry.Check = { _, _ in }) {
        self.store = store
        keys = APIKeys(store: store, check: check)
        changes = 0
        keys.addObserver { [unowned self] in changes += 1 }
    }

    func testEachKeyIsReadOneTimeAcrossLoadsAndUses() async {
        XCTAssertFalse(keys.hasLoaded)
        async let first: Void = keys.load()
        async let second: Void = keys.load()
        _ = await (first, second)
        await keys.load()
        for _ in 0..<3 {
            let saved = await keys.store.savedProviders()
            XCTAssertEqual(saved, [.anthropic])
        }

        XCTAssertTrue(keys.hasLoaded)
        XCTAssertEqual(keys.saved, [.anthropic])
        XCTAssertEqual(keys.claudeKey, .saved)
        XCTAssertEqual(store.reads, [.anthropic: 1, .google: 1])
        XCTAssertEqual(changes, 1)
    }

    func testASaveChangesSavedAndTellsTheObserversWithoutAnotherRead() async {
        await keys.load()
        let result = await keys.save(" AIza-new \n", for: .google)

        XCTAssertEqual(result, .works)
        XCTAssertEqual(keys.saved, [.anthropic, .google])
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(keys.store.key(for: .google), "AIza-new")
        XCTAssertEqual(store.reads, [.anthropic: 1, .google: 1])
    }

    func testAKeyThatIsNotSavedChangesNothing() async {
        makeKeys(CountingKeyStore(), check: { _, _ in throw LLMError.invalidKey })
        await keys.load()
        let result = await keys.save("AIza-wrong", for: .google)

        XCTAssertEqual(result, .rejected)
        XCTAssertEqual(keys.saved, [])
        XCTAssertEqual(changes, 1)
    }

    func testARemoveChangesSavedAndTellsTheObserversWithoutAnotherRead() async throws {
        await keys.load()
        try await keys.remove(for: .anthropic)

        XCTAssertEqual(keys.saved, [])
        XCTAssertEqual(keys.claudeKey, .missing)
        XCTAssertEqual(changes, 2)
        XCTAssertNil(keys.store.key(for: .anthropic))
        XCTAssertEqual(store.reads, [.anthropic: 1, .google: 1])
    }

    func testTheRejectedMarkLastsUntilTheAPIAcceptsTheKeyOrItIsSavedAgain() async {
        await keys.load()
        keys.markClaudeKeyRejected()
        keys.markClaudeKeyRejected()
        XCTAssertEqual(keys.claudeKey, .rejected)
        XCTAssertEqual(changes, 2)

        keys.markClaudeKeyAccepted()
        XCTAssertEqual(keys.claudeKey, .saved)
        keys.markClaudeKeyRejected()
        _ = await keys.save("AIza-key", for: .google)
        XCTAssertEqual(keys.claudeKey, .rejected, "a Google key does not change the Claude key")
        _ = await keys.save("sk-new", for: .anthropic)
        XCTAssertEqual(keys.claudeKey, .saved)
    }

    func testTheRejectedMarkNeedsASavedClaudeKey() async {
        makeKeys(CountingKeyStore())
        await keys.load()
        keys.markClaudeKeyRejected()

        XCTAssertEqual(keys.claudeKey, .missing)
        XCTAssertEqual(changes, 1)
    }
}

final class CachedAPIKeyStoreTests: XCTestCase {
    func testASaveOrARemoveWritesThroughAndNeedsNoRead() throws {
        let wrapped = CountingKeyStore()
        let cached = CachedAPIKeyStore(wrapped)

        try cached.save(" AIza-key \n", for: .google)
        XCTAssertEqual(wrapped.keys.key(for: .google), "AIza-key")
        XCTAssertEqual(cached.key(for: .google), "AIza-key")
        try cached.save(" ", for: .google)
        XCTAssertNil(wrapped.keys.key(for: .google))
        XCTAssertNil(cached.key(for: .google))
        try cached.save("sk-key", for: .anthropic)
        try cached.remove(for: .anthropic)
        XCTAssertNil(wrapped.keys.key(for: .anthropic))
        XCTAssertNil(cached.key(for: .anthropic))
        XCTAssertEqual(wrapped.reads, [:])
    }

    func testAFailedWriteKeepsTheKeyInMemory() throws {
        let wrapped = CountingKeyStore([.anthropic: "sk-saved"])
        let cached = CachedAPIKeyStore(wrapped)
        XCTAssertEqual(cached.key(for: .anthropic), "sk-saved")
        wrapped.lock()

        XCTAssertThrowsError(try cached.save("sk-new", for: .anthropic))
        XCTAssertThrowsError(try cached.remove(for: .anthropic))
        XCTAssertEqual(cached.key(for: .anthropic), "sk-saved")
        XCTAssertEqual(wrapped.reads, [.anthropic: 1])
    }
}
