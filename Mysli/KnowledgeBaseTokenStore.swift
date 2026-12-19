import Foundation
import os
import Security

/// Per-knowledge-base credentials stored outside UserDefaults, files, and logs.
protocol KnowledgeBaseTokenStoring: Sendable {
    /// Nil only when no token is saved. Throws when the store could not read the token, for example
    /// because the user denied a macOS Keychain prompt.
    func token(for profileID: UUID) throws -> String?
    /// Trims the token first. An empty token removes the saved one.
    func save(_ token: String, for profileID: UUID) throws
    func remove(for profileID: UUID) throws
}

enum KnowledgeBaseTokenState: Equatable, Sendable {
    case missing
    case saved
    case unreadable
}

/// Generic passwords in the login keychain, one per cloud knowledge base profile.
/// Never call on the main actor.
struct KeychainKnowledgeBaseTokenStore: KnowledgeBaseTokenStoring {
    static let service = "io.github.christianvilen.mysli.kb-tokens"

    func token(for profileID: UUID) throws -> String? {
        var query = Self.query(profileID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            return (result as? Data).flatMap { trimmedKey(String(decoding: $0, as: UTF8.self)) }
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError(status: status)
        }
    }

    func save(_ token: String, for profileID: UUID) throws {
        guard let cleaned = trimmedKey(token) else { return try remove(for: profileID) }
        let data = Data(cleaned.utf8)
        var status = SecItemUpdate(Self.query(profileID) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = Self.query(profileID)
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "Mysli knowledge base token"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func remove(for profileID: UUID) throws {
        let status = SecItemDelete(Self.query(profileID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    private static func query(_ profileID: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: profileID.uuidString]
    }
}

/// Ephemeral token store for previews, the isolated UI-test app, and unit tests.
final class InMemoryKnowledgeBaseTokenStore: KnowledgeBaseTokenStoring {
    private let tokens: OSAllocatedUnfairLock<[UUID: String]>

    init(_ tokens: [UUID: String] = [:]) {
        var cleaned: [UUID: String] = [:]
        for (id, value) in tokens {
            if let trimmed = trimmedKey(value) { cleaned[id] = trimmed }
        }
        self.tokens = OSAllocatedUnfairLock(initialState: cleaned)
    }

    func token(for profileID: UUID) -> String? {
        tokens.withLock { $0[profileID] }
    }

    func save(_ token: String, for profileID: UUID) throws {
        let cleaned = trimmedKey(token)
        tokens.withLock { $0[profileID] = cleaned }
    }

    func remove(for profileID: UUID) throws {
        tokens.withLock { $0[profileID] = nil }
    }
}

/// Reads each token from the wrapped store until a read succeeds, then answers from memory so a
/// Keychain prompt does not repeat on every request. Failed reads are never cached as missing, so
/// a subsequent `token(for:)` retries while `cachedToken(for:)` reads memory only. Saves and removes
/// write through and update memory without a second read.
final class CachedKnowledgeBaseTokenStore: KnowledgeBaseTokenStoring {
    typealias OnRead = @Sendable (UUID, Bool) -> Void

    private struct Memory {
        var read: Set<UUID> = []
        var tokens: [UUID: String] = [:]
        var onRead: OnRead?
    }

    private let wrapped: any KnowledgeBaseTokenStoring
    private let memory: OSAllocatedUnfairLock<Memory>

    init(_ wrapped: any KnowledgeBaseTokenStoring, onRead: OnRead? = nil) {
        self.wrapped = wrapped
        self.memory = OSAllocatedUnfairLock(initialState: Memory(onRead: onRead))
    }

    func setOnRead(_ onRead: @escaping OnRead) {
        memory.withLock { $0.onRead = onRead }
    }

    /// Returns the token already held in memory without reading the wrapped store.
    func cachedToken(for profileID: UUID) -> String? {
        memory.withLock { $0.tokens[profileID] }
    }

    func token(for profileID: UUID) throws -> String? {
        let (isRead, cached) = memory.withLock { ($0.read.contains(profileID), $0.tokens[profileID]) }
        if isRead { return cached }
        let found = try wrapped.token(for: profileID)
        let (inserted, current, callback) = memory.withLock { memory -> (Bool, String?, OnRead?) in
            let inserted = memory.read.insert(profileID).inserted
            if inserted { memory.tokens[profileID] = found }
            return (inserted, memory.tokens[profileID], memory.onRead)
        }
        if inserted { callback?(profileID, current != nil) }
        return current
    }

    func save(_ token: String, for profileID: UUID) throws {
        try wrapped.save(token, for: profileID)
        remember(trimmedKey(token), for: profileID)
    }

    func remove(for profileID: UUID) throws {
        try wrapped.remove(for: profileID)
        remember(nil, for: profileID)
    }

    private func remember(_ token: String?, for profileID: UUID) {
        memory.withLock { memory in
            memory.read.insert(profileID)
            memory.tokens[profileID] = token
        }
    }
}

extension KnowledgeBaseTokenStoring {
    /// Checks token presence off the main actor so a Keychain prompt never blocks UI.
    @concurrent
    func readState(for profileID: UUID) async -> KnowledgeBaseTokenState {
        do {
            return try token(for: profileID) != nil ? .saved : .missing
        } catch {
            return .unreadable
        }
    }

    @concurrent
    func saveAsync(_ token: String, for profileID: UUID) async throws {
        try save(token, for: profileID)
    }

    @concurrent
    func removeAsync(for profileID: UUID) async throws {
        try remove(for: profileID)
    }
}
