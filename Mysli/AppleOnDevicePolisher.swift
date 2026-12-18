import Foundation
import FoundationModels

/// The only file in Mysli that imports FoundationModels. Runs entirely on-device with no tools,
/// no saved session, no network requests, no downloads, and no logging of dictation text.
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
