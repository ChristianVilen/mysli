import Foundation

/// Saves an API key after its provider checks it. A Keychain call can wait while macOS asks the
/// user for access, so every store call here runs off the main actor.
struct APIKeyEntry: Sendable {
    /// Returns when the provider accepts the key. Throws `LLMError`, or `CancellationError`.
    typealias Check = @Sendable (LLMProvider, String) async throws -> Void

    enum SaveResult: Equatable, Sendable {
        /// The provider accepted the key, and it is saved.
        case works
        /// The provider did not accept the key, so it is not saved.
        case rejected
        /// The check failed for another reason, such as no network, and the key is saved anyway.
        case savedUnchecked(LLMError)
        /// The store could not save the key. The text is the error of the store.
        case notSaved(String)
        /// The text was blank, or the check was cancelled. Nothing is saved.
        case skipped
    }

    let store: APIKeyStoring
    let check: Check

    static func providerCheck(transport: HTTPTransport) -> Check {
        let clients = LLMClients(transport: transport)
        return { provider, key in try await clients.checkKey(key, for: provider) }
    }

    @concurrent
    func save(_ text: String, for provider: LLMProvider) async -> SaveResult {
        // A blank key must never reach the store: saving one removes the saved key.
        guard let key = trimmedKey(text) else { return .skipped }
        var failure: LLMError?
        do {
            try await check(provider, key)
        } catch LLMError.invalidKey {
            return .rejected
        } catch let error as LLMError {
            failure = error
        } catch is CancellationError {
            return .skipped
        } catch {
            failure = .network(error.localizedDescription)
        }
        do {
            try store.save(key, for: provider)
        } catch {
            return .notSaved(error.localizedDescription)
        }
        return failure.map(SaveResult.savedUnchecked) ?? .works
    }

    @concurrent
    func remove(for provider: LLMProvider) async throws {
        try store.remove(for: provider)
    }
}
