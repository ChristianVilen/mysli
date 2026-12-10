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
    private let unreadable = OSAllocatedUnfairLock(initialState: Set<LLMProvider>())

    init(_ keys: [LLMProvider: String] = [:]) { self.keys = InMemoryAPIKeyStore(keys) }

    var reads: [LLMProvider: Int] { counts.withLock { $0 } }

    func lock() { locked.withLock { $0 = true } }

    /// A read of these providers throws, like a Keychain read after a denied macOS prompt.
    func failReads(of providers: Set<LLMProvider>) { unreadable.withLock { $0 = providers } }

    func key(for provider: LLMProvider) throws -> String? {
        counts.withLock { $0[provider, default: 0] += 1 }
        if unreadable.withLock({ $0.contains(provider) }) { throw Locked() }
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
            let found = await keys.store.savedProviders()
            XCTAssertEqual(found.saved, [.anthropic])
        }

        XCTAssertTrue(keys.hasLoaded)
        XCTAssertEqual(keys.saved, [.anthropic])
        XCTAssertEqual(keys.keyState(for: .anthropic), .saved)
        XCTAssertEqual(store.reads, [.anthropic: 1, .google: 1])
        XCTAssertEqual(changes, 1)
    }

    func testASaveChangesSavedAndTellsTheObserversWithoutAnotherRead() async {
        await keys.load()
        let result = await keys.save(" AIza-new \n", for: .google)

        XCTAssertEqual(result, .works)
        XCTAssertEqual(keys.saved, [.anthropic, .google])
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(try keys.store.key(for: .google), "AIza-new")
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
        XCTAssertEqual(keys.keyState(for: .anthropic), .missing)
        XCTAssertEqual(changes, 2)
        XCTAssertNil(try keys.store.key(for: .anthropic))
        XCTAssertEqual(store.reads, [.anthropic: 1, .google: 1])
    }

    func testTheRejectedMarkLastsUntilTheAPIAcceptsTheKeyOrItIsSavedAgain() async {
        await keys.load()
        keys.markKeyRejected(for: .anthropic)
        keys.markKeyRejected(for: .anthropic)
        XCTAssertEqual(keys.keyState(for: .anthropic), .rejected)
        XCTAssertEqual(changes, 2)

        keys.markKeyAccepted(for: .anthropic)
        XCTAssertEqual(keys.keyState(for: .anthropic), .saved)
        keys.markKeyRejected(for: .anthropic)
        _ = await keys.save("AIza-key", for: .google)
        XCTAssertEqual(keys.keyState(for: .anthropic), .rejected, "a Google key does not change the Claude key")
        keys.markKeyRejected(for: .google)
        XCTAssertEqual(keys.keyState(for: .google), .rejected)
        _ = await keys.save("sk-new", for: .anthropic)
        XCTAssertEqual(keys.keyState(for: .anthropic), .saved)
        XCTAssertEqual(keys.keyState(for: .google), .rejected, "an Anthropic save does not change the Google key")
        keys.markKeyAccepted(for: .google)
        XCTAssertEqual(keys.keyState(for: .google), .saved)
    }

    func testAnUnreadableKeyIsReadAgainOnlyByARetry() async {
        store.failReads(of: [.anthropic])
        await keys.load()
        await keys.load()

        XCTAssertEqual(keys.unreadable, [.anthropic])
        XCTAssertEqual(keys.saved, [])
        XCTAssertEqual(store.reads, [.anthropic: 1, .google: 1])

        store.failReads(of: [])
        await keys.retryUnreadable()

        XCTAssertEqual(keys.unreadable, [])
        XCTAssertEqual(keys.saved, [.anthropic])
        XCTAssertEqual(changes, 2)
    }

    func testTheRejectedMarkNeedsASavedKey() async {
        makeKeys(CountingKeyStore())
        await keys.load()
        keys.markKeyRejected(for: .anthropic)
        keys.markKeyRejected(for: .google)

        XCTAssertEqual(keys.keyState(for: .anthropic), .missing)
        XCTAssertEqual(keys.keyState(for: .google), .missing)
        XCTAssertEqual(changes, 1)
    }
}

final class CachedAPIKeyStoreTests: XCTestCase {
    func testASaveOrARemoveWritesThroughAndNeedsNoRead() throws {
        let wrapped = CountingKeyStore()
        let cached = CachedAPIKeyStore(wrapped)

        try cached.save(" AIza-key \n", for: .google)
        XCTAssertEqual(wrapped.keys.key(for: .google), "AIza-key")
        XCTAssertEqual(try cached.key(for: .google), "AIza-key")
        try cached.save(" ", for: .google)
        XCTAssertNil(wrapped.keys.key(for: .google))
        XCTAssertNil(try cached.key(for: .google))
        try cached.save("sk-key", for: .anthropic)
        try cached.remove(for: .anthropic)
        XCTAssertNil(wrapped.keys.key(for: .anthropic))
        XCTAssertNil(try cached.key(for: .anthropic))
        XCTAssertEqual(wrapped.reads, [:])
    }

    func testAFailedWriteKeepsTheKeyInMemory() throws {
        let wrapped = CountingKeyStore([.anthropic: "sk-saved"])
        let cached = CachedAPIKeyStore(wrapped)
        XCTAssertEqual(try cached.key(for: .anthropic), "sk-saved")
        wrapped.lock()

        XCTAssertThrowsError(try cached.save("sk-new", for: .anthropic))
        XCTAssertThrowsError(try cached.remove(for: .anthropic))
        XCTAssertEqual(try cached.key(for: .anthropic), "sk-saved")
        XCTAssertEqual(wrapped.reads, [.anthropic: 1])
    }

    func testAFailedReadIsNotRemembered() throws {
        let wrapped = CountingKeyStore([.anthropic: "sk-saved"])
        let cached = CachedAPIKeyStore(wrapped)
        wrapped.failReads(of: [.anthropic])

        XCTAssertThrowsError(try cached.key(for: .anthropic))
        wrapped.failReads(of: [])
        XCTAssertEqual(try cached.key(for: .anthropic), "sk-saved")
        XCTAssertEqual(wrapped.reads, [.anthropic: 2])
    }
}
