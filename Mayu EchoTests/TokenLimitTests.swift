import Foundation
import Testing
@testable import Mayu_Echo

// MARK: - Sharing the context window

struct TokenBudgetTests {
    @Test func aLongReplyLimitCannotCrowdOutTheQuestion() {
        for limit in LLMGenerationOptions.Intelligence.allCases.map(\.generationPreset.maxTokens) {
            let small = TokenBudget(contextLength: 8_192, requestedReply: limit)
            #expect(small.reservedReply == 2_048)
            #expect(small.input == 5_120)
        }
    }

    @Test func shortChatsLeaveRoomForLongReplies() {
        let budget = TokenBudget(contextLength: 128_000, requestedReply: 128_000)
        #expect(budget.reply(afterInput: 10_000) > 110_000)
        #expect(budget.reply(afterInput: budget.input) == 32_000)
        #expect(TokenBudget(contextLength: 1_000_000, requestedReply: 128_000).reply(afterInput: 500_000) == 128_000)
        #expect(TokenBudget(contextLength: 128_000, requestedReply: 4_096).reply(afterInput: 0) == 4_096)

        // A model on this Mac with a 32K window: a new chat leaves most of it for the reply,
        // a long one still gets a quarter, and Low's own limit holds either way.
        let local = TokenBudget(contextLength: 32_768, requestedReply: 32_768)
        #expect(local.reply(afterInput: 2_000) == 28_220)
        #expect(local.reply(afterInput: 20_000) == 8_192)
        #expect(TokenBudget(contextLength: 32_768, requestedReply: 8_192).reply(afterInput: 2_000) == 8_192)
    }

    @Test(arguments: [2_048, 4_096, 8_192, 32_768, 128_000, 200_000, 1_000_000])
    func everythingFits(window: Int) {
        for requested in [1, 1_024, 8_192, 32_768, 128_000] {
            let budget = TokenBudget(contextLength: window, requestedReply: requested)

            for input in stride(from: 0, through: budget.input, by: max(budget.input / 20, 1)) {
                let reply = budget.reply(afterInput: input)
                #expect(reply >= 1 && reply <= requested)
                #expect(input + reply <= window, "\(input) + \(reply) > \(window)")
            }
        }
    }

    @Test(arguments: [
        ("1M", 1_000_000), ("1m tokens", 1_000_000), ("1.05M", 1_050_000), ("200K", 200_000), ("128k", 128_000),
        ("128000", 128_000), ("128,000", 128_000), ("1,000,000", 1_000_000), ("200.000", 200_000),
        ("1.000.000", 1_000_000), ("1,28,000", 128_000), ("10,00,000", 1_000_000), (" 32 768 ", 32_768), ("32_768", 32_768), ("1,000K", 1_000_000)
    ])
    func readsTokenCounts(text: String, expected: Int) {
        #expect(TokenCount.parse(text) == expected)
    }

    @Test(arguments: ["", "abc", "M", "1MK", "1.5", "-5", "1e6", "0", "1B", "1 million", "١٢٨", "12,34", "999999999999", "9999M"])
    func doesNotGuessTokenCounts(text: String) {
        #expect(TokenCount.parse(text) == nil)
    }

    @Test(arguments: ["en_US", "en_IN", "de_DE", "fr_FR", "de_CH", "en_ZA", "ja_JP"])
    func readsNumbersTheWayTheAppShowsThem(region: String) {
        for count in [2_048, 32_768, 128_000, 200_000, 1_000_000, 1_048_576] {
            let shown = count.formatted(.number.locale(Locale(identifier: region)))
            #expect(TokenCount.parse(shown) == count, "\(region): \(shown)")
        }
    }

    @Test func connectionsUseRealContextWindows() {
        func draft(_ text: String) -> APIProviderDraft {
            APIProviderDraft(name: "n", baseURL: "https://example.com", modelID: "m", contextLength: text)
        }

        #expect(draft("1M").config.asLLMModel.workingContextLength == 1_000_000)
        #expect(draft("1M").hasValidContextLength && draft(" ").hasValidContextLength)
        #expect(!draft("1").hasValidContextLength && !draft("lots").hasValidContextLength)

        // "1M" used to be saved as 1.
        var old = draft("").config
        old.contextLength = 1
        #expect(old.asLLMModel.workingContextLength == LLMModel.defaultAPIContextLength)
        #expect(APIProviderDraft(editing: old).contextLength == "")
    }
}

// MARK: - Thinking and answer on this Mac

struct LocalReplyLimitsTests {
    private func limits(
        _ level: LLMGenerationOptions.Intelligence,
        limitsThinking: Bool = true,
        longestReply: Int? = nil,
        window: Int = 32_768,
        available: Int
    ) -> LocalReplyLimits {
        LocalReplyLimits(
            intelligence: level,
            limitsThinking: limitsThinking,
            longestReply: longestReply ?? level.generationPreset.maxTokens,
            contextLength: window,
            available: available
        )
    }

    /// In a new chat with a 32K window, each level thinks up to its own limit and always
    /// has 8K for the answer. Low doesn't think.
    @Test func eachLevelThinksForItsOwnLimit() {
        #expect(limits(.low, available: 28_220) == LocalReplyLimits(thinking: nil, answer: 8_192))
        #expect(limits(.medium, available: 28_220) == LocalReplyLimits(thinking: 4_096, answer: 8_192))
        #expect(limits(.high, available: 28_220) == LocalReplyLimits(thinking: 6_144, answer: 8_192))
        #expect(limits(.max, available: 28_220) == LocalReplyLimits(thinking: 8_192, answer: 8_192))
    }

    /// A 64K window follows the same limits as 32K.
    @Test func a64KWindowKeepsThe32KLimits() {
        #expect(limits(.medium, window: 65_536, available: 60_000) == LocalReplyLimits(thinking: 4_096, answer: 8_192))
        #expect(limits(.high, window: 65_536, available: 60_000) == LocalReplyLimits(thinking: 6_144, answer: 8_192))
        #expect(limits(.max, window: 65_536, available: 60_000) == LocalReplyLimits(thinking: 8_192, answer: 8_192))
        #expect(limits(.medium, limitsThinking: false, window: 65_536, available: 60_000) == LocalReplyLimits(thinking: nil, answer: 12_288))
    }

    /// A 128K window doubles the answer from Medium up, and lets High and Max think longer.
    /// Low stays at 8K. Its quarter for the reply is 32K, so even a long chat keeps all of it.
    @Test func a128KWindowAllowsLongerReplies() {
        for window in [131_072, 128_000] {
            #expect(limits(.low, window: window, available: 120_000) == LocalReplyLimits(thinking: nil, answer: 8_192))
            #expect(limits(.medium, window: window, available: 120_000) == LocalReplyLimits(thinking: 4_096, answer: 16_384))
            #expect(limits(.high, window: window, available: 120_000) == LocalReplyLimits(thinking: 8_192, answer: 16_384))
            #expect(limits(.max, window: window, available: 120_000) == LocalReplyLimits(thinking: 12_288, answer: 16_384))
        }

        #expect(limits(.max, window: 131_072, available: 32_768) == LocalReplyLimits(thinking: 12_288, answer: 16_384))
        #expect(limits(.low, limitsThinking: false, window: 131_072, available: 120_000) == LocalReplyLimits(thinking: nil, answer: 8_192))
        #expect(limits(.medium, limitsThinking: false, window: 131_072, available: 120_000) == LocalReplyLimits(thinking: nil, answer: 20_480))
        #expect(limits(.max, limitsThinking: false, window: 131_072, available: 120_000) == LocalReplyLimits(thinking: nil, answer: 28_672))
    }

    /// When a long chat leaves only the quarter kept for the reply, the thinking gives way
    /// first, and never takes more than half.
    @Test func aLongChatShortensTheThinkingFirst() {
        #expect(limits(.max, available: 8_192) == LocalReplyLimits(thinking: 4_096, answer: 4_096))
        #expect(limits(.max, available: 12_000) == LocalReplyLimits(thinking: 6_000, answer: 6_000))
        #expect(limits(.max, available: 20_000) == LocalReplyLimits(thinking: 8_192, answer: 8_192))
        #expect(limits(.max, available: 14_000) == LocalReplyLimits(thinking: 7_000, answer: 7_000))
        #expect(limits(.medium, available: 10_000) == LocalReplyLimits(thinking: 4_096, answer: 5_904))
    }

    /// A shorter maximum reply length chosen in Settings, or by the app for a quick request,
    /// still leaves room for an answer.
    @Test func aShorterMaximumStillLeavesAnAnswer() {
        #expect(limits(.max, longestReply: 4_096, available: 28_220) == LocalReplyLimits(thinking: 2_048, answer: 2_048))
        #expect(limits(.low, longestReply: 2_048, available: 28_220) == LocalReplyLimits(thinking: nil, answer: 2_048))
    }

    /// Without a separate thinking limit (llama.cpp, or a prompt that doesn't open thinking),
    /// any thinking shares the level's limit with the answer.
    @Test func withoutAThinkingLimitThinkingSharesTheReply() {
        #expect(limits(.low, limitsThinking: false, available: 100_000) == LocalReplyLimits(thinking: nil, answer: 8_192))
        #expect(limits(.medium, limitsThinking: false, available: 100_000) == LocalReplyLimits(thinking: nil, answer: 12_288))
        #expect(limits(.max, limitsThinking: false, available: 100_000) == LocalReplyLimits(thinking: nil, answer: 16_384))
        #expect(limits(.max, limitsThinking: false, available: 4_096) == LocalReplyLimits(thinking: nil, answer: 4_096))
    }

    @Test func alwaysFitsTheRoomLeft() {
        for level in LLMGenerationOptions.Intelligence.allCases {
            for limitsThinking in [true, false] {
                for window in [32_768, 65_536, 131_072] {
                    let longestAnswer = LocalReplyLimits.longestAnswer(for: level, contextLength: window)

                    for available in [1, 2, 100, 2_048, 8_192, 12_000, 24_576, 28_220, 60_000, 100_000] {
                        let result = limits(level, limitsThinking: limitsThinking, window: window, available: available)
                        let thinking = result.thinking ?? 0

                        #expect(result.answer >= 1)
                        #expect(thinking + result.answer <= max(available, 1))
                        #expect(thinking <= max(available, 1) / 2 || thinking + longestAnswer <= available)
                    }
                }
            }
        }
    }
}

// MARK: - Project space

struct ProjectSpaceTests {
    private func tokens(limit: Int = 32_768, window: Int, reply: Int, chat: Int) -> Int {
        ProjectContextBuilder.systemMessageCharacterBudget(
            projectTokenLimit: limit,
            inputTokenBudget: ConversationHistory.inputBudget(contextLength: window, maxResponseTokens: reply),
            chatMessages: [LLMMessage(role: .user, content: String(repeating: "x", count: chat * 4))]
        ) / 4
    }

    @Test func longChatsAndRepliesDoNotShrinkTheProject() {
        // Used to be about 300 tokens, even with lots of room left.
        for chat in [0, 20_000, 50_000, 500_000] {
            #expect(tokens(window: 1_000_000, reply: 128_000, chat: chat) == 32_768)
        }
        #expect(tokens(window: 200_000, reply: 32_768, chat: 0) == 32_768)
    }

    @Test func shrinksWhenTheModelIsRunningOutOfRoom() {
        #expect((1..<32_768).contains(tokens(window: 128_000, reply: 128_000, chat: 80_000)))
        #expect(tokens(window: 128_000, reply: 128_000, chat: 120_000) == 300)
        #expect(tokens(window: 8_192, reply: 8_192, chat: 0) < 5_120)
    }

    @Test func followsTheSetting() {
        #expect(tokens(limit: 4_096, window: 200_000, reply: 8_192, chat: 0) == 4_096)
        #expect(tokens(limit: 65_536, window: 200_000, reply: 8_192, chat: 0) == 65_536)
    }
}

// MARK: - Reply limits

struct ReplyLimitTests {
    private func suggest(_ message: String, _ status: Int = 400, current: Int = 128_000) -> ReplyLimit.Suggestion? {
        ReplyLimit.suggested(forError: message, statusCode: status, current: current)
    }

    @Test(arguments: [
        ("max_tokens is too large: 128000. This model supports at most 16384 completion tokens, whereas you provided 128000.", 16_384),
        ("max_tokens: 128000 > 64000, which is the maximum allowed number of output tokens for claude-haiku-4-5-20251001", 64_000),
        ("Invalid max_tokens value, the valid range of max_tokens is [1, 8,192]", 8_192),
        ("`max_tokens` must be less than or equal to `32768`, the maximum value for `max_tokens` is less than the `context_window` for this model", 32_768),
        ("max_output_tokens: the supported range is from 1 (inclusive) to 65537 (exclusive)", 65_536),
        ("max_tokens is too large for model-99999-2024-08-06. It supports at most 16384.", 16_384)
    ])
    func findsTheModelsLimit(message: String, expected: Int) {
        #expect(suggest(message) == .init(tokens: expected, isModelLimit: true))
    }

    @Test func leavesRoomForTheChat() {
        func expectFits(_ message: String, current: Int, input: Int, window: Int) {
            let suggestion = suggest(message, current: current)
            #expect(suggestion?.isModelLimit == false, "It depends on the length of the chat")
            #expect((suggestion?.tokens ?? .max) + input <= window)
            #expect((suggestion?.tokens ?? 0) > (window - input) / 2, "Shorter than it needs to be")
        }

        expectFits("input length and `max_tokens` exceed context limit: 190000 + 32000 > 200000, decrease input length or `max_tokens` and try again",
                   current: 32_000, input: 190_000, window: 200_000)
        expectFits("'max_tokens' is too large: 32000. This model's maximum context length is 32768 tokens and your request has 5000 input tokens (32000 > 32768 - 5000).",
                   current: 32_000, input: 5_000, window: 32_768)
        expectFits("This model's maximum context length is 32768 tokens. However, you requested 40000 tokens (8000 in the messages, 32000 in the completion).",
                   current: 32_000, input: 8_000, window: 32_768)
        expectFits("This endpoint's maximum context length is 32768 tokens. However, you requested about 40000 tokens (8000 of text input, 32000 in the output).",
                   current: 32_000, input: 8_000, window: 32_768)
        expectFits("This model's maximum context length is 32768 tokens. However, you requested 32000 output tokens and your prompt contains at least 800 input tokens, for a total of at least 32800 tokens.",
                   current: 32_000, input: 800, window: 32_768)
    }

    @Test func worksWithinCreditAndRateLimits() {
        #expect(suggest("This request requires more credits, or fewer max_tokens. You requested up to 128000 tokens, but can only afford 4000.", 402) == .init(tokens: 4_000))
        #expect(suggest("Request too large for model `x` on tokens per minute (TPM): Limit 30,000, Requested 40,000.", 413, current: 32_000) == .init(tokens: 21_872))
        #expect(suggest("Request too large for gpt-4o on tokens per min (TPM): Limit 30000, Requested 45000.", 429, current: 32_000) == .init(tokens: 16_872))
    }

    @Test func leavesOtherErrorsAlone() {
        // Waiting is what helps here.
        #expect(suggest("Rate limit reached on tokens per min (TPM): Limit 30000, Used 25000, Requested 10000. Try again in 10s.", 429) == nil)
        // Too little to be useful, so the user needs to see this.
        #expect(suggest("You requested up to 128000 tokens, but can only afford 300.", 402) == nil)
        #expect(suggest("Insufficient credits", 402) == nil)
        #expect(suggest("prompt is too long: 250000 tokens > 200000 maximum") == nil)
        #expect(suggest("Unsupported parameter: 'max_tokens' is not supported with this model. Use 'max_completion_tokens' instead.") == nil)
        #expect(suggest("`max_tokens` must be greater than `thinking.budget_tokens`, the maximum") == nil)
        #expect(suggest("temperature must be less than or equal to 1") == nil)
        #expect(suggest("max_tokens is too large", 401) == nil)
    }

    @Test func alwaysGetsShorterThenStops() {
        var current = 128_000
        var steps = 0

        while let next = suggest("max_tokens is too large", current: current) {
            #expect(next.tokens < current)
            current = next.tokens
            steps += 1
            #expect(steps < 20)
        }

        #expect(current >= 1_024)
    }
}

// MARK: - Thinking

struct ReasoningEffortTests {
    @Test func neverGoesAboveTheChosenLevelIfItCanHelpIt() {
        #expect(ReasoningEffort.max.closest(in: [.low, .medium, .high]) == .high)
        #expect(ReasoningEffort.medium.closest(in: [.low, .high, .max]) == .low)
        #expect(ReasoningEffort.low.closest(in: [.high, .max]) == .high)
        #expect(ReasoningEffort.max.closest(in: []) == nil)
        #expect(LLMGenerationOptions.Intelligence.allCases.map(\.effort) == [.low, .medium, .high, .max])
    }

    @Test func readsLevelsFromErrors() {
        #expect(ReasoningEffort.levels(in: "Supported values are: 'low', 'medium', and 'xhigh'.") == [.low, .medium, .xhigh])
        #expect(ReasoningEffort.levels(in: "The maximum is higher, below the lowest") == [])
    }
}

struct APIModelInfoTests {
    private func config(_ format: APIProviderFormat, _ url: String, _ model: String) -> APIProviderConfig {
        APIProviderConfig(name: "", baseURL: url, format: format, modelID: model)
    }

    @Test func readsClaudeModels() throws {
        let config = config(.anthropicCompatible, "https://api.anthropic.com/v1", "claude-opus-5-5")
        let info = try #require(APIModelInfo.parse(Data("""
        {"id":"claude-opus-5-5","max_input_tokens":1000000,"max_tokens":128000,"capabilities":{
          "thinking":{"supported":true,"types":{"enabled":{"supported":false},"adaptive":{"supported":true}}},
          "effort":{"supported":true,"low":{"supported":true},"high":{"supported":true},"xhigh":{"supported":false},"max":{"supported":true}}}}
        """.utf8), for: config))

        #expect(info == APIModelInfo(contextLength: 1_000_000, maximumReply: 128_000, efforts: [.low, .high, .max], supportsAdaptiveThinking: true))

        let request = try #require(APIModelInfo.request(for: config, apiKey: "KEY"))
        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/models/claude-opus-5-5")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "KEY")

        // An older server that doesn't list what each model can do.
        #expect(APIModelInfo.parse(Data(#"{"id":"m"}"#.utf8), for: config) == APIModelInfo())
    }

    /// Based on real replies from OpenRouter.
    @Test func readsOpenRouterModels() throws {
        let config = config(.openAICompatible, "https://openrouter.ai/api/v1", "openai/gpt-4o:free")

        func parse(_ json: String) -> APIModelInfo? {
            APIModelInfo.parse(Data("{\"data\":\(json)}".utf8), for: config)
        }

        #expect(parse(#"{"context_length":128000,"top_provider":{"context_length":128000,"max_completion_tokens":16384}}"#)
            == APIModelInfo(contextLength: 128_000, maximumReply: 16_384, efforts: []))
        #expect(parse(#"{"context_length":1050000,"top_provider":{"context_length":400000,"max_completion_tokens":null},"reasoning":{"mandatory":true,"supported_efforts":["max","high","low","none"]}}"#)
            == APIModelInfo(contextLength: 400_000, efforts: [.low, .high, .max].reversed()))
        #expect(parse(#"{"context_length":null,"top_provider":{},"reasoning":{"supported_efforts":null}}"#)
            == APIModelInfo(efforts: nil))

        let request = try #require(APIModelInfo.request(for: config, apiKey: "KEY"))
        #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/model/openai/gpt-4o:free")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer KEY")
    }

    @Test func onlyAsksProvidersThatSay() {
        #expect(APIModelInfo.request(for: config(.openAICompatible, "https://api.openai.com/v1", "m"), apiKey: "k") == nil)
        #expect(APIModelInfo.parse(Data("<html>".utf8), for: config(.anthropicCompatible, "https://a.b", "m")) == nil)
    }
}

struct RequestRecoveryTests {
    private func request(
        _ format: APIProviderFormat = .openAICompatible,
        url: String = "https://example.com/v1",
        level: LLMGenerationOptions.Intelligence = .max,
        messages: [LLMMessage] = [LLMMessage(role: .user, content: "Hi")],
        contextLength: Int? = nil
    ) -> RemoteChatRequest {
        var options = LLMGenerationOptions()
        options.applyIntelligencePreset(level)

        return RemoteChatRequest(
            config: APIProviderConfig(name: "", baseURL: url, format: format, modelID: "m", contextLength: contextLength),
            apiKey: "", messages: messages, options: options, toolAccess: .full
        )
    }

    /// `#expect` can't call a method that changes its value.
    private func recover(_ recovery: inout RequestRecovery, _ message: String?, _ status: Int = 400) -> Bool {
        recovery.recover(from: message, statusCode: status)
    }

    @Test func putsThinkingWhereEachProviderExpectsIt() {
        func payload(_ request: RemoteChatRequest, _ info: APIModelInfo? = nil) -> [String: Any] {
            RequestRecovery(request, info: info, limits: ServerLimits()).request.payload(adjustments: [])
        }

        #expect(payload(request())["reasoning_effort"] as? String == "max")

        let openRouter = payload(request(url: "https://openrouter.ai/api/v1", level: .high))
        #expect((openRouter["reasoning"] as? [String: String]) == ["effort": "high"])
        #expect(openRouter["reasoning_effort"] == nil)

        // Thinking is only turned on if Anthropic's server says the model supports it.
        let unknown = payload(request(.anthropicCompatible))
        #expect((unknown["output_config"] as? [String: String]) == ["effort": "max"])
        #expect(unknown["thinking"] == nil && unknown["temperature"] != nil)

        let claude = payload(request(.anthropicCompatible), APIModelInfo(efforts: [.low, .high], supportsAdaptiveThinking: true))
        #expect((claude["output_config"] as? [String: String]) == ["effort": "high"])
        #expect((claude["thinking"] as? [String: String]) == ["type": "adaptive", "display": "summarized"])
        #expect(claude["temperature"] == nil)

        // For models that don't think.
        #expect(payload(request(), APIModelInfo(efforts: []))["reasoning_effort"] == nil)
    }

    @Test func respectsEveryKnownLimit() {
        func reply(_ info: APIModelInfo?, _ limits: ServerLimits = ServerLimits(), window: Int? = nil) -> Int {
            RequestRecovery(request(contextLength: window), info: info, limits: limits).request.replyTokens
        }

        #expect(reply(APIModelInfo(contextLength: 1_000_000, maximumReply: 64_000)) == 64_000)
        #expect(reply(APIModelInfo(contextLength: 1_000_000, maximumReply: 64_000), ServerLimits(maximumReply: 8_000)) == 8_000)
        #expect(reply(nil, window: 1_000_000) == 128_000)
        #expect(reply(nil) < 128_000)
        #expect(reply(nil, window: 32_768) < 32_768)
        #expect(reply(nil, window: 1) == reply(nil), "Too small to be real")
    }

    @Test func choosesAThinkingLevelTheErrorLists() {
        var recovery = RequestRecovery(request(), info: nil, limits: ServerLimits())
        let result1 = recover(&recovery, "Unsupported value: 'max'. Supported values are: 'low' and 'high'. reasoning_effort", 400)
        #expect(result1)
        #expect(recovery.request.effort == .high)

        // Other levels use what was learned too.
        #expect(RequestRecovery(request(level: .low), info: nil, limits: recovery.limits).request.effort == .low)
        #expect(RequestRecovery(request(level: .medium), info: nil, limits: recovery.limits).request.effort == .low)

        // It's still rejected, so stop setting it.
        let result2 = recover(&recovery, "reasoning_effort is not supported", 400)
        #expect(result2)
        #expect(recovery.request.effort == nil && recovery.limits.efforts == [])
    }

    @Test(arguments: [
        "Unrecognized request argument supplied: reasoning_effort",
        "\"llama3.2\" does not support thinking",
        "reasoning_effort: Extra inputs are not permitted"
    ])
    func stopsSettingThinkingIfItIsNotSupported(message: String) {
        var recovery = RequestRecovery(request(), info: nil, limits: ServerLimits())
        let result3 = recover(&recovery, message, 400)
        #expect(result3)
        #expect(recovery.request.effort == nil)
        #expect(recovery.limits.efforts == [])
        #expect(recovery.limits.adjustments.isEmpty, "Nothing else should change, especially tools")
    }

    @Test func turnsOffOnlyTheThinkingSettingThatFailed() {
        var recovery = RequestRecovery(
            request(.anthropicCompatible), info: APIModelInfo(supportsAdaptiveThinking: true), limits: ServerLimits()
        )
        let result4 = recover(&recovery, "adaptive thinking is not supported on this model", 400)
        #expect(result4)
        #expect(!recovery.request.usesAdaptiveThinking && recovery.request.effort == .max)
        #expect(!recovery.limits.allowsAdaptiveThinking)
    }

    @Test(arguments: [nil, "", "Bad Request", "Provider returned error.", "invalid_request_error"] as [String?])
    func triesWithoutThinkingIfThereIsNoExplanation(explanation: String?) {
        var recovery = RequestRecovery(request(), info: nil, limits: ServerLimits())
        let didRecover = recover(&recovery, explanation, 422)
        #expect(didRecover)
        #expect(recovery.request.effort == nil)
        #expect(recovery.limits == ServerLimits(), "A one-off error must not turn off thinking for good")

        let didRecoverAgain = recover(&recovery, explanation, 422)
        #expect(!didRecoverAgain)
    }

    /// Trying again could succeed, and the user would never see what went wrong.
    @Test(arguments: [
        "The server broke", "The model `gpt-9` does not exist", "prompt is too long: 250000 tokens > 200000 maximum",
        "Your account is not active", "Invalid request: messages must not be empty"
    ])
    func doesNotHideClearErrors(explanation: String) {
        var recovery = RequestRecovery(request(), info: nil, limits: ServerLimits())
        let didRecover = recover(&recovery, explanation)
        #expect(!didRecover)
        #expect(recovery.request.effort == .max)
    }

    @Test func alwaysGivesUpEventually() {
        for status in [400, 401, 402, 404, 413, 422, 429, 500] {
            for message in [
                "max_tokens is too large", "reasoning_effort 'low' 'high' not supported", "thinking is not supported",
                "signature reasoning_content must be passed", "temperature top_p stream_options max_completion_tokens tool image not supported",
                "max_tokens exceeds context length: 5 + 5 > 4", "can only afford 2000"
            ] {
                var recovery = RequestRecovery(
                    request(.openAICompatible), info: APIModelInfo(supportsAdaptiveThinking: true), limits: ServerLimits()
                )
                var attempts = 0
                while recovery.recover(from: message, statusCode: status), attempts < 50 {
                    attempts += 1
                }
                #expect(attempts < 20, "\(status): \(message)")
            }
        }
    }

    @Test func accountProblemsAreNotHidden() {
        for (status, message) in [(401, "Invalid key for reasoning_effort"), (429, "Slow down: reasoning_effort"), (403, "thinking not allowed")] {
            var recovery = RequestRecovery(request(), info: nil, limits: ServerLimits())
            let result7 = recover(&recovery, message, status)
            #expect(!result7)
            #expect(recovery.limits == ServerLimits())
        }
    }

    @Test func sendsDeepSeekAllOfItsThinking() {
        let messages = [
            LLMMessage(role: .user, content: "Hi"),
            LLMMessage(role: .assistant, content: "Hello", reasoning: "A greeting."),
            LLMMessage(role: .user, content: "Bye")
        ]
        var recovery = RequestRecovery(request(messages: messages), info: nil, limits: ServerLimits())
        #expect(!ScriptedProvider.json(recovery.request.payload(adjustments: [])).contains("A greeting."))
        let result8 = recover(&recovery, "The `reasoning_content` in the thinking mode must be passed back to the API.", 400)
        #expect(result8)
        #expect(recovery.request.effort == .max, "Thinking should stay on")

        let sent = recovery.request.payload(adjustments: recovery.limits.adjustments)["messages"] as? [[String: Any]]
        #expect(sent?[1]["reasoning_content"] as? String == "A greeting.")
    }
}

// MARK: - Sending thinking back

struct ProviderReplyTests {
    private let call = ToolCallRequest(id: "c", name: "read_file", argumentsJSON: #"{"path":"a"}"#)

    private func reply(_ id: String, _ content: ProviderReply?) -> [LLMMessage] {
        var message = LLMMessage(role: .assistant, content: "plain \(id)", toolCalls: [call])
        message.providerReply = content
        return [message, LLMMessage(role: .tool, content: "result", toolCallID: "c")]
    }

    private func claude(_ id: String) -> ProviderReply? {
        ProviderReply.encode([["type": "thinking", "thinking": id, "signature": "s"]]).map(ProviderReply.anthropicBlocks)
    }

    private func sent(_ messages: [LLMMessage], returnsThinking: Bool = true) -> String {
        var request = RemoteChatRequest(
            config: APIProviderConfig(name: "", baseURL: "https://example.com", format: .anthropicCompatible, modelID: "m"),
            apiKey: "", messages: messages, options: LLMGenerationOptions(), toolAccess: .full
        )
        request.returnsThinking = returnsThinking
        return ScriptedProvider.json(request.payload(adjustments: [])["messages"] ?? "")
    }

    @Test func sendsAllOfThisTurnsThinkingOrNone() {
        let user = LLMMessage(role: .user, content: "Go")

        let all = sent([user] + reply("1", claude("one")) + reply("2", claude("two")))
        #expect(all.contains("\"one\"") && all.contains("\"two\"") && !all.contains("plain"))

        // Leaving out thinking from between two replies isn't allowed.
        let gap = sent([user] + reply("1", claude("one")) + reply("2", nil) + reply("3", claude("three")))
        #expect(!gap.contains("thinking") && gap.contains("plain 1") && gap.contains("plain 3"))

        let earlierTurn = sent([user] + reply("1", nil) + [user] + reply("2", claude("two")))
        #expect(earlierTurn.contains("plain 1") && earlierTurn.contains("\"two\""))

        #expect(!sent([user] + reply("1", claude("one")), returnsThinking: false).contains("thinking"))
    }

    @Test func shorteningTheHistoryLeavesOutThinking() {
        let messages = [LLMMessage(role: .user, content: "Go")] + reply("1", claude("one")) + reply("2", claude("two"))
        #expect(ConversationHistory.fitted(messages, tokenBudget: 100_000) == messages)

        let shortened = ConversationHistory.fitted(messages, tokenBudget: 1)
        #expect(shortened.allSatisfy { $0.providerReply == nil })
    }

    @Test func thinkingCountsTowardTheContext() {
        let thinking = String(repeating: "x", count: 40_000)
        let message = reply("1", claude(thinking))[0]
        #expect(ConversationHistory.estimatedTokens(in: message) >= 10_000)
    }

    @Test func rejoinsStreamedThinkingInOrder() throws {
        var fields = OpenAIReplyFields()
        func add(_ detail: [String: Any]) { fields.add(["reasoning_details": [detail]]) }

        add(["type": "reasoning.text", "index": 0, "text": "Let me "])
        add(["type": "reasoning.text", "index": 0, "text": "think."])
        add(["type": "reasoning.text", "index": 0, "text": "", "signature": "S1"])
        add(["type": "reasoning.text", "index": 0, "text": "Next", "signature": "S2"])
        add(["type": "reasoning.encrypted", "index": 1, "data": "AAA"])
        add(["type": "reasoning.encrypted", "index": 1, "data": "BBB"])
        add(["type": "reasoning.summary", "index": 2, "summary": "In "])
        add(["type": "reasoning.summary", "index": 2, "summary": "short"])

        let details = try #require(fields.reply(callIDs: [:])?.openAIMessageFields["reasoning_details"] as? [[String: Any]])
        #expect(details.map { ($0["text"] ?? $0["data"] ?? $0["summary"]) as? String }
            == ["Let me think.", "Next", "AAA", "BBB", "In short"])
        #expect(details.compactMap { $0["signature"] as? String } == ["S1", "S2"])
    }

    @Test func sendsBackGeminiSignaturesAndOtherThinking() throws {
        var fields = OpenAIReplyFields()
        #expect(fields.reply(callIDs: [0: "c"]) == nil)
        fields.add(["reasoning_content": "Hm"])
        fields.add(["reasoning_content": "m."])
        fields.add(extraContent: ["google": ["thought_signature": "SIG"]], toCallAt: 0)

        let messages = [LLMMessage(role: .user, content: "Go")] + reply("1", fields.reply(callIDs: [0: "c"]))
        var request = RemoteChatRequest(
            config: APIProviderConfig(name: "", baseURL: "https://example.com", format: .openAICompatible, modelID: "m"),
            apiKey: "", messages: messages, options: LLMGenerationOptions(), toolAccess: .full
        )

        func assistant() throws -> [String: Any] {
            let sent = try #require(request.payload(adjustments: [])["messages"] as? [[String: Any]])
            return try #require(sent.first { $0["role"] as? String == "assistant" })
        }

        let message = try assistant()
        #expect(message["content"] as? String == "plain 1")
        #expect(message["reasoning_content"] as? String == "Hmm.")
        let call = try #require((message["tool_calls"] as? [[String: Any]])?.first)
        #expect(call["extra_content"] as? [String: [String: String]] == ["google": ["thought_signature": "SIG"]])

        request.returnsThinking = false
        let withoutThinking = try assistant()
        #expect(!ScriptedProvider.json(withoutThinking).contains("SIG"))
    }
}

// MARK: - Models on this Mac

struct LocalModelSizeTests {
    private static let gigabyte: UInt64 = 1_073_741_824

    private func window(
        _ provider: LLMModel.Provider, _ memory: ModelMemory?, supports: Int = 131_072, macGB: UInt64 = 16
    ) -> Int {
        var model = LLMModel(id: "x", displayName: "x", provider: provider, repository: "x", contextLength: supports)
        model.memory = memory
        return model.workingContextLength(physicalMemory: macGB * Self.gigabyte)
    }

    @Test func fitsTheMac() throws {
        let qwen7B = try #require(ModelMemory(
            modelBytes: 4_300_000_000, bytesPerToken: ModelMemory.bytesPerToken(layers: 28, keyValueHeads: 4, headSize: 128)
        ))
        let qwen14B = try #require(ModelMemory(
            modelBytes: 8_300_000_000, bytesPerToken: ModelMemory.bytesPerToken(layers: 48, keyValueHeads: 8, headSize: 128)
        ))
        #expect(qwen7B.bytesPerToken == 57_344 && qwen14B.bytesPerToken == 196_608)

        #expect(window(.mlx, qwen7B) == 32_768)
        #expect(window(.mlx, qwen14B) == 8_192)
        #expect(window(.mlx, qwen14B, macGB: 64) == 32_768)
        #expect(window(.llamaCpp, qwen7B) == 16_384)
        #expect(window(.llamaCpp, qwen14B, macGB: 8) == 4_096)
        #expect(window(.llamaCpp, qwen7B, supports: 2_048) == 2_048)
        #expect(window(.llamaCpp, nil) == 8_192, "Unknown models keep the old size")
    }

    @Test func neverExceedsTheMemoryLimitUnlessItIsTheSmallestSize() throws {
        for gigabytes: UInt64 in [8, 16, 24, 36, 64, 128] {
            for modelGB in stride(from: 1, through: 60, by: 4) {
                for perToken in [20_000, 57_344, 196_608, 400_000] {
                    let memory = try #require(ModelMemory(modelBytes: modelGB * 1_000_000_000, bytesPerToken: perToken))
                    let tokens = window(.mlx, memory, macGB: gigabytes)
                    let used = Double(memory.modelBytes + tokens * perToken)
                    #expect(tokens == 4_096 || used <= Double(gigabytes * Self.gigabyte) * 2 / 3)
                }
            }
        }
    }

    @Test func readsMLXConfigs() throws {
        func config(_ json: String) throws -> HuggingFaceModelConfig {
            try JSONDecoder().decode(HuggingFaceModelConfig.self, from: Data(json.utf8))
        }

        let qwen = try config(#"{"num_hidden_layers":28,"num_attention_heads":28,"num_key_value_heads":4,"hidden_size":3584,"max_position_embeddings":32768}"#)
        #expect(qwen.bytesPerToken == 57_344 && qwen.contextLength == 32_768)
        #expect(try config(#"{"num_hidden_layers":2,"num_attention_heads":0,"hidden_size":8}"#).bytesPerToken == nil)
        #expect(try config("{}").bytesPerToken == nil)
        #expect(ModelMemory.bytesPerToken(layers: .max, keyValueHeads: .max, headSize: .max) == nil)
    }

    // MARK: GGUF

    private static func integer<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private static func text(_ value: String) -> Data {
        integer(UInt64(value.utf8.count)) + Data(value.utf8)
    }

    private static func entry(_ key: String, _ type: UInt32, _ value: Data) -> Data {
        text(key) + integer(type) + value
    }

    /// Laid out like real files, with lists of tags before the details that are needed.
    private static func gguf(headCounts: Data? = nil) -> Data {
        let entries = [
            entry("general.architecture", 8, text("llama")),
            entry("general.tags", 9, integer(UInt32(8)) + integer(UInt64(2)) + text("chat") + text("facebook")),
            entry("general.flag", 7, Data([1])),
            entry("llama.block_count", 4, integer(UInt32(28))),
            entry("llama.context_length", 10, integer(UInt64(131_072))),
            entry("llama.embedding_length", 4, integer(UInt32(3_072))),
            entry("llama.attention.head_count", 4, integer(UInt32(24))),
            headCounts ?? entry("llama.attention.head_count_kv", 4, integer(UInt32(8))),
            entry("tokenizer.ggml.tokens", 9, integer(UInt32(8)) + integer(UInt64(1)) + text("a"))
        ]

        return Data("GGUF".utf8) + integer(UInt32(3)) + integer(UInt64(0)) + integer(UInt64(entries.count))
            + entries.reduce(Data(), +)
    }

    @Test func readsGGUFFiles() throws {
        // Llama 3.2 3B.
        let header = try #require(GGUFHeader(data: Self.gguf()))
        #expect(header.contextLength == 131_072)
        #expect(header.bytesPerToken == 28 * 8 * 128 * 4)

        // The largest is used if layers differ.
        let mixed = Self.entry(
            "llama.attention.head_count_kv", 9,
            Self.integer(UInt32(5)) + Self.integer(UInt64(3)) + [2, 8, 4].reduce(Data()) { $0 + Self.integer(Int32($1)) }
        )
        #expect(GGUFHeader(data: Self.gguf(headCounts: mixed))?.bytesPerToken == 28 * 8 * 128 * 4)

        let project = try TemporaryProject([:])
        try Self.gguf().write(to: project.url("model.gguf"))
        #expect(GGUFHeader(fileAt: project.url("model.gguf")) == header)
        #expect(GGUFHeader(fileAt: project.url("missing.gguf")) == nil)
        // A slice's first index isn't 0.
        #expect(GGUFHeader(data: (Data([9, 9]) + Self.gguf()).dropFirst(2)) == header)
    }

    @Test func survivesDamagedGGUFFiles() {
        let file = Self.gguf()

        for length in 0..<file.count {
            _ = GGUFHeader(data: file.prefix(length))
        }

        var random = SystemRandomNumberGenerator()

        for _ in 0..<3_000 {
            var damaged = file
            for _ in 0..<Int.random(in: 1...6, using: &random) {
                damaged[Int.random(in: 4..<file.count, using: &random)] = [0, 1, 0x7F, 0x80, 0xFF].randomElement(using: &random)!
            }
            _ = GGUFHeader(data: damaged)
        }

        // Claims to be far longer than the file.
        let huge = Data("GGUF".utf8) + Self.integer(UInt32(3)) + Self.integer(UInt64(0)) + Self.integer(UInt64(1))
        #expect(GGUFHeader(data: huge + Self.integer(UInt64.max)) == nil)
        #expect(GGUFHeader(data: huge + Self.entry("a", 9, Self.integer(UInt32(10)) + Self.integer(UInt64(Int64.max)))) == nil)
        #expect(GGUFHeader(data: Data("nope".utf8)) == nil)
    }
}

// MARK: - Saved settings

@MainActor
struct LocalContextSizeTests {
    private static let mac16GB: UInt64 = 17_179_869_184

    private let qwen7B = ModelMemory(
        modelBytes: 4_300_000_000, bytesPerToken: ModelMemory.bytesPerToken(layers: 28, keyValueHeads: 4, headSize: 128)
    )
    private let qwen14B = ModelMemory(
        modelBytes: 8_300_000_000, bytesPerToken: ModelMemory.bytesPerToken(layers: 48, keyValueHeads: 8, headSize: 128)
    )

    private func model(
        _ name: String, _ provider: LLMModel.Provider = .mlx, memory: ModelMemory?, supports: Int = 131_072
    ) -> LLMModel {
        var model = LLMModel(id: name, displayName: name, provider: provider, repository: name, contextLength: supports, isDownloaded: true)
        model.memory = memory
        return model
    }

    @Test func aChosenSizeReplacesAuto() {
        let big = model("Big", memory: qwen14B)
        let auto = big.workingContextLength(physicalMemory: Self.mac16GB)

        #expect(auto <= 32_768)
        #expect(big.workingContextLength(physicalMemory: Self.mac16GB, chosen: 65_536) == 65_536)
        #expect(model("GGUF", .llamaCpp, memory: qwen14B).workingContextLength(physicalMemory: Self.mac16GB, chosen: 65_536) == 65_536)

        // Never more than the model supports, and API models keep their own window.
        #expect(model("Small", memory: qwen7B, supports: 40_960).workingContextLength(physicalMemory: Self.mac16GB, chosen: 131_072) == 40_960)
        #expect(model("API", .api, memory: nil, supports: 200_000).workingContextLength(physicalMemory: Self.mac16GB, chosen: 8_192) == 200_000)
    }

    @Test func knowsWhatFitsInMemory() throws {
        let big = try #require(qwen14B)

        #expect(big.fits(contextLength: 8_192, physicalMemory: Self.mac16GB))
        #expect(!big.fits(contextLength: 65_536, physicalMemory: Self.mac16GB))
        #expect(big.fits(contextLength: 65_536, physicalMemory: Self.mac16GB * 4))
    }

    @Test func theNoteWarnsAboutSizesChosenByHand() {
        let small = model("Seven", memory: qwen7B)
        let big = model("Fourteen", memory: qwen14B)

        // Auto always fits, so there's nothing to say about it.
        #expect(LocalContextSize.note(for: [small, big], chosen: nil, physicalMemory: Self.mac16GB) == nil)
        #expect(LocalContextSize.note(for: [model("API", .api, memory: nil)], chosen: nil, physicalMemory: Self.mac16GB) == nil)

        // A size that fits says nothing. One that doesn't, or is slow, says so.
        #expect(LocalContextSize.note(for: [small, big], chosen: 8_192, physicalMemory: Self.mac16GB) == nil)
        // The 14B model with 16K needs about 11.5 GB, more than a 16 GB Mac gives it.
        #expect(LocalContextSize.note(for: [small, big], chosen: 16_384, physicalMemory: Self.mac16GB)?.hasPrefix("Fourteen may not fit") == true)

        let tooBig = LocalContextSize.note(for: [small, big], chosen: 65_536, physicalMemory: Self.mac16GB) ?? ""
        #expect(tooBig.hasPrefix("Fourteen may not fit in this Mac’s memory at 64K"))
        #expect(tooBig.hasSuffix("Bigger windows take longer to read before each reply."))
    }

    @Test func projectOverviewSizesAreTheOnesOnOffer() throws {
        #expect(AppSettings.projectOverviewSizes.map(LocalContextSize.label) == ["8K", "16K", "32K", "64K"])

        // Sizes saved by older versions open as the nearest one, rounding up on a tie.
        #expect(AppSettings.projectOverviewSize(near: 4_096) == 8_192)
        #expect(AppSettings.projectOverviewSize(near: 20_480) == 16_384)
        #expect(AppSettings.projectOverviewSize(near: 24_576) == 32_768)
        #expect(AppSettings.projectOverviewSize(near: 32_768) == 32_768)
        #expect(AppSettings.projectOverviewSize(near: 61_440) == 65_536)

        let defaults = try #require(UserDefaults(suiteName: "LocalContextSizeTests.\(UUID().uuidString)"))
        defaults.set(12_288, forKey: "mayu.settings.contextTokenBudget.v1")
        #expect(AppSettings(defaults: defaults).contextTokenBudget == 16_384)
        // New installs start at 16K.
        #expect(AppSettings(defaults: try #require(UserDefaults(suiteName: "LocalContextSizeTests.\(UUID().uuidString)"))).contextTokenBudget == 16_384)
    }

    @Test func theChoiceIsSaved() throws {
        let defaults = try #require(UserDefaults(suiteName: "LocalContextSizeTests.\(UUID().uuidString)"))
        let settings = AppSettings(defaults: defaults)
        #expect(settings.localContextSize == nil)

        settings.localContextSize = 65_536
        #expect(LocalContextSize.chosen(in: defaults) == 65_536)
        #expect(AppSettings(defaults: defaults).localContextSize == 65_536)

        settings.localContextSize = nil
        #expect(LocalContextSize.chosen(in: defaults) == nil)

        // Only the sizes on offer count.
        defaults.set(12_345, forKey: LocalContextSize.key)
        #expect(LocalContextSize.chosen(in: defaults) == nil)
        #expect(LocalContextSize.choices.map(LocalContextSize.label) == ["8K", "16K", "32K", "64K", "128K"])
    }
}

@MainActor
struct ReplyLimitSettingsTests {
    private func settings(
        _ level: LLMGenerationOptions.Intelligence, _ tokens: Int, in defaults: UserDefaults
    ) throws -> AppSettings {
        var options = LLMGenerationOptions()
        options.applyIntelligencePreset(level)
        options.maxTokens = tokens
        defaults.set(try JSONEncoder().encode(options), forKey: "mayu.settings.generationOptions.v1")
        return AppSettings(defaults: defaults)
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let name = "mayu-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    @Test func updatesOldLimitsOnce() throws {
        for (level, old) in [(LLMGenerationOptions.Intelligence.low, 1_024), (.medium, 4_096), (.high, 8_192), (.max, 12_288)] {
            try withDefaults { defaults in
                let saved1 = try settings(level, old, in: defaults)
                #expect(saved1.generationOptions.maxTokens == level.generationPreset.maxTokens)
                // It was saved, so it's still there next time.
                #expect(AppSettings(defaults: defaults).generationOptions.maxTokens == level.generationPreset.maxTokens)
                // Choosing the old limit later is up to the user.
                let saved2 = try settings(level, old, in: defaults)
                #expect(saved2.generationOptions.maxTokens == old)
            }
        }
    }

    @Test func keepsLimitsTheUserChose() throws {
        try withDefaults { defaults in
            let saved3 = try settings(.max, 6_144, in: defaults)
            #expect(saved3.generationOptions.maxTokens == 6_144)
        }
        try withDefaults { defaults in
            #expect(AppSettings(defaults: defaults).generationOptions == LLMGenerationOptions())
            let saved4 = try settings(.medium, 4_096, in: defaults)
            #expect(saved4.generationOptions.maxTokens == 4_096)
        }
    }
}
