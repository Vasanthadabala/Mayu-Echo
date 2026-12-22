import Foundation
import Synchronization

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
nonisolated struct APIModelOption: Identifiable, Hashable, Codable, Sendable {
    /// What requests name, such as "gpt-…", "gemini-…" or "google/gemini-…".
    let id: String
    let displayName: String
    var contextLength: Int?
    var maximumReply: Int?
    /// Whether the server says it costs nothing. Nil when it doesn't say.
    var isFree: Bool?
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

// MARK: - Any other server

/// The models any other server lists at `<base URL>/models`, for the Other provider's sheet.
/// OpenAI-compatible servers (OpenRouter-style services, vLLM, LM Studio, Ollama, LiteLLM…) and
/// Anthropic-compatible ones both answer there.
nonisolated enum ServerModels {
    /// The request for a server's model list. Nil when the base URL isn't a web address.
    static func request(for config: APIProviderConfig, apiKey: String) -> URLRequest? {
        let base = config.normalizedBaseURL

        guard let host = URL(string: base)?.host, !host.isEmpty,
              let url = URL(string: "\(base)/models") else {
            return nil
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        if config.format == .anthropicCompatible {
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

            if !key.isEmpty {
                request.setValue(key, forHTTPHeaderField: "x-api-key")
            }
        } else if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }

        return request
    }

    static func fetch(config: APIProviderConfig, apiKey: String) async throws -> [APIModelOption] {
        guard let request = request(for: config, apiKey: apiKey) else {
            throw LLMEngineError.invalidEndpoint(config.baseURL)
        }

        return try parse(try await APIModelLists.send(request))
    }

    /// Reads `{"data": [{"id": …}]}`, the shape both formats use, or a bare list of models.
    /// Embedding models are left out, since they can't chat.
    static func parse(_ data: Data) throws -> [APIModelOption] {
        let json = try JSONSerialization.jsonObject(with: data)
        let entries = (json as? [String: Any])?["data"] as? [[String: Any]]
            ?? (json as? [String: Any])?["models"] as? [[String: Any]]
            ?? json as? [[String: Any]]
            ?? []
        var seen = Set<String>()

        return entries.compactMap { entry -> APIModelOption? in
            guard let id = (entry["id"] as? String)?.trimmingCharacters(in: .whitespaces),
                  !id.isEmpty, !id.lowercased().contains("embed"), seen.insert(id).inserted else {
                return nil
            }

            let name = (entry["display_name"] as? String ?? entry["name"] as? String)?
                .trimmingCharacters(in: .whitespaces)
            // Servers name the window differently: OpenRouter-style services, Mistral and
            // Groq, LM Studio, vLLM, and Anthropic.
            let window = ["context_length", "context_window", "max_context_length", "max_model_len", "max_input_tokens"]
                .lazy
                .compactMap { APIModelLists.tokens(entry[$0]) }
                .first

            return APIModelOption(
                id: id,
                displayName: name.flatMap { $0.isEmpty ? nil : $0 } ?? id,
                contextLength: window,
                isFree: isFree(id: id, entry: entry)
            )
        }
        .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// Free by its ID (":free", "/free", "-free"), or by prices of zero, as OpenRouter-style
    /// services list them. Nil when neither says.
    static func isFree(id: String, entry: [String: Any]) -> Bool? {
        let lowered = id.lowercased()

        if lowered.hasSuffix(":free") || lowered.hasSuffix("/free") || lowered.hasSuffix("-free") {
            return true
        }

        guard let pricing = entry["pricing"] as? [String: Any] else {
            return nil
        }

        let prices = ["prompt", "completion", "input", "output"].compactMap { key -> Double? in
            switch pricing[key] {
            case let number as NSNumber: return number.doubleValue
            case let text as String: return Double(text)
            default: return nil
            }
        }

        return prices.isEmpty ? nil : prices.allSatisfy { $0 == 0 }
    }

    /// The free models, when the server says which are free. Otherwise all of them, since
    /// leaving out everything would be worse.
    static func freeOnly(_ models: [APIModelOption]) -> [APIModelOption] {
        let free = models.filter { $0.isFree == true }
        return free.isEmpty ? models : free
    }

    /// Whether the list mixes free and paid models, so "free only" would change something.
    static func hasFreeChoice(_ models: [APIModelOption]) -> Bool {
        models.contains { $0.isFree == true } && models.contains { $0.isFree != true }
    }
}

/// The model lists of connections that follow their server's list, as last fetched. Kept on
/// disk so the model menu has them at launch, before the servers answer.
nonisolated enum ServerModelCache {
    private static let storageKey = "mayu.serverModelLists.v1"
    /// How long a list is used before asking the server again.
    static let maximumAge: TimeInterval = 15 * 60

    struct Entry: Codable, Equatable {
        var fetched: Date
        var models: [APIModelOption]
    }

    static func entry(for configID: String) -> Entry? {
        all()[configID]
    }

    static func models(for configID: String) -> [APIModelOption]? {
        entry(for: configID)?.models
    }

    /// Saves a list. Tells the model menus when the models themselves changed.
    static func store(_ models: [APIModelOption], for configID: String, at date: Date = .now) {
        var entries = all()
        let changed = entries[configID]?.models != models
        entries[configID] = Entry(fetched: date, models: models)
        save(entries)

        if changed {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: APIProviderCatalog.didChange, object: nil)
            }
        }
    }

    static func remove(for configID: String) {
        var entries = all()

        if entries.removeValue(forKey: configID) != nil {
            save(entries)
        }
    }

    /// The connections whose lists are missing or older than `maximumAge`.
    static func stale(in configs: [APIProviderConfig], now: Date = .now) -> [APIProviderConfig] {
        let entries = all()

        return configs.filter { config in
            config.followsServerList == true
                && entries[config.id].map { now.timeIntervalSince($0.fetched) >= maximumAge } ?? true
        }
    }

    /// The lists as last read, with the data they came from. The model menus and the Models
    /// screen ask for one connection's list at a time, and each time every connection's was
    /// decoded: hundreds of models each.
    private static let decoded = Mutex<(data: Data, entries: [String: Entry])?>(nil)

    private static func all() -> [String: Entry] {
        guard let data = AppEnvironment.defaults.data(forKey: storageKey) else {
            return [:]
        }

        if let known = decoded.withLock({ $0?.data == data ? $0?.entries : nil }) {
            return known
        }

        guard let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return [:]
        }

        decoded.withLock { $0 = (data, entries) }
        return entries
    }

    private static func save(_ entries: [String: Entry]) {
        guard let data = try? JSONEncoder().encode(entries) else {
            return
        }

        AppEnvironment.defaults.set(data, forKey: storageKey)
    }
}

/// Fetches the lists in `ServerModelCache` again once they're old, one refresh at a time.
actor ServerModelRefresher {
    static let shared = ServerModelRefresher()

    private var isRefreshing = false
    /// When each connection last failed, so a server that's down isn't asked on every refresh.
    private var failures: [String: Date] = [:]

    func refreshIfStale() async {
        guard !isRefreshing else {
            return
        }

        isRefreshing = true
        defer { isRefreshing = false }

        let now = Date.now
        let due = ServerModelCache.stale(in: APIProviderCatalog.all(), now: now).filter { config in
            failures[config.id].map { now.timeIntervalSince($0) >= ServerModelCache.maximumAge } ?? true
        }

        for config in due {
            let key = APIProviderCatalog.apiKey(for: config) ?? ""

            do {
                let models = try await ServerModels.fetch(config: config, apiKey: key)

                // An empty answer is more likely a hiccup than a server with no models left.
                if !models.isEmpty {
                    ServerModelCache.store(models, for: config.id)
                }

                failures[config.id] = nil
            } catch {
                failures[config.id] = .now
            }
        }
    }
}
