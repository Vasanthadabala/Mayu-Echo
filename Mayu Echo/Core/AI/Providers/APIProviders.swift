import Foundation

/// The services the API sheet connects to. Each one lists the models a key can use, so nobody
/// has to look up a model's ID.
nonisolated enum APIProviderKind: String, CaseIterable, Identifiable, Sendable {
    case openRouter
    case gemini
    case vertexAI
    case openAI
    case anthropic
    /// Any other server that works like OpenAI's or Anthropic's API.
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .openRouter: return "OpenRouter"
        case .gemini: return "Google Gemini"
        case .vertexAI: return "Vertex AI (Google Cloud)"
        case .openAI: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .custom: return "Other"
        }
    }

    var systemImage: String {
        switch self {
        case .openRouter: return "globe"
        case .gemini: return "sparkle"
        case .vertexAI: return "cloud"
        case .openAI: return "circle.hexagonpath"
        case .anthropic: return "asterisk"
        case .custom: return "network"
        }
    }

    var summary: String {
        switch self {
        case .openRouter: return "Hundreds of models with one key, including free ones."
        case .gemini: return "Gemini models, with a key from Google AI Studio."
        case .vertexAI: return "Gemini models in your Google Cloud project, with an API key or a service account."
        case .openAI: return "GPT models, with an OpenAI API key."
        case .anthropic: return "Anthropic’s models, with an Anthropic API key."
        case .custom: return "Any service that works like OpenAI’s or Anthropic’s API."
        }
    }
}

/// A model a provider offers, for picking one in a setup sheet.
nonisolated struct APIModelOption: Identifiable, Hashable, Sendable {
    /// What requests name, such as "gpt-…", "gemini-…" or "google/gemini-…".
    let id: String
    let displayName: String
    var contextLength: Int?
    var maximumReply: Int?
}

nonisolated enum APIModelLists {
    /// Sends a request for a list of models, and turns a refusal into a readable error.
    static func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(data: data, encoding: .utf8) ?? ""
            throw LLMEngineError.apiError(RemoteAPIEngine.friendlyErrorMessage(from: body, statusCode: status))
        }

        return data
    }

    static func tokens(_ value: Any?) -> Int? {
        (value as? Int).flatMap { $0 > 0 ? $0 : nil }
    }
}

// MARK: - OpenAI

nonisolated enum OpenAIModels {
    static let baseURL = "https://api.openai.com/v1"
    static let keyPageURL = URL(string: "https://platform.openai.com/api-keys")

    /// The models an OpenAI key can chat with, newest first. OpenAI doesn't say how much each
    /// reads, so that comes from OpenRouter's public list where it's known.
    static func fetch(apiKey: String) async throws -> [APIModelOption] {
        guard let url = URL(string: "\(baseURL)/models") else {
            return []
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        async let known = OpenRouterCatalog.publisherModels("openai")
        let models = try parse(try await APIModelLists.send(request))
        let windows = Dictionary(
            await known.compactMap { model in model.contextLength.map { (model.id, $0) } },
            uniquingKeysWith: { first, _ in first }
        )

        return models.map { model in
            var model = model
            model.contextLength = windows[model.id]
            return model
        }
    }

    static func parse(_ data: Data) throws -> [APIModelOption] {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let models = (json?["data"] as? [[String: Any]] ?? []).compactMap { model -> (id: String, created: Int)? in
            guard let id = model["id"] as? String, isChatModel(id) else {
                return nil
            }

            return (id, model["created"] as? Int ?? 0)
        }
        let ids = Set(models.map(\.id))

        return models
            .filter { !isSnapshot($0.id, of: ids) }
            .sorted { $0.created == $1.created ? $0.id < $1.id : $0.created > $1.created }
            .map { APIModelOption(id: $0.id, displayName: $0.id) }
    }

    /// GPT and o-series models, without those that make images, speech or embeddings, or
    /// only work with tools Mayu Echo doesn't have.
    private static func isChatModel(_ id: String) -> Bool {
        let lowered = id.lowercased()
        let isChatFamily = lowered.hasPrefix("gpt-") || lowered.hasPrefix("chatgpt-")
            || lowered.range(of: #"^o\d"#, options: .regularExpression) != nil
        let excluded = [
            "embedding", "tts", "whisper", "dall-e", "image", "realtime", "audio", "transcribe",
            "moderation", "search", "instruct", "computer-use", "deep-research", "sora"
        ]

        return isChatFamily && !excluded.contains { lowered.contains($0) }
    }

    /// A dated copy, such as "gpt-4o-2024-08-06", when the model it's a copy of is also listed.
    private static func isSnapshot(_ id: String, of ids: Set<String>) -> Bool {
        guard let range = id.range(of: #"-(\d{4}-\d{2}-\d{2}|\d{4})$"#, options: .regularExpression) else {
            return false
        }

        return ids.contains(String(id[..<range.lowerBound]))
    }
}

// MARK: - Anthropic

nonisolated enum AnthropicModels {
    static let baseURL = "https://api.anthropic.com/v1"
    static let keyPageURL = URL(string: "https://platform.claude.com/settings/keys")

    /// The models an Anthropic key can use, newest first as Anthropic lists them.
    static func fetch(apiKey: String) async throws -> [APIModelOption] {
        guard let url = URL(string: "\(baseURL)/models?limit=1000") else {
            return []
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        return try parse(try await APIModelLists.send(request))
    }

    static func parse(_ data: Data) throws -> [APIModelOption] {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        return (json?["data"] as? [[String: Any]] ?? []).compactMap { model in
            guard let id = model["id"] as? String else {
                return nil
            }

            return APIModelOption(
                id: id,
                displayName: model["display_name"] as? String ?? id,
                contextLength: APIModelLists.tokens(model["max_input_tokens"]),
                maximumReply: APIModelLists.tokens(model["max_tokens"])
            )
        }
    }
}
