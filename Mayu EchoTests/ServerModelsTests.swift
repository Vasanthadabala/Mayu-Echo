import Foundation
import Testing
@testable import Mayu_Echo

struct ServerModelsTests {
    private func config(_ baseURL: String, format: APIProviderFormat = .openAICompatible) -> APIProviderConfig {
        var draft = APIProviderDraft()
        draft.name = "Server"
        draft.baseURL = baseURL
        draft.format = format
        return draft.config
    }

    @Test func readsOpenAIStyleListsSortedWithoutEmbeddings() throws {
        let json = """
        {"object":"list","data":[
          {"id":"zeta/model","context_length":32768},
          {"id":"auto/coding:free","name":"Auto Coding","context_window":128000},
          {"id":"text-embedding-3-small"},
          {"id":"zeta/model"},
          {"id":"local","max_model_len":8192}
        ]}
        """
        let models = try ServerModels.parse(Data(json.utf8))

        #expect(models.map(\.id) == ["auto/coding:free", "local", "zeta/model"])
        #expect(models[0].displayName == "Auto Coding")
        #expect(models[0].contextLength == 128_000)
        #expect(models[1].contextLength == 8192)
        #expect(models[2].contextLength == 32768)
    }

    @Test func readsAnthropicStyleAndBareLists() throws {
        let anthropic = """
        {"data":[{"id":"claude-x","display_name":"Claude X","max_input_tokens":200000}],"has_more":false}
        """
        let anthropicModels = try ServerModels.parse(Data(anthropic.utf8))
        #expect(anthropicModels.first?.displayName == "Claude X")
        #expect(anthropicModels.first?.contextLength == 200_000)

        let bare = try ServerModels.parse(Data(#"[{"id":"a"},{"id":"b"}]"#.utf8))
        #expect(bare.map(\.id) == ["a", "b"])

        let ollamaEmpty = try ServerModels.parse(Data(#"{"object":"list","data":null}"#.utf8))
        #expect(ollamaEmpty.isEmpty)
    }

    @Test func requestUsesEachFormatsKeyHeader() throws {
        let openAI = try #require(ServerModels.request(for: config("https://example.com/api/v1/"), apiKey: " key "))
        #expect(openAI.url?.absoluteString == "https://example.com/api/v1/models")
        #expect(openAI.value(forHTTPHeaderField: "Authorization") == "Bearer key")

        let anthropic = try #require(ServerModels.request(
            for: config("https://example.com/v1", format: .anthropicCompatible),
            apiKey: "key"
        ))
        #expect(anthropic.value(forHTTPHeaderField: "x-api-key") == "key")
        #expect(anthropic.value(forHTTPHeaderField: "anthropic-version") != nil)
        #expect(anthropic.value(forHTTPHeaderField: "Authorization") == nil)

        let noKey = try #require(ServerModels.request(for: config("http://localhost:1234/v1"), apiKey: ""))
        #expect(noKey.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func noRequestWithoutAWebAddress() {
        #expect(ServerModels.request(for: config(""), apiKey: "key") == nil)
        #expect(ServerModels.request(for: config("example"), apiKey: "key") == nil)
    }

    @Test func tellsFreeModelsByIDOrPrice() throws {
        let json = """
        {"data":[
          {"id":"a:free"},
          {"id":"b","pricing":{"prompt":"0","completion":"0"}},
          {"id":"c","pricing":{"prompt":"0.000002","completion":"0.00001"}},
          {"id":"d"}
        ]}
        """
        let models = try ServerModels.parse(Data(json.utf8))

        #expect(models.map(\.isFree) == [true, true, false, nil])
        #expect(ServerModels.hasFreeChoice(models))
        #expect(ServerModels.freeOnly(models).map(\.id) == ["a:free", "b"])

        // When nothing says which are free, "free only" keeps them all.
        let unknown = [APIModelOption(id: "x", displayName: "x"), APIModelOption(id: "y", displayName: "y")]
        #expect(!ServerModels.hasFreeChoice(unknown))
        #expect(ServerModels.freeOnly(unknown).count == 2)
    }

    @Test func followingConnectionOffersEachListedModel() {
        var config = config("https://example.com/v1")
        config.modelID = "first"
        config.contextLength = 64_000
        config.followsServerList = true

        // Without a list yet, it offers its own model, as before.
        ServerModelCache.remove(for: config.id)
        #expect(config.asLLMModels.map(\.id) == [config.llmModelID])

        ServerModelCache.store([
            APIModelOption(id: "first", displayName: "First", contextLength: 200_000, isFree: true),
            APIModelOption(id: "paid/model", displayName: "Paid", isFree: false)
        ], for: config.id)
        defer { ServerModelCache.remove(for: config.id) }

        let models = config.asLLMModels
        #expect(models.map(\.repository) == ["first", "paid/model"])
        #expect(models.allSatisfy { $0.apiProviderConfigID == config.id && config.offers($0.id) })
        #expect(models.map(\.contextLength) == [200_000, 64_000])

        let paid = config.resolved(for: models[1])
        #expect(paid.modelID == "paid/model")
        #expect(paid.contextLength == 64_000)
        #expect(config.resolved(for: models[0]).contextLength == 200_000)

        config.freeModelsOnly = true
        #expect(config.asLLMModels.map(\.repository) == ["first"])

        // A connection that doesn't follow the list sends its own model.
        config.followsServerList = nil
        #expect(config.asLLMModels.count == 1)
        #expect(config.resolved(for: models[1]).modelID == "first")
        #expect(!config.offers("api-other"))
    }

    @Test func onlyFollowingConnectionsWithOldListsAreStale() {
        var following = config("https://example.com/v1")
        following.followsServerList = true
        let fixed = config("https://example.com/v1")
        let now = Date.now
        defer { ServerModelCache.remove(for: following.id) }

        ServerModelCache.remove(for: following.id)
        #expect(ServerModelCache.stale(in: [following, fixed], now: now).map(\.id) == [following.id])

        ServerModelCache.store([APIModelOption(id: "m", displayName: "m")], for: following.id, at: now)
        #expect(ServerModelCache.stale(in: [following], now: now.addingTimeInterval(60)).isEmpty)
        #expect(ServerModelCache.stale(in: [following], now: now.addingTimeInterval(ServerModelCache.maximumAge)).count == 1)
    }
}
