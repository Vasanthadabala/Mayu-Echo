import Foundation

/// What a provider says one of its models can do. Asking means the app doesn't need its own
/// list of models, which would go out of date.
nonisolated struct APIModelInfo: Equatable, Sendable {
    var contextLength: Int?
    /// The longest reply, including any thinking.
    var maximumReply: Int?
    /// Nil if the provider doesn't say. Empty if you can't change how hard the model thinks.
    var efforts: [ReasoningEffort]?
    /// Whether an Anthropic model can decide for itself how much to think. Some models only think if
    /// this is turned on.
    var supportsAdaptiveThinking = false

    /// The request for a model's details. Nil if its provider doesn't offer them.
    static func request(for config: APIProviderConfig, apiKey: String) -> URLRequest? {
        // Its OpenAI-compatible endpoint doesn't describe models, but the Gemini API does.
        if config.service == .gemini {
            return GoogleAI.geminiModelInfoRequest(modelID: config.modelID, apiKey: apiKey)
        }

        var allowed = CharacterSet.urlPathAllowed
        let path: String

        if config.isOpenRouter {
            // Here, the slash in "openai/gpt-4o" is part of the address.
            path = "model"
        } else if config.format == .anthropicCompatible {
            path = "models"
            allowed.remove("/")
        } else {
            return nil
        }

        guard let modelID = config.modelID.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "\(config.normalizedBaseURL)/\(path)/\(modelID)") else {
            return nil
        }

        var request = URLRequest(url: url)
        // It's helpful, but not worth a long wait.
        request.timeoutInterval = 5

        if !apiKey.isEmpty {
            if config.format == .anthropicCompatible {
                request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            } else {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
        }

        if config.format == .anthropicCompatible {
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }

        return request
    }

    static func parse(_ data: Data, for config: APIProviderConfig) -> APIModelInfo? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }

        if config.service == .gemini {
            return GoogleAI.geminiModelInfo(json)
        }

        if config.isOpenRouter {
            return (json["data"] as? [String: Any]).map(openRouterInfo)
        }

        return config.format == .anthropicCompatible ? anthropicInfo(json) : nil
    }

    private static func anthropicInfo(_ json: [String: Any]) -> APIModelInfo {
        func isSupported(_ value: Any?) -> Bool {
            (value as? [String: Any])?["supported"] as? Bool ?? false
        }

        let capabilities = json["capabilities"] as? [String: Any]
        let effort = capabilities?["effort"] as? [String: Any]
        let thinking = capabilities?["thinking"] as? [String: Any]

        return APIModelInfo(
            contextLength: tokens(json["max_input_tokens"]),
            maximumReply: tokens(json["max_tokens"]),
            efforts: effort.map { effort in
                ReasoningEffort.allCases.filter { isSupported(effort[$0.rawValue]) }
            },
            supportsAdaptiveThinking: isSupported((thinking?["types"] as? [String: Any])?["adaptive"])
        )
    }

    private static func openRouterInfo(_ model: [String: Any]) -> APIModelInfo {
        // The provider used most may allow less than the model itself does.
        let provider = model["top_provider"] as? [String: Any]
        let windows = [tokens(model["context_length"]), tokens(provider?["context_length"])]

        // Models that don't think leave this out.
        let reasoning = model["reasoning"] as? [String: Any]
        let names = reasoning?["supported_efforts"] as? [String]

        return APIModelInfo(
            contextLength: windows.compactMap(\.self).min(),
            maximumReply: tokens(provider?["max_completion_tokens"]),
            // Without a list, every level is accepted.
            efforts: reasoning == nil ? [] : names?.compactMap(ReasoningEffort.init(rawValue:))
        )
    }

    private static func tokens(_ value: Any?) -> Int? {
        (value as? Int).flatMap { $0 > 0 ? $0 : nil }
    }
}
