import Foundation
import FoundationModels

enum OnDeviceModelError: Error, Equatable, Sendable {
    case unavailable
    case contextWindowExceeded
    case unsupportedLanguage
    case refused
    case failed
}

/// Shared abstraction over Apple's on-device language model for dictation polish and meeting summaries.
protocol OnDeviceLanguageModeling: Sendable {
    var isAvailable: Bool { get }
    var contextSize: Int { get }
    func respond(instructions: String, prompt: String) async throws -> String
}

/// Inert default used by tests and callers that do not wire the real on-device model.
struct UnavailableOnDeviceLanguageModel: OnDeviceLanguageModeling {
    var isAvailable: Bool { false }
    var contextSize: Int { 0 }
    func respond(instructions: String, prompt: String) async throws -> String {
        throw OnDeviceModelError.unavailable
    }
}

/// Uses a fresh session per request so nothing persists across dictations or meeting summaries,
/// and permissive guardrails so everyday speech is not refused.
struct AppleOnDevicePolisher: OnDeviceLanguageModeling {
    private static var model: SystemLanguageModel {
        SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    }

    var isAvailable: Bool {
        Self.model.isAvailable
    }

    var contextSize: Int {
        Self.model.contextSize
    }

    var availabilityDescription: String {
        String(describing: Self.model.availability)
    }

    func respond(instructions: String, prompt: String) async throws -> String {
        let model = Self.model
        guard model.isAvailable else { throw OnDeviceModelError.unavailable }
        let session = LanguageModelSession(model: model, instructions: instructions)
        do {
            let response = try await session.respond(to: prompt)
            return response.content
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.classify(error)
        }
    }

    private static func classify(_ error: any Error) -> OnDeviceModelError {
        // These two error types exist only in the macOS 27 SDK. CI and the release build use the
        // macOS 26 SDK with an older compiler, so the block must not reach that compiler.
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            if let error = error as? LanguageModelError {
                switch error {
                case .contextSizeExceeded: return .contextWindowExceeded
                case .guardrailViolation, .refusal: return .refused
                case .unsupportedLanguageOrLocale: return .unsupportedLanguage
                default: return .failed
                }
            }
            if let error = error as? SystemLanguageModel.Error {
                switch error {
                case .assetsUnavailable: return .unavailable
                @unknown default: return .failed
                }
            }
        }
        #endif
        if let error = error as? LanguageModelSession.GenerationError {
            switch error {
            case .exceededContextWindowSize: return .contextWindowExceeded
            case .assetsUnavailable: return .unavailable
            case .guardrailViolation, .refusal: return .refused
            case .unsupportedLanguageOrLocale: return .unsupportedLanguage
            case .unsupportedGuide, .decodingFailure, .rateLimited, .concurrentRequests: return .failed
            @unknown default: return .failed
            }
        }
        return .failed
    }
}
