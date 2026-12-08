import Foundation
import Testing
@testable import Mayu_Echo

/// What Anthropic's documentation gives as a breakpoint, and the most one request may have.
private let breakpoint = ["type": "ephemeral"]
private let breakpointLimit = 4

private func makeRequest(
    _ format: APIProviderFormat = .anthropicCompatible,
    url: String = "https://example.com/v1",
    access: AgentToolAccess = .full,
    messages: [LLMMessage]
) -> RemoteChatRequest {
    var options = LLMGenerationOptions()
    options.applyIntelligencePreset(.max)

    return RemoteChatRequest(
        config: APIProviderConfig(name: "", baseURL: url, format: format, modelID: "m"),
        apiKey: "KEY", messages: messages, options: options, toolAccess: access
    )
}

/// A conversation as the agent builds it: a system prompt, the user's message, then a reply
/// that reads files and their contents for each step so far.
private func conversation(steps: Int, callsPerStep: Int = 2) -> [LLMMessage] {
    var messages = [
        LLMMessage(role: .system, content: "You are an agent."),
        LLMMessage(role: .system, content: "Project file tree:\na.txt"),
        LLMMessage(role: .user, content: "Read the files")
    ]

    for step in 0..<steps {
        let calls = (0..<callsPerStep).map { call in
            ToolCallRequest(id: "call-\(step)-\(call)", name: "read_file", argumentsJSON: #"{"path":"\#(step)-\#(call).txt"}"#)
        }

        messages.append(LLMMessage(role: .assistant, content: "Reading step \(step).", toolCalls: calls))
        messages += calls.map { LLMMessage(role: .tool, content: "Contents for \($0.id)", toolCallID: $0.id) }
    }

    return messages
}

private func json(_ object: Any?) -> String {
    let data = try? JSONSerialization.data(withJSONObject: object ?? NSNull(), options: [.sortedKeys, .fragmentsAllowed])
    return String(decoding: data ?? Data(), as: UTF8.self)
}

private func blocks(_ message: [String: Any]) -> [[String: Any]] {
    message["content"] as? [[String: Any]] ?? []
}

private func isMarked(_ block: [String: Any]?) -> Bool {
    block?["cache_control"] as? [String: String] == breakpoint
}

/// Where the breakpoints are in the conversation, as (message, block).
private func marks(in payload: [String: Any]) -> [[Int]] {
    let messages = payload["messages"] as? [[String: Any]] ?? []

    return messages.enumerated().flatMap { index, message in
        blocks(message).enumerated().filter { isMarked($0.element) }.map { [index, $0.offset] }
    }
}

/// The conversation without its breakpoints, which is what the provider's cache compares.
private func unmarked(_ payload: [String: Any]) -> [String] {
    (payload["messages"] as? [[String: Any]] ?? []).flatMap { message in
        blocks(message).map { block in
            var block = block
            block["cache_control"] = nil
            return "\(message["role"] ?? ""): \(json(block))"
        }
    }
}

// MARK: - Requests

struct PromptCachingRequestTests {
    @Test func marksTheToolsTheSystemPromptAndTheConversation() throws {
        let sent = makeRequest(messages: conversation(steps: 3)).payload(adjustments: [])

        // Only the last tool, which covers the ones before it.
        let tools = try #require(sent["tools"] as? [[String: Any]])
        #expect(tools.count > 1)
        #expect(tools.map(isMarked) == Array(repeating: false, count: tools.count - 1) + [true])

        // One block, with the text a string would have had.
        let system = try #require(sent["system"] as? [[String: Any]])
        #expect(system.count == 1)
        #expect(system[0]["type"] as? String == "text")
        #expect(system[0]["text"] as? String == "You are an agent.\n\nProject file tree:\na.txt")
        #expect(isMarked(system[0]))

        // The end of the conversation, and where the request before this one ended.
        let messages = try #require(sent["messages"] as? [[String: Any]])
        #expect(messages.map { $0["role"] as? String } == ["user", "assistant", "user", "assistant", "user", "assistant", "user"])
        #expect(marks(in: sent) == [[4, 1], [6, 1]])
        #expect(blocks(messages[6]).last?["type"] as? String == "tool_result")

        #expect(json(sent).components(separatedBy: "\"cache_control\"").count - 1 == breakpointLimit)
    }

    /// Each step has to start with exactly what the step before it sent, and mark where that
    /// ended. Otherwise the provider writes the conversation to its cache again every step,
    /// which costs more than not caching at all.
    @Test func eachStepReadsWhatTheStepBeforeWrote() {
        var previous: [String: Any]?

        for steps in 0...6 {
            // Enough calls in a step to pass the 20 blocks a provider looks back.
            let sent = makeRequest(messages: conversation(steps: steps, callsPerStep: 12)).payload(adjustments: [])
            let found = marks(in: sent)
            let count = json(sent).components(separatedBy: "\"cache_control\"").count - 1

            #expect(count <= breakpointLimit, "Step \(steps)")
            #expect(count == found.count + 2, "The tools, the system prompt, and the conversation")
            #expect(found.count == (steps == 0 ? 1 : 2), "Step \(steps)")

            if let previous {
                let before = unmarked(previous)
                #expect(Array(unmarked(sent).prefix(before.count)) == before, "Step \(steps) changed what was sent before")
                #expect(found.first == marks(in: previous).last, "Step \(steps) doesn't mark where step \(steps - 1) ended")
                #expect(json(sent["tools"]) == json(previous["tools"]) && json(sent["system"]) == json(previous["system"]))
            }

            previous = sent
        }
    }

    @Test func aNewMessageMarksWhereTheLastTurnEnded() {
        let messages = conversation(steps: 1) + [
            LLMMessage(role: .assistant, content: "Done."),
            LLMMessage(role: .user, content: "Thanks")
        ]

        // user, assistant, user (the results), assistant, user.
        #expect(marks(in: makeRequest(messages: messages).payload(adjustments: [])) == [[2, 1], [4, 0]])
    }

    @Test func aChatWithoutToolsOrASystemPromptOnlyMarksItsEnd() {
        let sent = makeRequest(access: .none, messages: [LLMMessage(role: .user, content: "Hi")]).payload(adjustments: [])

        #expect(sent["tools"] == nil && sent["system"] == nil)
        #expect(marks(in: sent) == [[0, 0]])
        #expect(json(sent).components(separatedBy: "\"cache_control\"").count - 1 == 1)
    }

    /// Anthropic's API rejects a breakpoint on thinking.
    @Test func neverMarksThinking() throws {
        let reply = try #require(ProviderReply.encode([
            ["type": "text", "text": "Reading."],
            ["type": "tool_use", "id": "c", "name": "read_file", "input": ["path": "a"]],
            ["type": "thinking", "thinking": "Hm.", "signature": "sig"],
            ["type": "redacted_thinking", "data": "hidden"]
        ]).map(ProviderReply.anthropicBlocks))

        var messages = [
            LLMMessage(role: .user, content: "Hi"),
            LLMMessage(role: .assistant, content: "Reading.", toolCalls: [
                ToolCallRequest(id: "c", name: "read_file", argumentsJSON: #"{"path":"a"}"#)
            ])
        ]
        messages[1].providerReply = reply

        let sent = makeRequest(messages: messages).payload(adjustments: [])
        let last = try #require((sent["messages"] as? [[String: Any]])?.last)
        #expect(blocks(last).map { $0["type"] as? String } == ["text", "tool_use", "thinking", "redacted_thinking"])
        #expect(blocks(last).map(isMarked) == [false, true, false, false])
    }

    @Test func withoutCachingTheRequestIsWhatItWasBefore() {
        let request = makeRequest(messages: conversation(steps: 3))
        let cached = request.payload(adjustments: [])
        let plain = request.payload(adjustments: [.omitPromptCaching])

        #expect(!json(plain).contains("cache_control"))
        #expect(plain["system"] as? String == "You are an agent.\n\nProject file tree:\na.txt")
        #expect(unmarked(plain) == unmarked(cached), "Only the breakpoints should differ")
        #expect((plain["tools"] as? [[String: Any]])?.count == (cached["tools"] as? [[String: Any]])?.count)
        #expect(Set(plain.keys) == Set(cached.keys))
    }

    @Test(arguments: [APIProviderFormat.openAICompatible, .openAIResponses])
    func nothingChangesForTheOtherFormats(format: APIProviderFormat) {
        let request = makeRequest(format, messages: conversation(steps: 3))
        let sent = request.payload(adjustments: [])

        #expect(!json(sent).contains("cache_control"))
        #expect(json(sent) == json(request.payload(adjustments: [.omitPromptCaching])))
        #expect(sent["system"] == nil, "Their system prompt isn't a field of its own")

        if format == .openAICompatible {
            let first = (sent["messages"] as? [[String: Any]])?.first
            #expect(first?["role"] as? String == "system")
            #expect(first?["content"] as? String == "You are an agent.")
        }
    }
}

// MARK: - Servers that don't take it

struct PromptCachingRecoveryTests {
    private func recovery(
        _ format: APIProviderFormat = .anthropicCompatible,
        url: String = "https://example.com/v1",
        info: APIModelInfo? = APIModelInfo(supportsAdaptiveThinking: true),
        limits: ServerLimits = ServerLimits()
    ) -> RequestRecovery {
        RequestRecovery(makeRequest(format, url: url, messages: conversation(steps: 2)), info: info, limits: limits)
    }

    private func sent(_ recovery: RequestRecovery) -> String {
        json(recovery.request.payload(adjustments: recovery.limits.adjustments))
    }

    @Test(arguments: [
        // How servers built with Pydantic turn down a field they don't know, as Anthropic does.
        "tools.11.cache_control: Extra inputs are not permitted",
        "messages.4.content.1.cache_control: Extra inputs are not permitted",
        "Unknown field: cache_control",
        "A maximum of 4 blocks with cache_control may be provided. Found 5.",
        // The system prompt as blocks, to servers that only take a string.
        "system: Input should be a valid string",
        "json: cannot unmarshal array into Go struct field MessagesRequest.system of type string"
    ])
    func dropsItOnceAndRemembers(message: String) {
        var recovery = recovery()
        #expect(sent(recovery).contains("cache_control"))

        let didRecover = recovery.recover(from: message, statusCode: 400)
        #expect(didRecover)
        #expect(recovery.limits == ServerLimits(adjustments: [.omitPromptCaching]), "Nothing else should change")
        #expect(recovery.request.usesAdaptiveThinking && recovery.request.effort == .max, "Thinking should stay on")
        #expect(!sent(recovery).contains("cache_control"))
        #expect(sent(recovery).contains(#""system":"You are an agent."#))

        // Only once. If it's still rejected, the error is shown.
        let didRecoverAgain = recovery.recover(from: message, statusCode: 400)
        #expect(!didRecoverAgain)

        // Later requests to this connection start without it.
        let later = self.recovery(limits: recovery.limits)
        #expect(!sent(later).contains("cache_control") && later.request.usesAdaptiveThinking)
    }

    /// An error about a breakpoint names the block it's on, and that can sound like the
    /// thinking isn't supported.
    @Test func leavesThinkingOnWhenTheErrorNamesAThinkingBlock() {
        var recovery = recovery()
        let didRecover = recovery.recover(
            from: "messages.1.content.0.thinking.cache_control: Extra inputs are not permitted", statusCode: 400
        )
        #expect(didRecover)
        #expect(recovery.limits == ServerLimits(adjustments: [.omitPromptCaching]))
        #expect(recovery.request.usesAdaptiveThinking && recovery.request.effort == .max)
    }

    @Test func onlyForErrorsAboutTheRequest() {
        for status in [401, 402, 403, 429, 503, 529] {
            var recovery = recovery()
            let didRecover = recovery.recover(from: "cache_control: Extra inputs are not permitted", statusCode: status)
            #expect(!didRecover && recovery.limits == ServerLimits(), "\(status)")
        }
    }

    /// The server may have said no to something else, so thinking is tried first and isn't
    /// remembered. Caching is: without it, every request would fail once before it worked.
    @Test(arguments: [nil, "", "Bad Request", "invalid_request_error"] as [String?])
    func triesWithoutItIfAServerDoesNotSayWhy(explanation: String?) {
        var recovery = recovery()

        let withoutThinking = recovery.recover(from: explanation, statusCode: 400)
        #expect(withoutThinking)
        #expect(recovery.request.effort == nil && !recovery.request.usesAdaptiveThinking)
        #expect(recovery.limits == ServerLimits() && sent(recovery).contains("cache_control"))

        let withoutCaching = recovery.recover(from: explanation, statusCode: 400)
        #expect(withoutCaching)
        #expect(recovery.limits == ServerLimits(adjustments: [.omitPromptCaching]))
        #expect(!sent(recovery).contains("cache_control"))

        let givesUp = recovery.recover(from: explanation, statusCode: 400)
        #expect(!givesUp)
    }

    @Test func anthropicsOwnAPIKeepsItUnlessItSaysOtherwise() {
        let url = "https://api.anthropic.com/v1"
        #expect(APIProviderConfig(name: "", baseURL: url + "/", format: .anthropicCompatible, modelID: "m").isAnthropic)
        #expect(!APIProviderConfig(name: "", baseURL: "https://example.com/api.anthropic.com", format: .anthropicCompatible, modelID: "m").isAnthropic)

        // It takes blocks, so an error like this is about something else, and has to be seen.
        var recovery = recovery(url: url, info: nil, limits: ServerLimits(efforts: []))
        let hidesAnError = recovery.recover(from: "system: text content blocks must be non-empty strings", statusCode: 400)
        let guesses = recovery.recover(from: "Bad Request", statusCode: 400)
        #expect(!hidesAnError && !guesses)
        #expect(recovery.limits == ServerLimits(efforts: []) && sent(recovery).contains("cache_control"))

        // The app still has to work if a breakpoint is ever turned down.
        let didRecover = recovery.recover(from: "messages.2.content.0.cache_control: Extra inputs are not permitted", statusCode: 400)
        #expect(didRecover && !sent(recovery).contains("cache_control"))
    }

    @Test(arguments: [APIProviderFormat.openAICompatible, .openAIResponses])
    func theOtherFormatsHaveNothingToDrop(format: APIProviderFormat) {
        var recovery = recovery(format, info: nil, limits: ServerLimits(efforts: []))

        for message in ["cache_control: Extra inputs are not permitted", "system: Input should be a valid string", "Bad Request"] {
            let didRecover = recovery.recover(from: message, statusCode: 400)
            #expect(!didRecover, "\(message)")
        }

        #expect(recovery.limits == ServerLimits(efforts: []))
    }
}

// MARK: - What was read from the cache

struct PromptCachingUsageTests {
    @Test func countsCachedInputAsPartOfThePrompt() {
        // As Anthropic's documentation shows them. `input_tokens` is only what wasn't cached.
        let start = RemoteAPIEngine.anthropicUsage([
            "input_tokens": 50, "cache_read_input_tokens": 100_000, "cache_creation_input_tokens": 248, "output_tokens": 1
        ])
        #expect(start == TokenUsage(inputTokens: 100_298, outputTokens: 1, cachedInputTokens: 100_000, cacheWriteTokens: 248))

        // The last event of a reply may only have the output.
        let end = RemoteAPIEngine.anthropicUsage(["output_tokens": 503])
        #expect(end == TokenUsage(outputTokens: 503))
        #expect(start?.merging(end ?? TokenUsage()) == TokenUsage(
            inputTokens: 100_298, outputTokens: 503, cachedInputTokens: 100_000, cacheWriteTokens: 248
        ))

        // Servers that don't cache leave these out, or send null.
        let plain = RemoteAPIEngine.anthropicUsage(
            ["input_tokens": 7, "cache_read_input_tokens": NSNull(), "output_tokens": 2] as [String: Any]
        )
        #expect(plain == TokenUsage(inputTokens: 7, outputTokens: 2))
        #expect(RemoteAPIEngine.anthropicUsage(nil) == nil)
    }

    @Test func showsWhatTheCacheDid() {
        func details(cached: Int?, written: Int?) -> String {
            GenerationStats(
                outputTokens: 10, isEstimated: false, inputTokens: 100_298, timeToFirstToken: 1, totalDuration: 2,
                cachedInputTokens: cached, cacheWriteTokens: written
            ).details
        }

        let both = details(cached: 100_000, written: 248)
        #expect(both.contains("\(100_298.formatted()) input tokens"))
        #expect(both.contains("\(100_000.formatted()) of them read from the provider's cache"))
        #expect(both.contains("248 of them written to the provider's cache"))

        // Nothing to say if the provider doesn't cache, or the prompt was too short to.
        for none in [details(cached: nil, written: nil), details(cached: 0, written: 0)] {
            #expect(none.contains("input tokens") && !none.contains("cache"))
        }
    }
}
