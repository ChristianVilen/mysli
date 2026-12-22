import Foundation
import os
import Security

/// The API key of each provider. A key never goes to UserDefaults, a file, or a log.
protocol APIKeyStoring: Sendable {
    /// Nil only when no key is saved. Throws when the store could not read the key, for example
    /// because the user denied the macOS prompt.
    func key(for provider: LLMProvider) throws -> String?
    /// Trims the key first. An empty key removes the saved one.
    func save(_ key: String, for provider: LLMProvider) throws
    func remove(for provider: LLMProvider) throws
}

/// Generic passwords in the login keychain, one for each provider.
struct KeychainAPIKeyStore: APIKeyStoring {
    static let service = "io.github.christianvilen.mysli.api-keys"

    func key(for provider: LLMProvider) throws -> String? {
        var query = Self.query(provider)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess: return (result as? Data).flatMap { trimmedKey(String(decoding: $0, as: UTF8.self)) }
        case errSecItemNotFound: return nil
        default: throw Self.failure("read", provider, status)
        }
    }

    func save(_ key: String, for provider: LLMProvider) throws {
        guard let key = trimmedKey(key) else { return try remove(for: provider) }
        let data = Data(key.utf8)
        var status = SecItemUpdate(Self.query(provider) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = Self.query(provider)
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "Mysli \(provider.title) key"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Self.failure("save", provider, status) }
        Log.app.notice("Saved the \(provider.title, privacy: .public) key in the Keychain")
    }

    func remove(for provider: LLMProvider) throws {
        let status = SecItemDelete(Self.query(provider) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.failure("remove", provider, status) }
        Log.app.notice("Removed the \(provider.title, privacy: .public) key from the Keychain")
    }

    private static func failure(_ action: String, _ provider: LLMProvider, _ status: OSStatus) -> KeychainError {
        Log.app.error("Could not \(action, privacy: .public) the \(provider.title, privacy: .public) key in the Keychain (status \(status))")
        return KeychainError(status: status)
    }

    private static func query(_ provider: LLMProvider) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: provider.rawValue]
    }
}

struct KeychainError: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "The keychain answered with code \(status)."
    }
}

/// For previews, the isolated UI-test app, and tests. It forgets every key when it goes away.
final class InMemoryAPIKeyStore: APIKeyStoring {
    private let keys: OSAllocatedUnfairLock<[LLMProvider: String]>

    init(_ keys: [LLMProvider: String] = [:]) {
        self.keys = OSAllocatedUnfairLock(initialState: keys)
    }

    func key(for provider: LLMProvider) -> String? {
        keys.withLock { $0[provider] }
    }

    func save(_ key: String, for provider: LLMProvider) throws {
        let key = trimmedKey(key)
        keys.withLock { $0[provider] = key }
    }

    func remove(for provider: LLMProvider) throws {
        keys.withLock { $0[provider] = nil }
    }
}

/// Reads each key from the wrapped store until a read works, and then answers from memory, so a
/// Keychain prompt that the user answered with Allow, not Always Allow, does not come back at each use.
/// A read that throws is not remembered, so the next `key(for:)` call reads again, while `cachedKey(for:)`
/// never reads the wrapped store. A save or a remove writes through and updates memory with no second read.
final class CachedAPIKeyStore: APIKeyStoring {
    typealias OnRead = @Sendable (LLMProvider, Bool) -> Void

    private struct Memory {
        var read: Set<LLMProvider> = []
        var keys: [LLMProvider: String] = [:]
        var onRead: OnRead?
    }

    private let wrapped: APIKeyStoring
    private let memory: OSAllocatedUnfairLock<Memory>

    init(_ wrapped: APIKeyStoring, onRead: OnRead? = nil) {
        self.wrapped = wrapped
        memory = OSAllocatedUnfairLock(initialState: Memory(onRead: onRead))
    }

    func setOnRead(_ onRead: @escaping OnRead) {
        memory.withLock { $0.onRead = onRead }
    }

    /// Returns the key already held in memory without reading the wrapped store.
    func cachedKey(for provider: LLMProvider) -> String? {
        memory.withLock { $0.keys[provider] }
    }

    fileprivate func snapshot() -> (read: Set<LLMProvider>, saved: Set<LLMProvider>) {
        memory.withLock { ($0.read, Set($0.keys.keys)) }
    }

    func key(for provider: LLMProvider) throws -> String? {
        let (isRead, key) = memory.withLock { ($0.read.contains(provider), $0.keys[provider]) }
        if isRead { return key }
        // The lock is free during the read, which can wait for a Keychain prompt. So two first reads
        // can both read the store, and a save or a remove that ends during the read wins.
        let found = try wrapped.key(for: provider)
        let (inserted, current, callback) = memory.withLock { memory -> (Bool, String?, OnRead?) in
            let inserted = memory.read.insert(provider).inserted
            if inserted { memory.keys[provider] = found }
            return (inserted, memory.keys[provider], memory.onRead)
        }
        if inserted { callback?(provider, current != nil) }
        return current
    }

    func save(_ key: String, for provider: LLMProvider) throws {
        try wrapped.save(key, for: provider)
        remember(trimmedKey(key), for: provider)
    }

    func remove(for provider: LLMProvider) throws {
        try wrapped.remove(for: provider)
        remember(nil, for: provider)
    }

    private func remember(_ key: String?, for provider: LLMProvider) {
        memory.withLock { memory in
            memory.read.insert(provider)
            memory.keys[provider] = key
        }
    }
}

enum APIKeyState: Equatable {
    case missing
    case saved
    /// The last API request said that the key is not valid. The key is still used.
    case rejected
}

/// The one owner of the saved-key state for windows, menus, and dictation. `store` answers off the
/// main actor with the key itself, and reads the Keychain for each provider until one read works.
@MainActor
final class APIKeys {
    let store: any APIKeyStoring
    private let cached: CachedAPIKeyStore
    private let entry: APIKeyEntry
    private(set) var saved: Set<LLMProvider> = []
    /// The store could not read these keys, so nobody knows whether they are saved. Not in `saved`.
    private(set) var unreadable: Set<LLMProvider> = []
    /// Until the first read ends, nobody knows which keys are saved, so the pages show no key state.
    private(set) var hasLoaded = false
    private var rejectedKeys: Set<LLMProvider> = []
    private var loading: Task<Void, Never>?
    private var retrying: Task<Void, Never>?
    private var observers: [@MainActor () -> Void] = []

    init(store: APIKeyStoring, check: @escaping APIKeyEntry.Check) {
        let cached = CachedAPIKeyStore(store)
        self.cached = cached
        self.store = cached
        entry = APIKeyEntry(store: cached, check: check)
        cached.setOnRead { [weak self] provider, isSaved in
            Task { @MainActor [weak self] in
                self?.didReadKey(for: provider, isSaved: isSaved)
            }
        }
    }

    /// Returns the key already held in memory without reading the Keychain.
    nonisolated func cachedKey(for provider: LLMProvider) -> String? {
        cached.cachedKey(for: provider)
    }

    func keyState(for provider: LLMProvider) -> APIKeyState {
        guard saved.contains(provider) else { return .missing }
        return rejectedKeys.contains(provider) ? .rejected : .saved
    }

    /// Runs after each change of `saved`, `unreadable`, `hasLoaded`, or rejected key state, in the order of the calls.
    func addObserver(_ observer: @escaping @MainActor () -> Void) {
        observers.append(observer)
    }

    /// Reads which providers have a saved key. Only the first call reads; later calls wait for it.
    func load() async {
        if loading == nil {
            loading = Task { [weak self, store, cached] in
                let found = await store.savedProviders()
                guard let self else { return }
                let current = cached.snapshot()
                saved = found.saved.subtracting(current.read).union(current.saved)
                unreadable = found.unreadable.subtracting(current.read)
                hasLoaded = true
                notifyObservers()
            }
        }
        await loading?.value
    }

    /// Retries keys in `unreadable`, such as when the Mysli window opens. It can show the macOS Keychain
    /// prompt, so dictation never calls it. A call before the first read ends only waits for that read.
    func retryUnreadable() async {
        guard hasLoaded else { return await load() }
        if retrying == nil, !unreadable.isEmpty {
            retrying = Task { [weak self, store] in
                let found = await store.savedProviders()
                guard let self else { return }
                retrying = nil
                let before = (saved, unreadable)
                // A save or a remove during the read already took its provider out of `unreadable`, and wins.
                for provider in unreadable where !found.unreadable.contains(provider) {
                    unreadable.remove(provider)
                    if found.saved.contains(provider) { saved.insert(provider) }
                }
                if before != (saved, unreadable) { notifyObservers() }
            }
        }
        await retrying?.value
    }

    /// Checks the key with its provider, then saves it. It waits for the first read, so that the
    /// read cannot undo the save.
    func save(_ text: String, for provider: LLMProvider) async -> APIKeyEntry.SaveResult {
        await load()
        let result = await entry.save(text, for: provider)
        switch result {
        case .works, .savedUnchecked: changed(provider, isSaved: true)
        case .rejected, .notSaved, .skipped: break
        }
        return result
    }

    func remove(for provider: LLMProvider) async throws {
        await load()
        try await entry.remove(for: provider)
        changed(provider, isSaved: false)
    }

    func markKeyRejected(for provider: LLMProvider) {
        guard saved.contains(provider), rejectedKeys.insert(provider).inserted else { return }
        notifyObservers()
    }

    func markKeyAccepted(for provider: LLMProvider) {
        guard rejectedKeys.remove(provider) != nil else { return }
        notifyObservers()
    }

    private func didReadKey(for provider: LLMProvider, isSaved: Bool) {
        guard hasLoaded, unreadable.remove(provider) != nil else { return }
        if isSaved { saved.insert(provider) } else { saved.remove(provider) }
        notifyObservers()
    }

    private func changed(_ provider: LLMProvider, isSaved: Bool) {
        if isSaved { saved.insert(provider) } else { saved.remove(provider) }
        unreadable.remove(provider)
        rejectedKeys.remove(provider)
        notifyObservers()
    }

    private func notifyObservers() {
        for observer in observers { observer() }
    }
}

extension APIKeyStoring {
    /// The providers that have a saved key, and the providers whose key the store could not read. A
    /// Keychain read can wait while macOS asks the user for access, so it never runs on the main actor.
    @concurrent
    func savedProviders() async -> (saved: Set<LLMProvider>, unreadable: Set<LLMProvider>) {
        var saved: Set<LLMProvider> = []
        var unreadable: Set<LLMProvider> = []
        for provider in LLMProvider.allCases {
            do {
                if try key(for: provider) != nil { saved.insert(provider) }
            } catch {
                unreadable.insert(provider)
            }
        }
        return (saved, unreadable)
    }
}

func trimmedKey(_ key: String) -> String? {
    let stripped = String(key.unicodeScalars.filter {
        $0.properties.generalCategory != .control && !CharacterSet.newlines.contains($0)
    }).trimmingCharacters(in: .whitespacesAndNewlines)
    return stripped.isEmpty ? nil : stripped
}
