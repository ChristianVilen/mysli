import Foundation
import os
import Security

/// The API key of each provider. A key never goes to UserDefaults, a file, or a log.
protocol APIKeyStoring: Sendable {
    func key(for provider: LLMProvider) -> String?
    /// Trims the key first. An empty key removes the saved one.
    func save(_ key: String, for provider: LLMProvider) throws
    func remove(for provider: LLMProvider) throws
}

/// Generic passwords in the login keychain, one for each provider.
struct KeychainAPIKeyStore: APIKeyStoring {
    static let service = "io.github.christianvilen.mysli.api-keys"

    func key(for provider: LLMProvider) -> String? {
        var query = Self.query(provider)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return trimmedKey(String(decoding: data, as: UTF8.self))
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
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func remove(for provider: LLMProvider) throws {
        let status = SecItemDelete(Self.query(provider) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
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

/// Reads each key from the wrapped store one time and then answers from memory, so a Keychain prompt
/// that the user answered with Allow, not Always Allow, does not come back at each use. A save or a
/// remove writes through and then changes the memory, with no second read.
final class CachedAPIKeyStore: APIKeyStoring {
    private struct Memory {
        var read: Set<LLMProvider> = []
        var keys: [LLMProvider: String] = [:]
    }

    private let wrapped: APIKeyStoring
    private let memory = OSAllocatedUnfairLock(initialState: Memory())

    init(_ wrapped: APIKeyStoring) {
        self.wrapped = wrapped
    }

    func key(for provider: LLMProvider) -> String? {
        let (isRead, key) = memory.withLock { ($0.read.contains(provider), $0.keys[provider]) }
        if isRead { return key }
        // The lock is free during the read, which can wait for a Keychain prompt. So two first reads
        // can both read the store, and a save or a remove that ends during the read wins.
        let found = wrapped.key(for: provider)
        return memory.withLock { memory in
            if memory.read.insert(provider).inserted { memory.keys[provider] = found }
            return memory.keys[provider]
        }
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

/// Whether a Claude API key is saved, and whether the last dictation request said that it is not valid.
enum DictationClaudeKey: Equatable {
    case missing
    case saved
    /// The last API request said that the key is not valid. The key is still used.
    case rejected
}

/// The one owner of the saved-key state for windows, menus, and dictation. `store` answers off the
/// main actor with the key itself, and reads the Keychain only one time for each provider.
@MainActor
final class APIKeys {
    let store: any APIKeyStoring
    private let entry: APIKeyEntry
    private(set) var saved: Set<LLMProvider> = []
    /// Until the first read ends, nobody knows which keys are saved, so the pages show no key state.
    private(set) var hasLoaded = false
    private var claudeKeyRejected = false
    private var loading: Task<Void, Never>?
    private var observers: [@MainActor () -> Void] = []

    init(store: APIKeyStoring, check: @escaping APIKeyEntry.Check) {
        let cached = CachedAPIKeyStore(store)
        self.store = cached
        entry = APIKeyEntry(store: cached, check: check)
    }

    var claudeKey: DictationClaudeKey {
        guard saved.contains(.anthropic) else { return .missing }
        return claudeKeyRejected ? .rejected : .saved
    }

    /// Runs after each change of `saved`, `hasLoaded`, or `claudeKey`, in the order of the calls.
    func addObserver(_ observer: @escaping @MainActor () -> Void) {
        observers.append(observer)
    }

    /// Reads which providers have a saved key. Only the first call reads; later calls wait for it.
    func load() async {
        if loading == nil {
            loading = Task { [weak self, store] in
                let found = await store.savedProviders()
                guard let self else { return }
                saved = found
                hasLoaded = true
                notifyObservers()
            }
        }
        await loading?.value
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

    /// Dictation calls this when the Claude API said that the saved key is not valid.
    func markClaudeKeyRejected() {
        guard saved.contains(.anthropic), !claudeKeyRejected else { return }
        claudeKeyRejected = true
        notifyObservers()
    }

    /// Dictation calls this when the Claude API accepted the saved key.
    func markClaudeKeyAccepted() {
        guard claudeKeyRejected else { return }
        claudeKeyRejected = false
        notifyObservers()
    }

    private func changed(_ provider: LLMProvider, isSaved: Bool) {
        if isSaved { saved.insert(provider) } else { saved.remove(provider) }
        if provider == .anthropic { claudeKeyRejected = false }
        notifyObservers()
    }

    private func notifyObservers() {
        for observer in observers { observer() }
    }
}

extension APIKeyStoring {
    /// The providers that have a saved key. A Keychain read can wait while macOS asks the user for
    /// access, so it never runs on the main actor.
    @concurrent
    func savedProviders() async -> Set<LLMProvider> {
        Set(LLMProvider.allCases.filter { key(for: $0) != nil })
    }
}

/// The key without the spaces and line breaks around it, or nil when nothing is left.
func trimmedKey(_ key: String) -> String? {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}
