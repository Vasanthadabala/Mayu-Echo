import Foundation

nonisolated struct LLMGenerationOptions: Codable, Hashable, Sendable {
    var temperature: Double
    var topP: Double
    var maxTokens: Int
    var repetitionPenalty: Double
    var intelligence: Intelligence

    init(
        temperature: Double = 0.2,
        topP: Double = 0.9,
        maxTokens: Int = 32_768,
        repetitionPenalty: Double = 1.05,
        intelligence: Intelligence = .medium
    ) {
        self.temperature = temperature
        self.topP = topP
        self.maxTokens = maxTokens
        self.repetitionPenalty = repetitionPenalty
        self.intelligence = intelligence
    }

    enum Intelligence: String, Codable, CaseIterable, Hashable, Sendable {
        case low = "Low"
        case medium = "Medium"
        case high = "High"
        case extraHigh = "Max"

        /// How hard to think, for models that let you choose.
        var effort: ReasoningEffort {
            switch self {
            case .low: return .low
            case .medium: return .medium
            case .high: return .high
            case .extraHigh: return .max
            }
        }

        /// Reply limits include the model's thinking, which can be much longer than its
        /// answer. OpenAI suggests at least 25,000 tokens to start with, and Anthropic 64,000
        /// for its highest levels. They're upper limits: each model and context window can
        /// allow less (see `TokenBudget` and `APIModelInfo`).
        var generationPreset: GenerationPreset {
            switch self {
            case .low:
                return GenerationPreset(
                    temperature: 0.15,
                    topP: 0.85,
                    maxTokens: 8_192,
                    repetitionPenalty: 1.08
                )
            case .medium:
                return GenerationPreset(
                    temperature: 0.2,
                    topP: 0.9,
                    maxTokens: 32_768,
                    repetitionPenalty: 1.05
                )
            case .high:
                return GenerationPreset(
                    temperature: 0.18,
                    topP: 0.9,
                    maxTokens: 65_536,
                    repetitionPenalty: 1.05
                )
            case .extraHigh:
                return GenerationPreset(
                    temperature: 0.15,
                    topP: 0.92,
                    maxTokens: 128_000,
                    repetitionPenalty: 1.04
                )
            }
        }
    }

    mutating func applyIntelligencePreset(_ intelligence: Intelligence) {
        let preset = intelligence.generationPreset

        self.intelligence = intelligence
        temperature = preset.temperature
        topP = preset.topP
        maxTokens = preset.maxTokens
        repetitionPenalty = preset.repetitionPenalty
    }
}

nonisolated struct GenerationPreset: Hashable, Sendable {
    let temperature: Double
    let topP: Double
    let maxTokens: Int
    let repetitionPenalty: Double
}
