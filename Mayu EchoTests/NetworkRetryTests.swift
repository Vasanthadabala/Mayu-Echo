import Foundation
import Testing
@testable import Mayu_Echo

struct NetworkRetryTests {
    @Test func triesAgainOnlyWhenTheNetworkFailed() {
        #expect(NetworkRetry.isTransient(URLError(.networkConnectionLost)))
        #expect(NetworkRetry.isTransient(URLError(.timedOut)))
        #expect(NetworkRetry.isTransient(URLError(.notConnectedToInternet)))
        #expect(NetworkRetry.isTransient(NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)))
        // Stopping, a bad address, or an error from the server itself won't get better.
        #expect(!NetworkRetry.isTransient(URLError(.cancelled)))
        #expect(!NetworkRetry.isTransient(URLError(.badURL)))
        #expect(!NetworkRetry.isTransient(LLMEngineError.apiError("Overloaded")))
        #expect(!NetworkRetry.isTransient(CancellationError()))
    }

    @Test func waitsLongerEachTimeAndNeverGivesUp() {
        #expect((1...7).map(NetworkRetry.delay(beforeRetry:)) == [2, 4, 8, 15, 30, 30, 30])
        // After a long while it tries once a minute, for as long as it takes.
        #expect(NetworkRetry.delay(beforeRetry: 11) == 60)
        #expect(NetworkRetry.delay(beforeRetry: 500) == 60)
    }

    /// These mean there's no internet, so the work waits for it instead of failing.
    @Test func knowsWhenThereIsNoInternet() {
        #expect(NetworkRetry.isOffline(URLError(.cannotFindHost)))
        #expect(NetworkRetry.isOffline(URLError(.notConnectedToInternet)))
        #expect(NetworkRetry.isOffline(URLError(.dnsLookupFailed)))
        #expect(!NetworkRetry.isOffline(URLError(.networkConnectionLost)))
        #expect(!NetworkRetry.isOffline(URLError(.timedOut)))
    }

    // MARK: - Gemini's thinking

    /// Otherwise nothing arrives while Gemini thinks, which can take minutes.
    @Test func geminiStreamsItsThinking() throws {
        let payload = Self.payload(Self.vertex, effort: .high)
        let thinking = try #require(((payload["extra_body"] as? [String: Any])?["google"] as? [String: Any])?["thinking_config"] as? [String: Any])
        #expect(thinking["include_thoughts"] as? Bool == true)
        #expect(thinking["thinking_level"] as? String == "high")
        // Vertex AI turns down both together.
        #expect(payload["reasoning_effort"] == nil)

        let noEffort = Self.payload(Self.vertex, effort: nil)
        let config = ((noEffort["extra_body"] as? [String: Any])?["google"] as? [String: Any])?["thinking_config"] as? [String: Any]
        #expect(config?["thinking_level"] == nil)
        #expect(RemoteChatRequest.geminiThinkingLevel(.max) == "high")
    }

    @Test func otherServersAndRefusalsUseTheUsualSetting() {
        let plain = Self.payload(Self.vertex, effort: .medium, adjustments: [.plainGeminiThinking])
        #expect(plain["extra_body"] == nil)
        #expect(plain["reasoning_effort"] as? String == "medium")

        let other = APIProviderConfig(name: "n", baseURL: "https://api.example.com/v1", format: .openAICompatible, modelID: "m")
        let payload = Self.payload(other, effort: .low)
        #expect(payload["extra_body"] == nil)
        #expect(payload["reasoning_effort"] as? String == "low")
    }

    @Test func fallsBackWhenAModelRefusesThoseSettings() {
        var request = RemoteChatRequest(
            config: Self.vertex, apiKey: "k", messages: [LLMMessage(role: .user, content: "Hi")],
            options: LLMGenerationOptions(), toolAccess: .none
        )
        request.effort = .high
        var recovery = RequestRecovery(request, info: nil, limits: ServerLimits())

        let recovered = recovery.recover(from: "thinking_level is not supported for this model.", statusCode: 400)
        #expect(recovered)
        #expect(recovery.limits.adjustments.contains(.plainGeminiThinking))
    }

    @Test func recognizesGeminisThoughts() {
        #expect(RemoteAPIEngine.isGeminiThought(["content": "x", "extra_content": ["google": ["thought": true]]]))
        #expect(!RemoteAPIEngine.isGeminiThought(["content": "x", "extra_content": ["google": ["thought_signature": "s"]]]))
        #expect(!RemoteAPIEngine.isGeminiThought(["content": "x"]))
    }

    // MARK: - Helpers

    private static let vertex = APIProviderConfig(
        name: "Vertex", baseURL: GoogleAI.vertexBaseURL(project: "p", location: "global"),
        format: .openAICompatible, modelID: "google/gemini-4-argon", service: .vertexAI,
        googleCloudProject: "p", googleCloudLocation: "global", googleCloudAuth: .apiKey
    )

    private static func payload(
        _ config: APIProviderConfig,
        effort: ReasoningEffort?,
        adjustments: Set<RequestAdjustment> = []
    ) -> [String: Any] {
        var request = RemoteChatRequest(
            config: config, apiKey: "k", messages: [LLMMessage(role: .user, content: "Hi")],
            options: LLMGenerationOptions(), toolAccess: .none
        )
        request.effort = effort
        return request.payload(adjustments: adjustments)
    }
}

struct ConnectionKeepAliveTests {
    /// Quiet connections were being closed after about 20 seconds, so while a reply is on its
    /// way the connection to that server is kept busy, once for all the replies sharing it.
    @Test func keepsEachServersConnectionBusyWhileRepliesAreOnTheirWay() throws {
        let keepAlive = ConnectionKeepAlive.shared
        let vertex = try #require(URL(string: "https://keepalive-test.example.com/v1/projects/p/locations/global/endpoints/openapi"))

        let first = try #require(keepAlive.begin(vertex))
        #expect(first == "https://keepalive-test.example.com")
        let second = try #require(keepAlive.begin(vertex))
        #expect(keepAlive.isKeepingBusy(first))

        keepAlive.end(second)
        #expect(keepAlive.isKeepingBusy(first))
        keepAlive.end(first)
        #expect(!keepAlive.isKeepingBusy(first))

        // Servers on this Mac don't need it.
        #expect(keepAlive.begin(try #require(URL(string: "http://127.0.0.1:11434/v1"))) == nil)
        #expect(keepAlive.begin(try #require(URL(string: "https://scripted.localhost/v1"))) == nil)
        #expect(ConnectionKeepAlive.interval < 20)
    }
}
