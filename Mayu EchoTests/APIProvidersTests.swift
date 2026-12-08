import Foundation
import Testing
@testable import Mayu_Echo

struct APIProvidersTests {
    @Test func vertexAIConnectionsAreNamedAfterTheModelAlone() {
        #expect(APIProviderConfig.defaultVertexAIName(modelID: "google/gemini-4-neon") == "gemini-4-neon")
        #expect(APIProviderConfig.defaultVertexAIName(modelID: "") == "Vertex AI")

        func vertex(_ name: String) -> APIProviderConfig {
            APIProviderConfig(
                name: name,
                baseURL: GoogleAI.vertexBaseURL(project: "p", location: "global"),
                format: .openAICompatible,
                modelID: "google/gemini-4-neon",
                service: .vertexAI
            )
        }

        // The old default loses its suffix; a name the user typed is kept.
        #expect(vertex("gemini-4-neon (Vertex AI)").withoutOldDefaultName.name == "gemini-4-neon")
        #expect(vertex("Work Gemini (Vertex AI)").withoutOldDefaultName.name == "Work Gemini (Vertex AI)")
    }

    @Test func shortModelNamesLeaveOutQuantizationAndFormat() {
        #expect(LLMModel.qwen35_9B4Bit.shortDisplayName == "Qwen3.5 9B")
        #expect(LLMModel.llamaCppQwen3_4B.shortDisplayName == "Qwen3 4B")
        #expect(LLMModel.llamaCppQwen3Coder30B.shortDisplayName == "Qwen3 Coder 30B-A3B")
    }

    @Test func listsOpenAIChatModelsNewestFirst() throws {
        let json = #"""
        {"object": "list", "data": [
          {"id": "gpt-4o", "created": 100},
          {"id": "gpt-4o-2024-08-06", "created": 90},
          {"id": "gpt-4-0613", "created": 10},
          {"id": "gpt-6.2-astra", "created": 300},
          {"id": "o3", "created": 200},
          {"id": "text-embedding-3-large", "created": 400},
          {"id": "whisper-1", "created": 400},
          {"id": "dall-e-3", "created": 400},
          {"id": "tts-1", "created": 400},
          {"id": "gpt-image-1", "created": 400},
          {"id": "gpt-4o-realtime-preview", "created": 400},
          {"id": "gpt-4o-mini-transcribe", "created": 400},
          {"id": "gpt-3.5-turbo-instruct", "created": 400},
          {"id": "omni-moderation-latest", "created": 400},
          {"id": "babbage-002", "created": 400}
        ]}
        """#

        // Dated copies of a listed model are left out, but not a dated model on its own.
        #expect(try OpenAIModels.parse(Data(json.utf8)).map(\.id) == ["gpt-6.2-astra", "o3", "gpt-4o", "gpt-4-0613"])
    }

    @Test func listsAnthropicModelsWithTheirLimits() throws {
        let json = #"""
        {"data": [
          {"type": "model", "id": "claude-opus-5-5", "display_name": "Claude Opus 5.5",
           "max_input_tokens": 1000000, "max_tokens": 128000},
          {"type": "model", "id": "claude-haiku-5-5", "display_name": "Claude Haiku 5.5"}
        ], "has_more": false}
        """#

        let models = try AnthropicModels.parse(Data(json.utf8))
        #expect(models == [
            APIModelOption(id: "claude-opus-5-5", displayName: "Claude Opus 5.5", contextLength: 1_000_000, maximumReply: 128_000),
            APIModelOption(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5")
        ])
    }

    @Test func readsOneMakersModelsFromOpenRouter() {
        let json = #"""
        {"data": [
          {"id": "google/gemini-3.5-flash", "created": 100, "context_length": 1048576},
          {"id": "google/gemini-4-argon:batch", "created": 300, "context_length": 1048576},
          {"id": "google/gemini-4-argon", "created": 300, "context_length": 1048576},
          {"id": "openai/gpt-6.2-astra", "created": 400, "context_length": 1050000},
          {"id": "google/gemma-3-27b-it:free", "created": 200, "context_length": 0}
        ]}
        """#

        #expect(OpenRouterCatalog.parsePublisherModels(Data(json.utf8), publisher: "google") == [
            .init(id: "gemini-4-argon", contextLength: 1_048_576),
            .init(id: "gemma-3-27b-it", contextLength: nil),
            .init(id: "gemini-3.5-flash", contextLength: 1_048_576)
        ])
    }

    @Test func tagsConnectionsWithWhoRunsThem() {
        func tag(_ baseURL: String, _ service: APIService? = nil) -> String? {
            APIProviderConfig(name: "n", baseURL: baseURL, format: .openAICompatible, modelID: "m", service: service).providerTag
        }

        #expect(tag("http://localhost:11434/v1") == "On this Mac")
        #expect(tag(OpenRouterCatalog.baseURL) == "OpenRouter")
        #expect(tag(OpenAIModels.baseURL) == "OpenAI")
        #expect(tag(AnthropicModels.baseURL) == "Anthropic")
        #expect(tag(GoogleAI.geminiBaseURL, .gemini) == "Gemini")
        #expect(tag(GoogleAI.vertexBaseURL(project: "p", location: "global"), .vertexAI) == "Vertex AI")
        #expect(tag("https://api.example.com/v1") == nil)
    }

    @Test func everyProviderHasAPlaceInTheSheet() {
        #expect(APIProviderKind.allCases.map(\.title)
            == ["OpenRouter", "Google Gemini", "Vertex AI (Google Cloud)", "OpenAI", "Anthropic", "Other"])
        #expect(APIProviderKind.allCases.allSatisfy { !$0.summary.isEmpty && !$0.systemImage.isEmpty })
    }
}
