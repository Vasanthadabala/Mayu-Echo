import Foundation

/// What each Intelligence level really does for a kind of model, for the menu. The levels
/// are the same everywhere, but models take different settings: Gemini's thinking stops at
/// high, MLX models only think from Medium up, and GGUF models think as their template says.
nonisolated enum IntelligenceNotes {
    enum Family: Equatable, Sendable {
        /// MLX models on this Mac.
        case local
        /// GGUF models, run by llama.cpp. Only the reply length changes.
        case gguf
        case gemini
        /// Every other API.
        case api
    }

    static func family(of model: LLMModel, isGoogleGemini: Bool) -> Family {
        switch model.provider {
        case .mlx: return .local
        case .llamaCpp: return .gguf
        case .api: return isGoogleGemini ? .gemini : .api
        }
    }

    /// One line under the level's name. Nil for GGUF models, where the levels only change
    /// how long a reply can be.
    static func note(for level: LLMGenerationOptions.Intelligence, family: Family) -> String? {
        switch (family, level) {
        case (.local, .low):
            return "No thinking"
        case (.local, .medium):
            return "Thinks briefly"
        case (.local, .high):
            return "Thinks first"
        case (.local, .max):
            return "Thinks the longest"

        case (.gguf, _):
            return nil

        case (.gemini, .low):
            return "Thinks a little"
        case (.gemini, .medium):
            return "Thinks more"
        case (.gemini, .high):
            return "Thinks hard"
        case (.gemini, .max):
            // Gemini thinks at "high" for both.
            return "Same as High on Gemini"

        case (.api, .low):
            return "Quick answers"
        case (.api, .medium):
            return "Balanced"
        case (.api, .high):
            return "Thinks hard"
        case (.api, .max):
            return "Thinks hardest"
        }
    }

    /// Whether the level costs much more than the one below it on this kind of model.
    static func isCostly(_ level: LLMGenerationOptions.Intelligence, family: Family) -> Bool {
        level.caution != nil && !(family == .gemini && level == .max)
    }
}
