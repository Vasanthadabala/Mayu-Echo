import Foundation

/// A model server found running on this Mac.
nonisolated struct DetectedLocalServer: Identifiable, Hashable, Sendable {
    let name: String
    let baseURL: String
    let modelIDs: [String]

    var id: String { baseURL }
}

/// Finds model servers already running on this Mac, so connecting to Ollama or LM Studio
/// doesn't mean looking up URLs and model names.
nonisolated enum LocalServerDiscovery {
    /// Each app's default address. Only this Mac is checked, never the local network.
    private static let candidates: [(name: String, baseURL: String)] = [
        ("Ollama", "http://localhost:11434/v1"),
        ("LM Studio", "http://localhost:1234/v1"),
        ("llama.cpp server", "http://localhost:8080/v1"),
        ("vLLM", "http://localhost:8000/v1"),
        ("Jan", "http://localhost:1337/v1")
    ]

    static func discover() async -> [DetectedLocalServer] {
        await withTaskGroup(of: (Int, DetectedLocalServer?).self) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask {
                    let modelIDs = try? await modelIDs(baseURL: candidate.baseURL)
                    return (index, modelIDs.map {
                        DetectedLocalServer(name: candidate.name, baseURL: candidate.baseURL, modelIDs: $0)
                    })
                }
            }

            var found: [(index: Int, server: DetectedLocalServer)] = []

            for await (index, server) in group {
                if let server {
                    found.append((index, server))
                }
            }

            return found.sorted { $0.index < $1.index }.map(\.server)
        }
    }

    /// Lists a server's models. Throws if nothing there speaks the OpenAI format, so an
    /// unrelated web server on the same port isn't mistaken for a model server.
    static func modelIDs(baseURL: String) async throws -> [String] {
        guard let url = URL(string: baseURL + "/models") else {
            throw LLMEngineError.invalidEndpoint(baseURL)
        }

        let (data, response) = try await URLSession.shared.data(
            for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        )

        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw LLMEngineError.providerUnavailable(baseURL)
        }

        return try parseModelIDs(from: data)
    }

    static func parseModelIDs(from data: Data) throws -> [String] {
        struct Response: Decodable {
            struct Model: Decodable {
                let id: String
            }

            // Ollama sends null instead of an empty list when no models are installed.
            let data: [Model]?
            let object: String?
        }

        let response = try JSONDecoder().decode(Response.self, from: data)

        guard response.data != nil || response.object == "list" else {
            throw LLMEngineError.unsupportedModel("This server")
        }

        // Embedding models can't chat.
        return (response.data ?? []).map(\.id).filter { !$0.lowercased().contains("embed") }
    }
}
