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

/// A provider that needs more than a base URL and a key.
nonisolated enum APIService: String, Codable, Hashable, Sendable {
    /// The Gemini API, with a key from Google AI Studio.
    case gemini
    /// Vertex AI in a Google Cloud project, signed in as `GoogleCloudAuth` says.
    case vertexAI
}

/// How a Vertex AI connection signs in.
nonisolated enum GoogleCloudAuth: String, Codable, Hashable, Sendable {
    /// A Vertex AI API key, sent as is in an `x-goog-api-key` header. Its OpenAI-compatible
    /// endpoint doesn't take one as a bearer token.
    case apiKey
    /// A service account key, traded for short-lived access tokens (see `APICredentials`).
    case serviceAccount
}

nonisolated struct APIProviderConfig: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var name: String
    var baseURL: String
    var format: APIProviderFormat
    var modelID: String
    /// The model's context window in tokens. Nil uses `LLMModel.defaultAPIContextLength`.
    var contextLength: Int?
    /// Nil for any other server.
    var service: APIService?
    /// For Vertex AI: the Google Cloud project and location the base URL was made from.
    var googleCloudProject: String?
    var googleCloudLocation: String?
    /// For Vertex AI. Nil is a service account key, the only way there was at first.
    var googleCloudAuth: GoogleCloudAuth?
    /// Offers every model the server lists, kept up to date, instead of only `modelID`.
    /// Optional so connections saved before it decode; nil is off.
    var followsServerList: Bool?
    /// With `followsServerList`, leaves out models the server says aren't free.
    var freeModelsOnly: Bool?

    init(
        id: String = UUID().uuidString,
        name: String,
        baseURL: String,
        format: APIProviderFormat,
        modelID: String,
        contextLength: Int? = nil,
        service: APIService? = nil,
        googleCloudProject: String? = nil,
        googleCloudLocation: String? = nil,
        googleCloudAuth: GoogleCloudAuth? = nil,
        followsServerList: Bool? = nil,
        freeModelsOnly: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.format = format
        self.modelID = modelID
        self.contextLength = contextLength
        self.service = service
        self.googleCloudProject = googleCloudProject
        self.googleCloudLocation = googleCloudLocation
        self.googleCloudAuth = googleCloudAuth
        self.followsServerList = followsServerList
        self.freeModelsOnly = freeModelsOnly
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

    /// The models this connection offers: every one the server last listed when it follows the
    /// server's list, otherwise only `modelID`.
    var asLLMModels: [LLMModel] {
        guard followsServerList == true, let listed = ServerModelCache.models(for: id), !listed.isEmpty else {
            return [asLLMModel]
        }

        let models = freeModelsOnly == true ? ServerModels.freeOnly(listed) : listed

        return models.map { option in
            LLMModel(
                id: "\(llmModelID)::\(option.id)",
                displayName: option.displayName,
                provider: .api,
                repository: option.id,
                contextLength: option.contextLength ?? usableContextLength ?? 0,
                isDownloaded: true,
                isRecommendedForCoding: false,
                apiProviderConfigID: id
            )
        }
    }

    /// Whether one of this connection's models has this ID.
    func offers(_ modelID: LLMModel.ID) -> Bool {
        modelID == llmModelID || modelID.hasPrefix(llmModelID + "::")
    }

    /// The connection as it sends requests for `model`: one of the server's models when the
    /// connection follows its list.
    func resolved(for model: LLMModel) -> APIProviderConfig {
        guard followsServerList == true, model.id != llmModelID, !model.repository.isEmpty else {
            return self
        }

        var config = self
        config.modelID = model.repository

        if model.contextLength >= TokenCount.smallestContext {
            config.contextLength = model.contextLength
        }

        return config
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

    /// Whether nothing works here without a key. Other servers decide that for themselves:
    /// many on a home or office network don't use one.
    var requiresKey: Bool {
        isOpenAI || isAnthropic || isGoogleGemini || isOpenRouter
    }

    /// Returns `true` when this config targets OpenRouter.
    var isOpenRouter: Bool {
        normalizedBaseURL.contains("openrouter.ai")
    }

    /// OpenAI's own API.
    var isOpenAI: Bool {
        URL(string: normalizedBaseURL)?.host?.lowercased() == "api.openai.com"
    }

    /// Anthropic's own API, rather than another server that works like it.
    var isAnthropic: Bool {
        URL(string: normalizedBaseURL)?.host?.lowercased() == "api.anthropic.com"
    }

    /// Gemini, through the Gemini API or Vertex AI, which needs its tool calls' signatures back.
    var isGoogleGemini: Bool {
        service != nil || URL(string: normalizedBaseURL)?.host?.lowercased().hasSuffix("googleapis.com") == true
    }

    /// Whether the saved secret is a Vertex AI API key, rather than a bearer credential.
    var usesGoogleAPIKey: Bool {
        service == .vertexAI && googleCloudAuth == .apiKey
    }

    /// The name a Vertex AI connection gets when the user doesn't type one: the model's own
    /// name, such as "gemini-4-neon". The "Vertex AI" tag already says where it runs.
    static func defaultVertexAIName(modelID: String) -> String {
        let model = modelID.split(separator: "/").last.map(String.init) ?? ""
        return model.isEmpty ? "Vertex AI" : model
    }

    /// Connections added before that were named "<model> (Vertex AI)". A name the user
    /// typed is kept.
    var withoutOldDefaultName: APIProviderConfig {
        let oldDefault = "\(Self.defaultVertexAIName(modelID: modelID)) (Vertex AI)"

        guard service == .vertexAI, name == oldDefault else {
            return self
        }

        var config = self
        config.name = Self.defaultVertexAIName(modelID: modelID)
        return config
    }

    /// Who runs the server, for a tag beside the connection's name.
    var providerTag: String? {
        if isLocalServer {
            return "On this Mac"
        }

        switch service {
        case .gemini: return "Gemini"
        case .vertexAI: return "Vertex AI"
        case nil: break
        }

        switch URL(string: normalizedBaseURL)?.host?.lowercased() {
        case "openrouter.ai": return "OpenRouter"
        case "api.openai.com": return "OpenAI"
        case "api.anthropic.com": return "Anthropic"
        default: return nil
        }
    }
}

nonisolated extension Collection where Element == LLMModel {
    /// The model a chat or Settings was set to, from its saved ID.
    ///
    /// A connection's IDs change when it's edited to offer every model the server lists, or
    /// back to one. The same connection's own model is used then, so a chat isn't moved to
    /// some other provider's model.
    func model(savedAs id: LLMModel.ID, configs: () -> [APIProviderConfig] = APIProviderCatalog.all) -> LLMModel? {
        if let exact = first(where: { $0.id == id }) {
            return exact
        }

        guard let config = configs().first(where: { $0.offers(id) }) else {
            return nil
        }

        let offered = filter { $0.apiProviderConfigID == config.id }

        // It offered every model, and now one.
        if offered.count == 1 {
            return offered.first
        }

        // It offered one, and now every model.
        return id == config.llmModelID ? offered.first { $0.repository == config.modelID } : nil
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

        return configs.map(\.withoutOldDefaultName)
    }

    static var allModels: [LLMModel] {
        all().flatMap(\.asLLMModels)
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
        ServerModelCache.remove(for: config.id)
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
