import Foundation

nonisolated struct LLMGenerationOptions: Codable, Hashable, Sendable {
    var temperature: Double
    var topP: Double
    var maxTokens: Int
    var repetitionPenalty: Double
    var intelligence: Intelligence
    /// Whether the chat model may call `generate_image` in this turn. It depends on the
    /// connections and settings when the turn starts, so it isn't saved.
    var canGenerateImages = false
    /// Whether the chat model may search the web and open pages in this turn. Set from
    /// Settings when the turn starts, so it isn't saved either.
    var canBrowseWeb = false
    /// Whether the chat model may run helper agents with `run_agents` in this turn. Set
    /// when the turn starts, so it isn't saved.
    var canRunAgents = false
    /// Tools from the user's MCP servers, offered in this turn. Read when the turn starts, so
    /// they aren't saved.
    var externalTools: [ExternalToolSpec] = []
    /// Whether a model on this Mac may think first. Off for quick requests the app makes
    /// itself, like code suggestions, which thinking would only make late. Not saved.
    var allowsThinking = true

    private enum CodingKeys: String, CodingKey {
        case temperature, topP, maxTokens, repetitionPenalty, intelligence
    }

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
        case max = "Max"

        /// "Extra", a level between High and Max that older versions had, opens as High, so
        /// it never costs more than the user chose. Anything else unknown opens as Medium.
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer().decode(String.self)
            self = Intelligence(rawValue: value) ?? (value == "Extra" ? .high : .medium)
        }

        /// How hard to think, for models that let you choose.
        var effort: ReasoningEffort {
            switch self {
            case .low: return .low
            case .medium: return .medium
            case .high: return .high
            case .max: return .max
            }
        }

        /// The level most replies need. Higher levels take longer and use more tokens.
        static let recommended = Intelligence.medium

        /// A warning shown next to levels that cost much more than the others.
        var caution: String? {
            self == .max ? "Uses far more tokens" : nil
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
            case .max:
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
