import Foundation
import FoundationModels
import VoiceTypeCore

/// Stage 2 polish with Apple's ON-DEVICE foundation model (`SystemLanguageModel.default`).
/// Deliberately never uses `PrivateCloudComputeLanguageModel` (server-side); the App Sandbox has no
/// network entitlement anyway. Unavailable (and skipped) if Apple Intelligence is off or unsupported.
final class AppleIntelligencePolisher: Polisher, @unchecked Sendable {

    var isReady: Bool {
        if #available(macOS 26.0, *) { return SystemLanguageModel.default.isAvailable }
        return false
    }

    var statusText: String {
        guard #available(macOS 26.0, *) else { return "Needs macOS 26 or later" }
        switch SystemLanguageModel.default.availability {
        case .available: return "Apple on-device model: ready"
        case .unavailable(.appleIntelligenceNotEnabled): return "Turn on Apple Intelligence in System Settings to use AI polish"
        case .unavailable(.deviceNotEligible): return "This Mac doesn't support Apple Intelligence"
        case .unavailable(.modelNotReady): return "Apple's model is still downloading/preparing"
        case .unavailable: return "Apple on-device model unavailable"
        }
    }

    func warmUp() {
        guard #available(macOS 26.0, *), SystemLanguageModel.default.isAvailable else { return }
        LanguageModelSession(model: .default).prewarm()
    }

    /// A session set up with the instructions the next request will most likely have (no Hindi
    /// line), made while you speak and used once.
    private let lock = NSLock()
    private var ready: (instructions: String, session: AnyObject)?

    /// Call about once a second while recording. Apple's model slows down within seconds of idling:
    /// a polish after 5 s idle took 714 ms (median of 12), kept warm like this 454 ms.
    func keepWarm(instructions: String) {
        guard #available(macOS 26.0, *), SystemLanguageModel.default.isAvailable else { return }
        let session = lock.withLock { () -> LanguageModelSession in
            if let r = ready, r.instructions == instructions, let s = r.session as? LanguageModelSession { return s }
            let s = LanguageModelSession(model: .default, instructions: instructions)
            ready = (instructions, s)
            return s
        }
        session.prewarm()
    }

    func polish(_ request: PolishRequest) async throws -> String {
        guard #available(macOS 26.0, *) else { throw EngineError("Apple foundation model needs macOS 26") }
        let prepared = lock.withLock { () -> LanguageModelSession? in
            defer { ready = nil }
            return ready?.instructions == request.instructions ? ready?.session as? LanguageModelSession : nil
        }
        let session = prepared ?? LanguageModelSession(model: SystemLanguageModel.default, instructions: request.instructions)
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: request.maxOutputTokens)
        return try await session.respond(to: request.userMessage, options: options).content
    }
}
