import Foundation
import FoundationModels

/// Uses a fresh session per request so nothing persists across dictations, and permissive guardrails
/// so everyday speech is not refused.
struct AppleOnDevicePolisher: OnDevicePolishing {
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

    func polish(instructions: String, prompt: String) async throws -> String {
        let model = Self.model
        guard model.isAvailable else { throw OnDevicePolishError.unavailable }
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

    private static func classify(_ error: any Error) -> OnDevicePolishError {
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
