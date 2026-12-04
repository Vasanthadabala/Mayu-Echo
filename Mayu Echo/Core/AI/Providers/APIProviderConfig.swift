import Foundation

nonisolated enum APIProviderFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Chat Completions, which most servers offer.
    case openAICompatible = "OpenAI-compatible"
    /// OpenAI's newer API. OpenAI-compatible connections also use it if a model needs it
    /// (see `ServerLimits.usesResponses`).
    case openAIResponses = "OpenAI Responses"
    case anthropicCompatible = "Anthropic-compatible"

    var id: String { rawValue }

    /// Where requests go, after the base URL.
    var endpoint: String {
        switch self {
        case .openAICompatible: return "chat/completions"
        case .openAIResponses: return "responses"
        case .anthropicCompatible: return "messages"
        }
    }
}

nonisolated struct APIProviderConfig: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var name: String
    var baseURL: String
    var format: APIProviderFormat
    var modelID: String
    /// The model's context window in tokens. Nil uses `LLMModel.defaultAPIContextLength`.
    var contextLength: Int?

    init(
        id: String = UUID().uuidString,
        name: String,
        baseURL: String,
        format: APIProviderFormat,
        modelID: String,
        contextLength: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.format = format
        self.modelID = modelID
        self.contextLength = contextLength
    }

    /// The context window, unless it's too small to be real. "1M" used to be saved as 1.
    var usableContextLength: Int? {
        contextLength.flatMap { $0 >= TokenCount.smallestContext ? $0 : nil }
    }

    var normalizedBaseURL: String {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)

        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }

        return trimmed
    }

    var llmModelID: String {
        "api-\(id)"
    }

    var asLLMModel: LLMModel {
        LLMModel(
            id: llmModelID,
            displayName: name,
            provider: .api,
            repository: modelID,
            contextLength: usableContextLength ?? 0,
            isDownloaded: true,
            isRecommendedForCoding: false,
            apiProviderConfigID: id
        )
    }
}

nonisolated extension APIProviderConfig {
    /// Whether this is a server on this Mac, which usually doesn't need an API key.
    var isLocalServer: Bool {
        guard let host = URL(string: normalizedBaseURL)?.host?.lowercased() else {
            return false
        }

        return ["localhost", "127.0.0.1", "::1", "[::1]", "0.0.0.0"].contains(host)
            || host.hasSuffix(".localhost")
    }

    /// Returns `true` when this config targets OpenRouter.
    var isOpenRouter: Bool {
        normalizedBaseURL.contains("openrouter.ai")
    }
}

nonisolated enum APIProviderCatalog {
    private static let storageKey = "mayu.apiProviderConfigs.v1"

    /// Posted on the main queue whenever the catalog changes (add, edit, or delete).
    /// Observers can use this to refresh their available-model lists.
    static let didChange = Notification.Name("APIProviderCatalog.didChange")

    static func all() -> [APIProviderConfig] {
        guard let data = AppEnvironment.defaults.data(forKey: storageKey),
              let configs = try? JSONDecoder().decode([APIProviderConfig].self, from: data) else {
            return []
        }

        return configs
    }

    static var allModels: [LLMModel] {
        all().map(\.asLLMModel)
    }

    static func config(withID id: String) -> APIProviderConfig? {
        all().first { $0.id == id }
    }

    @discardableResult
    static func upsert(_ config: APIProviderConfig, apiKey: String?) -> APIProviderConfig {
        var configs = all()

        if let index = configs.firstIndex(where: { $0.id == config.id }) {
            configs[index] = config
        } else {
            configs.append(config)
        }

        save(configs)

        if let apiKey, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            KeychainStore.save(apiKey, forAccount: config.id)
        }

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: didChange, object: nil)
        }

        return config
    }

    static func remove(_ config: APIProviderConfig) {
        var configs = all()
        configs.removeAll { $0.id == config.id }
        save(configs)
        KeychainStore.delete(forAccount: config.id)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    static func apiKey(for config: APIProviderConfig) -> String? {
        KeychainStore.read(forAccount: config.id)
    }

    private static func save(_ configs: [APIProviderConfig]) {
        guard let data = try? JSONEncoder().encode(configs) else {
            return
        }

        AppEnvironment.defaults.set(data, forKey: storageKey)
    }
}
