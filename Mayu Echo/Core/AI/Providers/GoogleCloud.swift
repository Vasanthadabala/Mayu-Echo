import Foundation
import Security

/// Google's two ways to use Gemini: the Gemini API (a key from Google AI Studio) and Vertex AI
/// (a Google Cloud project, with an API key or a service account). Both are reached through
/// their OpenAI-compatible endpoints, which the OpenAI-compatible format already handles,
/// including the signatures Gemini adds to tool calls. What differs is signing in, and where
/// the list of models comes from.
nonisolated enum GoogleAI {
    static let geminiBaseURL = "https://generativelanguage.googleapis.com/v1beta/openai"
    static let geminiKeyPageURL = URL(string: "https://aistudio.google.com/apikey")
    static let serviceAccountHelpURL = URL(string: "https://cloud.google.com/iam/docs/keys-create-delete")
    static let vertexKeyPageURL = URL(string: "https://console.cloud.google.com/vertex-ai/studio/settings/api-keys")
    /// Vertex AI's own region-free location. Most Gemini models are offered there.
    static let defaultVertexLocation = "global"
    /// Gemini models read at least this much. Vertex AI doesn't say, so it's the default.
    static let defaultVertexContextLength = 1_048_576
    /// What Google says to send for a tool call that has no thought signature of its own.
    /// Gemini 3 turns down a request with a call that has neither.
    static var placeholderSignature: [String: Any] {
        ["google": ["thought_signature": "skip_thought_signature_validator"]]
    }

    private static let geminiNativeURL = "https://generativelanguage.googleapis.com/v1beta"
    /// Vertex AI's routes that take an API key without naming a project.
    private static let vertexKeyModelsURL = "https://aiplatform.googleapis.com/v1/publishers/google/models"
    /// Tried when OpenRouter's list can't be fetched.

    /// Vertex AI's OpenAI-compatible endpoint for a project and location.
    static func vertexBaseURL(project: String, location: String) -> String {
        "https://\(vertexHost(location: location))/v1/projects/\(project)/locations/\(location)/endpoints/openapi"
    }

    static func vertexHost(location: String) -> String {
        location == defaultVertexLocation ? "aiplatform.googleapis.com" : "\(location)-aiplatform.googleapis.com"
    }

    // MARK: - Gemini's own route

    /// A request to Gemini's own `generateContent` route, for what the OpenAI-compatible
    /// endpoints can't do: drawing pictures and searching with Google. Each kind of key has its
    /// own address: a Vertex AI API key the one that names no project, a service account's
    /// token the project's, and a Gemini API key the Gemini API.
    static func generateContentRequest(
        model: String,
        config: APIProviderConfig,
        credential: String,
        body: [String: Any],
        timeout: TimeInterval
    ) throws -> URLRequest {
        let model = nativeModelName(model)
        let address: String

        switch config.service {
        case .vertexAI where config.usesGoogleAPIKey:
            address = "https://aiplatform.googleapis.com/v1/publishers/google/models/\(model):generateContent"
        case .vertexAI:
            let project = config.googleCloudProject ?? ""
            let location = config.googleCloudLocation ?? defaultVertexLocation
            address = "https://\(vertexHost(location: location))/v1/projects/\(project)/locations/\(location)/publishers/google/models/\(model):generateContent"
        default:
            address = "\(geminiNativeURL)/models/\(model):generateContent"
        }

        guard let url = URL(string: address) else {
            throw LLMEngineError.invalidEndpoint(address)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        if config.service == .vertexAI, !config.usesGoogleAPIKey {
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        } else {
            request.setValue(credential, forHTTPHeaderField: "x-goog-api-key")
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
        return request
    }

    /// The name Gemini's own route takes. Vertex AI's OpenAI-compatible endpoint calls a model
    /// "google/gemini-…", and the Gemini API's model list "models/gemini-…".
    static func nativeModelName(_ id: String) -> String {
        for prefix in ["google/", "models/"] where id.hasPrefix(prefix) {
            return String(id.dropFirst(prefix.count))
        }

        return id
    }

    // MARK: - Models

    /// The Gemini API's models that can chat, newest names first as Google lists them.
    static func fetchGeminiModels(apiKey: String) async throws -> [APIModelOption] {
        guard let url = URL(string: "\(geminiNativeURL)/models?pageSize=1000") else {
            return []
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        return try parseGeminiModels(try await APIModelLists.send(request))
    }

    static func parseGeminiModels(_ data: Data) throws -> [APIModelOption] {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let models = json?["models"] as? [[String: Any]] ?? []

        return models.compactMap { model in
            guard let name = model["name"] as? String else {
                return nil
            }

            // The field was renamed. Either way, it's the models that can write a reply.
            let methods = (model["supportedGenerationMethods"] ?? model["supportedActions"]) as? [String] ?? []
            let id = name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name

            guard methods.contains("generateContent"), isChatModel(id) else {
                return nil
            }

            return APIModelOption(
                id: id,
                displayName: model["displayName"] as? String ?? id,
                contextLength: model["inputTokenLimit"] as? Int,
                maximumReply: model["outputTokenLimit"] as? Int
            )
        }
    }

    /// Google's Gemini models on Vertex AI. Not every project can use every one.
    static func fetchVertexModels(token: String, project: String, location: String) async throws -> [APIModelOption] {
        guard let url = URL(string: "https://\(vertexHost(location: location))/v1beta1/publishers/google/models?pageSize=500") else {
            return []
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(project, forHTTPHeaderField: "x-goog-user-project")
        return try parseVertexModels(try await APIModelLists.send(request))
    }

    static func parseVertexModels(_ data: Data) throws -> [APIModelOption] {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let models = json?["publisherModels"] as? [[String: Any]] ?? []
        var seen = Set<String>()

        return models.compactMap { model in
            guard let name = model["name"] as? String,
                  let slug = name.split(separator: "/").last.map(String.init),
                  slug.hasPrefix("gemini"), isChatModel(slug),
                  seen.insert(slug).inserted else {
                return nil
            }

            return APIModelOption(id: "google/\(slug)", displayName: slug)
        }
    }

    // MARK: - Image models

    /// Google's image models a connection can use, by their names. Empty if it couldn't say,
    /// and then the app's own list is used.
    static func imageModels(for config: APIProviderConfig, credential: String) async -> [String] {
        switch config.service {
        case .vertexAI where config.usesGoogleAPIKey:
            return await availableVertexImageModels(apiKey: credential)

        case .vertexAI:
            let location = config.googleCloudLocation ?? defaultVertexLocation

            guard let project = config.googleCloudProject,
                  let url = URL(string: "https://\(vertexHost(location: location))/v1beta1/publishers/google/models?pageSize=500") else {
                return []
            }

            var request = URLRequest(url: url, timeoutInterval: 15)
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            request.setValue(project, forHTTPHeaderField: "x-goog-user-project")
            return (try? parseVertexImageModels(await APIModelLists.send(request))) ?? []

        default:
            guard let url = URL(string: "\(geminiNativeURL)/models?pageSize=1000") else {
                return []
            }

            var request = URLRequest(url: url, timeoutInterval: 15)
            request.setValue(credential, forHTTPHeaderField: "x-goog-api-key")
            return (try? parseGeminiImageModels(await APIModelLists.send(request))) ?? []
        }
    }

    /// Whether a model draws with `generateContent`, like Gemini's image models. Imagen draws
    /// another way, and isn't used.
    static func isGeminiImageModel(_ id: String) -> Bool {
        let lowered = id.lowercased()
        return lowered.hasPrefix("gemini") && lowered.contains("image")
    }

    static func parseGeminiImageModels(_ data: Data) throws -> [String] {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        return (json?["models"] as? [[String: Any]] ?? []).compactMap { model in
            guard let name = model["name"] as? String else {
                return nil
            }

            let methods = (model["supportedGenerationMethods"] ?? model["supportedActions"]) as? [String] ?? []
            let id = name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name
            return methods.contains("generateContent") && isGeminiImageModel(id) ? id : nil
        }
    }

    static func parseVertexImageModels(_ data: Data) throws -> [String] {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        var seen = Set<String>()

        return (json?["publisherModels"] as? [[String: Any]] ?? []).compactMap { model in
            guard let slug = (model["name"] as? String)?.split(separator: "/").last.map(String.init),
                  isGeminiImageModel(slug), seen.insert(slug).inserted else {
                return nil
            }

            return slug
        }
    }

    /// The image models a Vertex AI API key can use. Nothing lists them for a key, so, like
    /// the chat models, each of Google's current ones (from OpenRouter's public list) is asked
    /// about by counting the tokens in "Hi", which is free.
    static func availableVertexImageModels(apiKey: String) async -> [String] {
        let candidates = Array(Set(await OpenRouterCatalog.publisherModels("google").map(\.id).filter(isGeminiImageModel)))

        let available = await withTaskGroup(of: (String, Bool).self) { group in
            for candidate in candidates {
                group.addTask {
                    let request = countTokensRequest(model: candidate, apiKey: apiKey)
                    let status = try? await URLSession.shared.data(for: request).1 as? HTTPURLResponse
                    return (candidate, status?.statusCode == 200)
                }
            }

            var found = Set<String>()
            for await (candidate, isAvailable) in group where isAvailable {
                found.insert(candidate)
            }
            return found
        }

        return candidates.filter(available.contains)
    }

    // MARK: - Vertex AI API keys

    /// The project a Vertex AI API key belongs to. Nothing lists it for a key, but Vertex AI
    /// names it when asked about a model that doesn't exist, which costs nothing. Nil if the
    /// answer doesn't name one; throws if the key isn't accepted.
    static func findVertexProject(apiKey: String) async throws -> String? {
        let request = countTokensRequest(model: "mayu-echo-project-lookup", apiKey: apiKey)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = String(data: data, encoding: .utf8) ?? ""

        if let project = vertexProject(inError: body) {
            return project
        }

        if [400, 401, 403].contains(status) {
            throw LLMEngineError.apiError(RemoteAPIEngine.friendlyErrorMessage(from: body, statusCode: status))
        }

        return nil
    }

    /// The project in an error such as "Publisher model `projects/123/locations/…` was not found".
    static func vertexProject(inError body: String) -> String? {
        guard let match = body.firstMatch(of: #/projects/([A-Za-z0-9-]+)/locations//#) else {
            return nil
        }

        return String(match.1)
    }

    /// The Gemini models a Vertex AI API key can use. Nothing lists them for a key, so this
    /// asks about each Gemini model in OpenRouter's public list by counting the tokens in
    /// "Hi", which is free. Newest first.
    static func availableVertexModels(apiKey: String) async -> [APIModelOption] {
        // Without that list, nothing is offered, and the model's ID can be typed instead.
        let candidates = await OpenRouterCatalog.publisherModels("google")
            .filter { $0.id.hasPrefix("gemini") && isChatModel($0.id) }

        let available = await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask {
                    let request = countTokensRequest(model: candidate.id, apiKey: apiKey)
                    let status = try? await URLSession.shared.data(for: request).1 as? HTTPURLResponse
                    return (index, status?.statusCode == 200)
                }
            }

            var found = Set<Int>()
            for await (index, isAvailable) in group where isAvailable {
                found.insert(index)
            }
            return found
        }

        return candidates.enumerated()
            .filter { available.contains($0.offset) }
            .map { APIModelOption(id: "google/\($0.element.id)", displayName: $0.element.id, contextLength: $0.element.contextLength) }
    }

    static func countTokensRequest(model: String, apiKey: String) -> URLRequest {
        let encoded = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        var request = URLRequest(url: URL(string: "\(vertexKeyModelsURL)/\(encoded):countTokens")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"contents":[{"role":"user","parts":[{"text":"Hi"}]}]}"#.utf8)
        return request
    }

    /// Leaves out models that make images, speech, or embeddings, or only talk live.
    private static func isChatModel(_ id: String) -> Bool {
        let lowered = id.lowercased()
        return !["embedding", "image", "tts", "live", "audio", "aqa", "imagen", "veo"].contains {
            lowered.contains($0)
        }
    }

    // MARK: - Model details

    /// Asks the Gemini API about a model: how much it reads and writes, and whether it thinks.
    static func geminiModelInfoRequest(modelID: String, apiKey: String) -> URLRequest? {
        let id = modelID.hasPrefix("models/") ? String(modelID.dropFirst("models/".count)) : modelID

        guard let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(geminiNativeURL)/models/\(encoded)") else {
            return nil
        }

        var request = URLRequest(url: url)
        // It's helpful, but not worth a long wait.
        request.timeoutInterval = 5
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    static func geminiModelInfo(_ json: [String: Any]) -> APIModelInfo {
        func tokens(_ value: Any?) -> Int? {
            (value as? Int).flatMap { $0 > 0 ? $0 : nil }
        }

        return APIModelInfo(
            contextLength: tokens(json["inputTokenLimit"]),
            maximumReply: tokens(json["outputTokenLimit"]),
            // Which levels a thinking model takes changes between models, so it's learned
            // from the first one it turns down.
            efforts: json["thinking"] as? Bool == false ? [] : nil
        )
    }

}

// MARK: - Signing in to Google Cloud

/// The credential a connection's requests carry. Vertex AI with a service account needs a
/// short-lived Google Cloud access token, made from the saved key. Every other connection,
/// including Vertex AI with an API key, uses its key as is.
nonisolated enum APICredentials {
    static func credential(for config: APIProviderConfig, secret: String) async throws -> String {
        guard config.service == .vertexAI, !config.usesGoogleAPIKey else {
            return secret
        }

        do {
            return try await GoogleAccessTokens.shared.token(forServiceAccountKey: secret)
        } catch let error as LLMEngineError {
            throw error
        } catch let error as URLError {
            // Left as it is, so a dropped connection is tried again like any other.
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw LLMEngineError.apiError("Couldn’t sign in to Google Cloud: \(error.localizedDescription)")
        }
    }
}

/// A Google Cloud service account key: the JSON file the Cloud console downloads.
nonisolated struct GoogleServiceAccount: Decodable, Sendable {
    let projectID: String
    let privateKeyID: String?
    let privateKey: String
    let clientEmail: String
    let tokenURI: String?

    enum CodingKeys: String, CodingKey {
        case projectID = "project_id"
        case privateKeyID = "private_key_id"
        case privateKey = "private_key"
        case clientEmail = "client_email"
        case tokenURI = "token_uri"
    }

    enum KeyError: LocalizedError {
        case notAServiceAccountKey
        case unreadablePrivateKey(String)

        var errorDescription: String? {
            switch self {
            case .notAServiceAccountKey:
                return "This isn’t a service account key. In the Google Cloud console, open the service account, choose Keys, then Add Key › Create new key › JSON."
            case .unreadablePrivateKey(let reason):
                return "The key’s private key can’t be read (\(reason)). Create a new JSON key and try again."
            }
        }
    }

    static func parse(_ json: String) throws -> GoogleServiceAccount {
        guard let account = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)),
              !account.clientEmail.isEmpty, !account.privateKey.isEmpty else {
            throw KeyError.notAServiceAccountKey
        }

        return account
    }

    var tokenURL: URL {
        tokenURI.flatMap(URL.init(string:)) ?? URL(string: "https://oauth2.googleapis.com/token")!
    }

    /// Identifies this key, for keeping its token.
    var cacheKey: String {
        "\(clientEmail)|\(privateKeyID ?? "")"
    }

    /// A signed request for an access token (a JWT, RS256), good for an hour.
    func assertion(now: Date = Date(), scope: String = "https://www.googleapis.com/auth/cloud-platform") throws -> String {
        var header: [String: Any] = ["alg": "RS256", "typ": "JWT"]
        header["kid"] = privateKeyID

        let issued = Int(now.timeIntervalSince1970)
        let claims: [String: Any] = [
            "iss": clientEmail,
            "scope": scope,
            "aud": tokenURL.absoluteString,
            "iat": issued,
            "exp": issued + 3600
        ]

        let signingInput = try [header, claims]
            .map { Self.base64URL(try JSONSerialization.data(withJSONObject: $0, options: .sortedKeys)) }
            .joined(separator: ".")

        let key = try Self.rsaPrivateKey(fromPEM: privateKey)
        var error: Unmanaged<CFError>?

        guard let signature = SecKeyCreateSignature(
            key,
            .rsaSignatureMessagePKCS1v15SHA256,
            Data(signingInput.utf8) as CFData,
            &error
        ) as Data? else {
            throw KeyError.unreadablePrivateKey(error?.takeRetainedValue().localizedDescription ?? "signing failed")
        }

        return signingInput + "." + Self.base64URL(signature)
    }

    /// Reads the key's PEM text. Google's keys are PKCS #8, which wraps the PKCS #1 key the
    /// Security framework takes.
    static func rsaPrivateKey(fromPEM pem: String) throws -> SecKey {
        let isPKCS1 = pem.contains("BEGIN RSA PRIVATE KEY")
        let base64 = pem
            .split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("-----") }
            .joined()

        guard let der = Data(base64Encoded: base64) else {
            throw KeyError.unreadablePrivateKey("not PEM")
        }

        guard let pkcs1 = isPKCS1 ? der : DERReader.privateKeyInPKCS8(der) else {
            throw KeyError.unreadablePrivateKey("not an RSA key")
        }

        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate
        ]
        var error: Unmanaged<CFError>?

        guard let key = SecKeyCreateWithData(pkcs1 as CFData, attributes as CFDictionary, &error) else {
            throw KeyError.unreadablePrivateKey(error?.takeRetainedValue().localizedDescription ?? "rejected")
        }

        return key
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Just enough DER to take the RSA key out of a PKCS #8 wrapper.
nonisolated enum DERReader {
    /// PrivateKeyInfo ::= SEQUENCE { version INTEGER, algorithm SEQUENCE, privateKey OCTET STRING }
    static func privateKeyInPKCS8(_ der: Data) -> Data? {
        let bytes = [UInt8](der)
        var index = 0

        guard let outer = element(in: bytes, at: &index), outer.tag == 0x30 else {
            return nil
        }

        var inner = outer.start

        guard let version = element(in: bytes, at: &inner), version.tag == 0x02,
              let algorithm = element(in: bytes, at: &inner), algorithm.tag == 0x30,
              let key = element(in: bytes, at: &inner), key.tag == 0x04 else {
            return nil
        }

        return Data(bytes[key.start..<key.end])
    }

    /// Reads one tag-length-value element at `index` and moves past it.
    private static func element(in bytes: [UInt8], at index: inout Int) -> (tag: UInt8, start: Int, end: Int)? {
        guard index + 2 <= bytes.count else {
            return nil
        }

        let tag = bytes[index]
        var length = Int(bytes[index + 1])
        var start = index + 2

        if length & 0x80 != 0 {
            let count = length & 0x7F

            guard count > 0, count <= 4, start + count <= bytes.count else {
                return nil
            }

            length = bytes[start..<start + count].reduce(0) { $0 << 8 | Int($1) }
            start += count
        }

        guard start + length <= bytes.count else {
            return nil
        }

        index = start + length
        return (tag, start, start + length)
    }
}

/// Access tokens made from service account keys. Each lasts an hour, so it's kept and reused
/// until shortly before it runs out.
actor GoogleAccessTokens {
    static let shared = GoogleAccessTokens()

    private struct Token {
        let value: String
        let expires: Date
    }

    private var tokens: [String: Token] = [:]
    private var pending: [String: Task<Token, Error>] = [:]

    /// A token is replaced this long before it runs out, so a request never carries one that
    /// expires on the way.
    private static let refreshMargin: TimeInterval = 300

    func token(forServiceAccountKey json: String) async throws -> String {
        let account = try GoogleServiceAccount.parse(json)
        let key = account.cacheKey

        if let token = tokens[key], token.expires.timeIntervalSinceNow > Self.refreshMargin {
            return token.value
        }

        // Requests that start together share one sign-in.
        if let task = pending[key] {
            return try await task.value.value
        }

        let task = Task { try await Self.requestToken(for: account) }
        pending[key] = task
        defer { pending[key] = nil }

        let token = try await task.value
        tokens[key] = token
        return token.value
    }

    private static func requestToken(for account: GoogleServiceAccount) async throws -> Token {
        let (data, response) = try await URLSession.shared.data(for: try tokenRequest(for: account))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let token = try parseToken(data, statusCode: status)
        return Token(value: token.value, expires: token.expires)
    }

    nonisolated static func tokenRequest(for account: GoogleServiceAccount, now: Date = Date()) throws -> URLRequest {
        var request = URLRequest(url: account.tokenURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "grant_type", value: "urn:ietf:params:oauth:grant-type:jwt-bearer"),
            URLQueryItem(name: "assertion", value: try account.assertion(now: now))
        ]
        request.httpBody = form.percentEncodedQuery.map { Data($0.utf8) }
        return request
    }

    nonisolated static func parseToken(
        _ data: Data,
        statusCode: Int,
        now: Date = Date()
    ) throws -> (value: String, expires: Date) {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]

        guard (200..<300).contains(statusCode), let value = json["access_token"] as? String else {
            let reason = json["error_description"] as? String ?? json["error"] as? String ?? "HTTP \(statusCode)"
            throw LLMEngineError.apiError("Google Cloud didn’t accept the service account key: \(reason)")
        }

        let lifetime = json["expires_in"] as? Int ?? 3600
        return (value, now.addingTimeInterval(TimeInterval(lifetime)))
    }
}
