import Foundation
import Security
import Testing
@testable import Mayu_Echo

struct GoogleCloudTests {
    // MARK: - Endpoints and models

    @Test func vertexAddressesFollowTheLocation() {
        #expect(GoogleAI.vertexBaseURL(project: "p", location: "global")
            == "https://aiplatform.googleapis.com/v1/projects/p/locations/global/endpoints/openapi")
        #expect(GoogleAI.vertexBaseURL(project: "p", location: "us-central1")
            == "https://us-central1-aiplatform.googleapis.com/v1/projects/p/locations/us-central1/endpoints/openapi")
    }

    @Test func listsOnlyGeminiModelsThatCanChat() throws {
        let json = #"""
        {"models": [
          {"name": "models/gemini-4-hydrogen", "displayName": "Gemini 4 Hydrogen", "inputTokenLimit": 1048576,
           "outputTokenLimit": 65536, "supportedGenerationMethods": ["generateContent", "countTokens"]},
          {"name": "models/gemini-embedding-001", "supportedGenerationMethods": ["embedContent"]},
          {"name": "models/gemini-3.5-flash-image", "supportedGenerationMethods": ["generateContent"]},
          {"name": "models/gemini-3.5-flash", "displayName": "Gemini 3.5 Flash", "supportedActions": ["generateContent"]}
        ]}
        """#

        let models = try GoogleAI.parseGeminiModels(Data(json.utf8))
        #expect(models.map(\.id) == ["gemini-4-hydrogen", "gemini-3.5-flash"])
        #expect(models.first?.displayName == "Gemini 4 Hydrogen")
        #expect(models.first?.contextLength == 1_048_576)
        #expect(models.first?.maximumReply == 65_536)
    }

    @Test func listsVertexGeminiModelsOnce() throws {
        let json = #"""
        {"publisherModels": [
          {"name": "publishers/google/models/gemini-4-carbon"},
          {"name": "publishers/google/models/gemini-4-carbon"},
          {"name": "publishers/google/models/imagen-4.0-generate"},
          {"name": "publishers/google/models/gemini-3.5-flash-live"},
          {"name": "publishers/google/models/gemini-3.5-flash"}
        ]}
        """#

        #expect(try GoogleAI.parseVertexModels(Data(json.utf8)).map(\.id)
            == ["google/gemini-4-carbon", "google/gemini-3.5-flash"])
    }

    @Test func asksTheGeminiAPIAboutAModel() throws {
        let config = APIProviderConfig(
            name: "Gemini", baseURL: GoogleAI.geminiBaseURL, format: .openAICompatible,
            modelID: "gemini-3.5-flash", service: .gemini
        )
        let request = try #require(APIModelInfo.request(for: config, apiKey: "key"))

        #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "key")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)

        let thinking = APIModelInfo.parse(
            Data(#"{"inputTokenLimit": 1048576, "outputTokenLimit": 65536, "thinking": true}"#.utf8),
            for: config
        )
        #expect(thinking == APIModelInfo(contextLength: 1_048_576, maximumReply: 65_536, efforts: nil))

        let notThinking = APIModelInfo.parse(Data(#"{"thinking": false}"#.utf8), for: config)
        #expect(notThinking?.efforts == [])
    }

    @Test func savedConnectionsWithoutAServiceStillLoad() throws {
        let old = #"{"id":"a","name":"n","baseURL":"https://x","format":"OpenAI-compatible","modelID":"m"}"#
        let config = try JSONDecoder().decode(APIProviderConfig.self, from: Data(old.utf8))
        #expect(config.service == nil)
        #expect(config.googleCloudProject == nil)
    }

    @Test func otherConnectionsUseTheirKeyAsIs() async throws {
        let config = APIProviderConfig(name: "n", baseURL: "https://x", format: .openAICompatible, modelID: "m")
        #expect(try await APICredentials.credential(for: config, secret: "sk-1") == "sk-1")
        #expect(try await APICredentials.credential(for: Self.vertex(.apiKey), secret: "AQ.1") == "AQ.1")
    }

    // MARK: - Vertex AI API keys

    /// Vertex AI's OpenAI-compatible endpoint turns an API key down as a bearer token.
    @Test func vertexAPIKeysGoInGooglesHeader() throws {
        let withKey = try Self.chatRequest(Self.vertex(.apiKey), apiKey: "AQ.key")
        #expect(withKey.value(forHTTPHeaderField: "x-goog-api-key") == "AQ.key")
        #expect(withKey.value(forHTTPHeaderField: "Authorization") == nil)

        for auth in [GoogleCloudAuth.serviceAccount, nil] {
            let withToken = try Self.chatRequest(Self.vertex(auth), apiKey: "ya29.token")
            #expect(withToken.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.token")
            #expect(withToken.value(forHTTPHeaderField: "x-goog-api-key") == nil)
        }
    }

    @Test func vertexConnectionsSavedBeforeAPIKeysUseTheirServiceAccount() throws {
        let old = #"{"id":"a","name":"n","baseURL":"https://x","format":"OpenAI-compatible","modelID":"m","service":"vertexAI"}"#
        let config = try JSONDecoder().decode(APIProviderConfig.self, from: Data(old.utf8))
        #expect(config.googleCloudAuth == nil)
        #expect(!config.usesGoogleAPIKey)

        let saved = try JSONDecoder().decode(APIProviderConfig.self, from: JSONEncoder().encode(Self.vertex(.apiKey)))
        #expect(saved.usesGoogleAPIKey)
    }

    @Test func findsTheProjectAVertexKeyBelongsTo() {
        let body = #"""
        [{"error": {"code": 404, "message": "Publisher model `projects/104998653773/locations/asia-southeast1/publishers/google/models/mayu-echo-project-lookup` was not found or your project does not have access to it.", "status": "NOT_FOUND"}}]
        """#
        #expect(GoogleAI.vertexProject(inError: body) == "104998653773")
        #expect(GoogleAI.vertexProject(inError: "Publisher model `projects/my-app-1/locations/global/publishers/…`") == "my-app-1")
        #expect(GoogleAI.vertexProject(inError: #"{"error": {"code": 401, "status": "UNAUTHENTICATED"}}"#) == nil)
    }

    // MARK: - Thought signatures

    /// Gemini 3 turns down a step whose tool calls have no signature: "Function call is
    /// missing a thought_signature in functionCall parts".
    @Test func geminiToolCallsAlwaysCarryASignature() throws {
        let unsigned = LLMMessage(role: .assistant, content: "", toolCalls: [
            ToolCallRequest(id: "a", name: "find_files", argumentsJSON: "{}"),
            ToolCallRequest(id: "b", name: "read_file", argumentsJSON: "{}")
        ])
        var signed = LLMMessage(role: .assistant, content: "", toolCalls: [
            ToolCallRequest(id: "c", name: "read_file", argumentsJSON: "{}")
        ])
        signed.providerReply = .openAIFields(
            message: Data("{}".utf8),
            toolCalls: ["c": Data(#"{"google":{"thought_signature":"real"}}"#.utf8)]
        )
        let messages = [
            LLMMessage(role: .user, content: "Go"),
            unsigned,
            LLMMessage(role: .tool, content: "1", toolCallID: "a"),
            LLMMessage(role: .tool, content: "2", toolCallID: "b"),
            signed,
            LLMMessage(role: .tool, content: "3", toolCallID: "c")
        ]

        let calls = try Self.sentToolCalls(messages, config: Self.vertex(.apiKey))
        // Only the first call of a step gets one, as Gemini does it.
        #expect(Self.signature(calls[0]) == "skip_thought_signature_validator")
        #expect(calls[1]["extra_content"] == nil)
        #expect(Self.signature(calls[2]) == "real")

        let other = APIProviderConfig(name: "n", baseURL: "https://api.example.com/v1", format: .openAICompatible, modelID: "m")
        #expect(try Self.sentToolCalls(messages, config: other).prefix(2).allSatisfy { $0["extra_content"] == nil })
    }

    @Test func shorteningTheHistoryKeepsGeminisSignatures() {
        var reply = LLMMessage(role: .assistant, content: "", toolCalls: [
            ToolCallRequest(id: "a", name: "read_file", argumentsJSON: "{}")
        ])
        let signature = Data(#"{"google":{"thought_signature":"real"}}"#.utf8)
        reply.providerReply = .openAIFields(message: Data(#"{"reasoning_content":"long"}"#.utf8), toolCalls: ["a": signature])
        let messages = [
            LLMMessage(role: .user, content: "Go"),
            reply,
            LLMMessage(role: .tool, content: String(repeating: "x", count: 4_000), toolCallID: "a")
        ]

        let shortened = ConversationHistory.fitted(messages, tokenBudget: 1)
        #expect(shortened[1].providerReply?.extraContent(forToolCall: "a") != nil)
        #expect(shortened[1].providerReply?.openAIMessageFields.isEmpty == true)
    }

    @Test func checksVertexModelsWithAFreeTokenCount() throws {
        let request = GoogleAI.countTokensRequest(model: "gemini-3.5-flash", apiKey: "AQ.key")
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString
            == "https://aiplatform.googleapis.com/v1/publishers/google/models/gemini-3.5-flash:countTokens")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "AQ.key")
        let body = try #require(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
        #expect(body.contains(#""contents""#))
    }

    // MARK: - Service account sign-in

    @Test(arguments: [false, true])
    func signsTheTokenRequestWithTheKey(isPKCS1: Bool) throws {
        let (json, privateKey) = try Self.serviceAccountKey(pkcs1: isPKCS1)
        let account = try GoogleServiceAccount.parse(json)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        #expect(account.projectID == "my-project")
        #expect(account.clientEmail == "bot@my-project.iam.gserviceaccount.com")

        let parts = try account.assertion(now: now).split(separator: ".").map(String.init)
        #expect(parts.count == 3)

        let header = try Self.json(parts[0])
        #expect(header["alg"] as? String == "RS256")
        #expect(header["kid"] as? String == "key-1")

        let claims = try Self.json(parts[1])
        #expect(claims["iss"] as? String == "bot@my-project.iam.gserviceaccount.com")
        #expect(claims["aud"] as? String == "https://oauth2.googleapis.com/token")
        #expect(claims["scope"] as? String == "https://www.googleapis.com/auth/cloud-platform")
        #expect(claims["iat"] as? Int == 1_800_000_000)
        #expect(claims["exp"] as? Int == 1_800_003_600)

        let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
        let signature = try #require(Self.base64URLDecoded(parts[2]))
        #expect(SecKeyVerifySignature(
            publicKey,
            .rsaSignatureMessagePKCS1v15SHA256,
            Data("\(parts[0]).\(parts[1])".utf8) as CFData,
            signature as CFData,
            nil
        ))
    }

    @Test func tradesTheSignedRequestForAToken() throws {
        let (json, _) = try Self.serviceAccountKey(pkcs1: false)
        let request = try GoogleAccessTokens.tokenRequest(for: try GoogleServiceAccount.parse(json))
        let body = String(data: try #require(request.httpBody), encoding: .utf8) ?? ""

        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://oauth2.googleapis.com/token")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        #expect(body.hasPrefix("grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer&assertion="))

        let now = Date(timeIntervalSince1970: 1_000)
        let token = try GoogleAccessTokens.parseToken(
            Data(#"{"access_token":"ya29.abc","expires_in":3599,"token_type":"Bearer"}"#.utf8),
            statusCode: 200,
            now: now
        )
        #expect(token.value == "ya29.abc")
        #expect(token.expires == now.addingTimeInterval(3599))

        #expect(throws: LLMEngineError.self) {
            try GoogleAccessTokens.parseToken(
                Data(#"{"error":"invalid_grant","error_description":"Invalid JWT Signature."}"#.utf8),
                statusCode: 400
            )
        }
    }

    @Test func turnsDownFilesThatAreNotServiceAccountKeys() {
        #expect(throws: GoogleServiceAccount.KeyError.self) {
            try GoogleServiceAccount.parse(#"{"type": "authorized_user", "client_id": "x"}"#)
        }
    }

    // MARK: - Helpers

    private static func vertex(_ auth: GoogleCloudAuth?) -> APIProviderConfig {
        APIProviderConfig(
            name: "Vertex", baseURL: GoogleAI.vertexBaseURL(project: "p", location: "global"),
            format: .openAICompatible, modelID: "google/gemini-3.5-flash", service: .vertexAI,
            googleCloudProject: "p", googleCloudLocation: "global", googleCloudAuth: auth
        )
    }

    private static func sentToolCalls(_ messages: [LLMMessage], config: APIProviderConfig) throws -> [[String: Any]] {
        let request = RemoteChatRequest(
            config: config, apiKey: "k", messages: messages, options: LLMGenerationOptions(), toolAccess: .full
        )
        let sent = try #require(request.payload(adjustments: [])["messages"] as? [[String: Any]])
        return sent.flatMap { $0["tool_calls"] as? [[String: Any]] ?? [] }
    }

    private static func signature(_ call: [String: Any]) -> String? {
        ((call["extra_content"] as? [String: Any])?["google"] as? [String: Any])?["thought_signature"] as? String
    }

    private static func chatRequest(_ config: APIProviderConfig, apiKey: String) throws -> URLRequest {
        try RemoteChatRequest(
            config: config,
            apiKey: apiKey,
            messages: [LLMMessage(role: .user, content: "Hi")],
            options: LLMGenerationOptions(),
            toolAccess: .none
        ).urlRequest(adjustments: [])
    }

    /// A service account key file with a new RSA key, wrapped like Google's (PKCS #8) or not.
    private static func serviceAccountKey(pkcs1: Bool) throws -> (json: String, key: SecKey) {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
        var error: Unmanaged<CFError>?
        let key = try #require(SecKeyCreateRandomKey(attributes as CFDictionary, &error))
        let rsa = [UInt8](try #require(SecKeyCopyExternalRepresentation(key, &error) as Data?))

        let der: [UInt8]
        let label: String

        if pkcs1 {
            der = rsa
            label = "RSA PRIVATE KEY"
        } else {
            let rsaEncryption: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00]
            der = element(0x30, [0x02, 0x01, 0x00] + element(0x30, rsaEncryption) + element(0x04, rsa))
            label = "PRIVATE KEY"
        }

        let base64 = Data(der).base64EncodedString(options: .lineLength64Characters)
        let pem = "-----BEGIN \(label)-----\n\(base64)\n-----END \(label)-----\n"
        let file: [String: Any] = [
            "type": "service_account",
            "project_id": "my-project",
            "private_key_id": "key-1",
            "private_key": pem,
            "client_email": "bot@my-project.iam.gserviceaccount.com",
            "token_uri": "https://oauth2.googleapis.com/token"
        ]
        let json = String(data: try JSONSerialization.data(withJSONObject: file), encoding: .utf8) ?? ""
        return (json, key)
    }

    private static func element(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        var length = content.count
        guard length >= 0x80 else {
            return [tag, UInt8(length)] + content
        }

        var bytes: [UInt8] = []
        while length > 0 {
            bytes.insert(UInt8(length & 0xFF), at: 0)
            length >>= 8
        }
        return [tag, 0x80 | UInt8(bytes.count)] + bytes + content
    }

    private static func base64URLDecoded(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }

    private static func json(_ part: String) throws -> [String: Any] {
        let data = try #require(base64URLDecoded(part))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
