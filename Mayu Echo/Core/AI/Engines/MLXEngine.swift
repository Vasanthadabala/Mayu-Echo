import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXVLM

actor MLXEngine: LLMEngine {
    private var loadedModel: LLMModel?
    private var loadedContainer: ModelContainer?
    /// The load under way. Loading is async, so without this a second request for the same
    /// model (say, from a chat and the Models screen) would load another copy alongside it.
    private var pendingLoad: (modelID: String, task: Task<Void, Error>)?
    private var generationTask: Task<Void, Never>?
    private var generationID: UUID?
    private let downloader = HuggingFaceModelDownloader()
    private let tokenizerLoader = HuggingFaceTokenizerLoader()

    /// MLX keeps freed buffers for reuse, with no limit by default, so each reply would leave
    /// gigabytes of them behind. Above this, it gives them back to the system instead.
    /// (Measured on an M4: a 4B model reads prompts and writes just as fast with this limit
    /// as with none.)
    private static let bufferCacheLimit = 256 * 1024 * 1024

    init() {
        Memory.cacheLimit = Self.bufferCacheLimit
    }

    func availableModels() async throws -> [LLMModel] {
        LLMModelCatalog.allModels
            .filter { $0.provider == .mlx }
            .map { downloader.modelWithLocalStatus($0) }
    }

    func load(model: LLMModel) async throws {
        guard model.provider == .mlx else {
            throw LLMEngineError.unsupportedModel(model.displayName)
        }

        // One load at a time. A load of this model that's already under way is shared, and one
        // of another model is waited for, so two never load at once.
        while !isLoaded(model), let pendingLoad {
            if pendingLoad.modelID == model.id {
                try await pendingLoad.task.value
                return
            }

            _ = try? await pendingLoad.task.value
        }

        if isLoaded(model) {
            return
        }

        let localDirectory = try localDirectory(for: model)
        try validateModelDirectory(localDirectory)

        // Let go of the old model first, so two aren't in memory at once. (A reply that's still
        // running keeps it until that reply stops.)
        releaseModel()

        let task = Task {
            try await loadContainer(for: model, from: localDirectory)
        }

        pendingLoad = (model.id, task)
        try await task.value
    }

    /// Runs as `pendingLoad`, which it clears before finishing, so whoever waits on it sees
    /// the result.
    private func loadContainer(for model: LLMModel, from localDirectory: URL) async throws {
        defer {
            pendingLoad = nil
        }

        let container: ModelContainer

        // Text models load as language models. Models that also read images, like Inkling 2,
        // are only known to MLX's vision-language library, so those load there instead.
        do {
            container = try await LLMModelFactory.shared.loadContainer(
                from: localDirectory,
                using: tokenizerLoader
            )
        } catch ModelFactoryError.unsupportedModelType {
            container = try await VLMModelFactory.shared.loadContainer(
                from: localDirectory,
                using: tokenizerLoader
            )
        }

        var loaded = downloader.modelWithLocalStatus(model)
        loaded.localPath = localDirectory.path
        loaded.isDownloaded = true

        loadedModel = loaded
        loadedContainer = container
    }

    func isLoaded(_ model: LLMModel) -> Bool {
        loadedModel?.id == model.id && loadedContainer != nil
    }

    func unload(model: LLMModel) async {
        // Also one that's still loading, which would otherwise stay in memory once it had.
        guard isLoaded(model) || pendingLoad?.modelID == model.id else {
            return
        }

        // A running reply holds on to the model, so none of its memory would come back.
        generationTask?.cancel()
        await waitForIdle()

        // Another reply may have loaded a different model while this waited.
        if isLoaded(model) {
            releaseModel()
        }
    }

    /// Frees whichever model is loaded, stopping any reply that's using it.
    func unloadCurrentModel() async {
        guard loadedContainer != nil || pendingLoad != nil else {
            return
        }

        generationTask?.cancel()
        await waitForIdle()
        releaseModel()
    }

    /// Frees a model once nothing is using it. Never cuts a reply short.
    func unloadWhenIdle(model: LLMModel) async {
        await waitForIdle()

        if isLoaded(model) {
            releaseModel()
        }
    }

    private func releaseModel() {
        loadedModel = nil
        loadedContainer = nil
        // MLX keeps freed memory for reuse. Without this, unloading wouldn't give any back.
        Memory.clearCache()
    }

    /// Waits until no reply is running, including one that was cancelled but hasn't stopped,
    /// and no model is loading. A load can't be stopped partway.
    private func waitForIdle() async {
        while true {
            if let generationTask {
                await generationTask.value
            } else if let pendingLoad {
                _ = try? await pendingLoad.task.value
            } else {
                return
            }
        }
    }

    func streamChat(
        messages: [LLMMessage],
        model: LLMModel,
        options: LLMGenerationOptions,
        toolAccess: AgentToolAccess
    ) async -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let previous = generationTask
        previous?.cancel()

        let generationID = UUID()
        let stream = AsyncThrowingStream<LLMStreamEvent, Error>.makeStream(of: LLMStreamEvent.self)
        let task = Task {
            // A cancelled reply stops at its next token. Waiting for it keeps two replies from
            // running on the model at once.
            await previous?.value
            await runGeneration(
                messages: messages,
                model: model,
                options: options,
                toolAccess: toolAccess,
                continuation: stream.continuation
            )
            clearGenerationTask(id: generationID)
        }

        self.generationID = generationID
        generationTask = task
        stream.continuation.onTermination = { @Sendable _ in
            task.cancel()
        }

        return stream.stream
    }

    func cancel() async {
        // The task clears itself once it has stopped. Until then it stays tracked, so unloading
        // can wait for it.
        generationTask?.cancel()
    }

    private func clearGenerationTask(id: UUID) {
        guard generationID == id else {
            return
        }

        generationTask = nil
        generationID = nil
    }

    private func runGeneration(
        messages: [LLMMessage],
        model: LLMModel,
        options: LLMGenerationOptions,
        toolAccess: AgentToolAccess,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async {
        do {
            // Don't load a model for a reply that's already been replaced or stopped.
            try Task.checkCancellation()
            try await load(model: model)

            // Another model can be asked for while this one loads, and take its place before
            // this reply resumes. Once more, so the reply never uses the wrong model.
            if !isLoaded(model) {
                try Task.checkCancellation()
                try await load(model: model)
            }

            guard isLoaded(model), let loadedContainer else {
                throw LLMEngineError.modelNotLoaded
            }

            // MLX has no native tool API, so when tools are enabled we inject a textual
            // tool protocol and parse the reply for a tool call afterward.
            // The project's tools, or just drawing pictures in a chat without a project.
            let offersTools = toolAccess.allowsTools || options.canGenerateImages || options.canBrowseWeb || !options.externalTools.isEmpty
            let effectiveMessages = offersTools
                ? LocalToolProtocol.prepare(messages, access: toolAccess, images: options.canGenerateImages, web: options.canBrowseWeb, external: options.externalTools)
                : messages

            guard !effectiveMessages.isEmpty else {
                throw LLMEngineError.emptyPrompt
            }

            let template = await TemplateContext.make(
                for: options.intelligence,
                allowsThinking: options.allowsThinking,
                in: loadedContainer
            )
            // A quarter of the window is always kept for the reply. A short chat leaves more of
            // it free, which the reply can use too, up to its thinking and answer limits.
            let contextLength = model.workingContextLength
            let available = TokenBudget(
                contextLength: contextLength,
                requestedReply: options.maxTokens
            ).reply(afterInput: ConversationHistory.estimatedTokens(in: effectiveMessages))

            try await loadedContainer.perform { context in
                var writer = ReplyWriter(
                    continuation: continuation,
                    offersTools: offersTools,
                    thinkingOpenTag: template.thinkingOpenTag
                )
                let reachedLimit = try await MLXReply.write(
                    for: effectiveMessages,
                    options: options,
                    template: template,
                    contextLength: contextLength,
                    available: available,
                    into: &writer,
                    context: context
                )
                writer.finish(reachedLimit: reachedLimit)
            }
        } catch {
            continuation.finish(throwing: error)
        }

        // Give back the buffers this reply used.
        Memory.clearCache()
    }

    private func localDirectory(for model: LLMModel) throws -> URL {
        if let localPath = model.localPath, FileManager.default.fileExists(atPath: localPath) {
            return URL(fileURLWithPath: localPath, isDirectory: true)
        }

        let resolved = downloader.modelWithLocalStatus(model)
        if let localPath = resolved.localPath, FileManager.default.fileExists(atPath: localPath) {
            return URL(fileURLWithPath: localPath, isDirectory: true)
        }

        throw LLMEngineError.modelNotDownloaded(model.displayName)
    }

    private func validateModelDirectory(_ directory: URL) throws {
        let fileManager = FileManager.default
        let configURL = directory.appendingPathComponent("config.json")
        let tokenizerURL = directory.appendingPathComponent("tokenizer.json")

        guard fileManager.fileExists(atPath: configURL.path),
              fileManager.fileExists(atPath: tokenizerURL.path),
              containsSafetensors(in: directory) else {
            throw LLMEngineError.invalidModelDirectory(directory.path)
        }
    }

    private func containsSafetensors(in directory: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: nil
        ) else {
            return false
        }

        for case let url as URL in enumerator where url.pathExtension == "safetensors" {
            return true
        }

        return false
    }
}

/// What a reply tells the model's chat template, and how the prompt the template makes ends.
private nonisolated struct TemplateContext: Sendable {
    /// Extra values for the template, or nil to use its defaults.
    let values: [String: any Sendable]?
    /// The thinking tag the prompt ends with, when the template opens thinking for the model.
    let thinkingOpenTag: String?

    /// The tag that ends the thinking the prompt opened.
    var thinkingCloseTag: String? {
        thinkingOpenTag.flatMap { ReasoningText.closeTag(for: $0) }
    }

    /// Low answers straight away, without thinking, which is much faster on a Mac. From Medium
    /// up, the model thinks until it's done or reaches the level's limit (see
    /// `LocalReplyLimits`), and Max asks for its deepest thinking if the model has levels.
    /// Quick requests the app makes itself, like code suggestions, don't think either.
    ///
    /// Templates read only the values they know, so the rest are ignored. One that rejects a
    /// value (Qwen3.8 allows only low, medium and xhigh) gets its defaults instead.
    static func make(
        for intelligence: LLMGenerationOptions.Intelligence,
        allowsThinking: Bool = true,
        in container: ModelContainer
    ) async -> TemplateContext {
        let preferred: [String: any Sendable] = switch (allowsThinking, intelligence) {
        case (false, _), (true, .low): ["enable_thinking": false, "reasoning_effort": "none"]
        case (true, .max): ["enable_thinking": true, "reasoning_effort": "xhigh"]
        case (true, _): ["enable_thinking": true]
        }
        // Without the effort, for templates that don't know the one asked for. (Inkling 2
        // only stops thinking for "none", which Qwen3.8 doesn't accept.)
        var withoutEffort = preferred
        withoutEffort["reasoning_effort"] = nil

        for values in [preferred, withoutEffort, nil] {
            if let promptEnd = await promptEnd(with: values, in: container) {
                return TemplateContext(
                    values: values,
                    thinkingOpenTag: ReasoningText.openTag(endingPrompt: promptEnd).map { $0 + "\n" }
                )
            }
        }

        return TemplateContext(values: nil, thinkingOpenTag: nil)
    }

    /// The end of the prompt for a short message, or nil if the template can't make one with
    /// `values`.
    private static func promptEnd(
        with values: [String: any Sendable]?,
        in container: ModelContainer
    ) async -> String? {
        try? await container.perform { context in
            let tokens = try context.tokenizer.applyChatTemplate(
                messages: [["role": "user", "content": "Hi"]],
                tools: nil,
                additionalContext: values
            )
            return context.tokenizer.decode(tokenIds: Array(tokens.suffix(8)), skipSpecialTokens: false)
        }
    }
}

/// Writes a reply with the model: the thinking first, up to its limit, then the answer.
///
/// MLX's own chat session can't stop a reply partway and carry on with different text, so
/// this runs the model itself. Both parts share one cache, so ending the thinking doesn't
/// make the model read the chat again.
private nonisolated enum MLXReply {
    /// Given to the model when its thinking reaches the limit, before the tag that ends it.
    /// It's what Qwen gives its own models, which then answer from the thinking they've done.
    static let thinkingCutShort = "\n\nConsidering the limited time by the user, I have to give the solution based on the thinking directly now.\n"

    /// How far thinking can go past its limit to finish the line or sentence it's on, so it
    /// ends on a whole thought.
    static let roomToFinishTheLine = 64

    /// How the thinking ended.
    private enum ThinkingEnd {
        /// The model ended the whole reply while it was still thinking.
        case endedReply
        /// The tokens that lead from the thinking into the answer, which the model reads
        /// next.
        case answerFollows([Int])
    }

    /// - Parameters:
    ///   - contextLength: The model's context window.
    ///   - available: How much of the context window the reply can use.
    /// - Returns: Whether the answer was cut off at its limit.
    static func write(
        for messages: [LLMMessage],
        options: LLMGenerationOptions,
        template: TemplateContext,
        contextLength: Int,
        available: Int,
        into writer: inout ReplyWriter,
        context: ModelContext
    ) async throws -> Bool {
        let input = try await context.processor.prepare(input: UserInput(
            chat: messages.map(chatMessage(from:)),
            additionalContext: template.values
        ))
        let parameters = GenerateParameters(
            temperature: Float(options.temperature),
            topP: Float(options.topP),
            repetitionPenalty: Float(options.repetitionPenalty)
        )
        let cache = try context.model.newCache(parameters: parameters)

        // The thinking can only be ended where it's a single token, as in Qwen's models.
        let closeTag = template.thinkingCloseTag.flatMap { tag in
            context.tokenizer.convertTokenToId(tag) == nil ? nil : tag
        }
        let limits = LocalReplyLimits(
            intelligence: options.intelligence,
            limitsThinking: closeTag != nil,
            longestReply: options.maxTokens,
            contextLength: contextLength,
            available: available
        )
        var answerInput = input

        if let closeTag, let thinkingLimit = limits.thinking {
            let end = try think(
                from: input,
                cache: cache,
                limit: thinkingLimit,
                closeTag: closeTag,
                parameters: parameters,
                into: &writer,
                context: context
            )

            switch end {
            case .endedReply:
                return false
            case .answerFollows(let tokens):
                answerInput = LMInput(tokens: MLXArray(tokens))
            }
        }

        return try await answer(
            from: answerInput,
            cache: cache,
            limit: limits.answer,
            parameters: parameters,
            into: &writer,
            context: context
        )
    }

    /// Writes the thinking one token at a time, so it can stop at the limit with exactly the
    /// tokens written so far in the cache.
    private static func think(
        from input: LMInput,
        cache: [KVCache],
        limit: Int,
        closeTag: String,
        parameters: GenerateParameters,
        into writer: inout ReplyWriter,
        context: ModelContext
    ) throws -> ThinkingEnd {
        var parameters = parameters
        parameters.maxTokens = limit + roomToFinishTheLine

        // Reads the prompt, so this takes a while for a long chat.
        var iterator = try TokenIterator(
            input: input,
            model: context.model,
            cache: cache,
            parameters: parameters
        )
        // The iterator works out the next token ahead of time. Wait for that, so the cache
        // is no longer in use when the answer starts.
        defer {
            MLX.Stream.defaultStream.synchronize()
        }

        let tokenizer = context.tokenizer
        let closeTagID = tokenizer.convertTokenToId(closeTag)
        let stopTokens = stopTokenIDs(context)
        var detokenizer = NaiveStreamingDetokenizer(tokenizer: tokenizer)
        var thought = 0

        while let token = iterator.next() {
            try Task.checkCancellation()

            if stopTokens.contains(token) || token == tokenizer.unknownTokenId {
                return .endedReply
            }

            detokenizer.append(token: token)
            let text = detokenizer.next()

            if let text {
                writer.write(text)
            }

            // The model finished thinking. Its next token, not yet in the cache, would almost
            // always be the blank line before the answer, so that goes in its place.
            if token == closeTagID {
                writer.write("\n\n")
                return .answerFollows(tokenizer.encode(text: "\n\n", addSpecialTokens: false))
            }

            thought += 1

            // Past its limit, the thinking only finishes the line or sentence it's on.
            if thought >= limit, let text, ReasoningText.endsAThought(text) {
                break
            }
        }

        // The thinking reached its limit. Only the model is told why it ends.
        writer.thinkingReachedLimit()
        writer.write("\n\(closeTag)\n\n")
        return .answerFollows(tokenizer.encode(
            text: thinkingCutShort + closeTag + "\n\n",
            addSpecialTokens: false
        ))
    }

    /// Writes the answer, picking out tool calls in the model's own format.
    ///
    /// - Returns: Whether the answer was cut off at its limit.
    private static func answer(
        from input: LMInput,
        cache: [KVCache],
        limit: Int,
        parameters: GenerateParameters,
        into writer: inout ReplyWriter,
        context: ModelContext
    ) async throws -> Bool {
        var parameters = parameters
        parameters.maxTokens = limit

        let iterator = try TokenIterator(
            input: input,
            model: context.model,
            cache: cache,
            parameters: parameters
        )
        // The thinking stays in the text, in its tags, as the app reads it. (MLX would
        // otherwise take `<think>` blocks out and send them as reasoning.)
        var configuration = context.configuration
        configuration.reasoningConfig = nil

        let (stream, task) = MLXLMCommon.generateTask(
            promptTokenCount: input.text.tokens.size,
            modelConfiguration: configuration,
            tokenizer: context.tokenizer,
            iterator: iterator
        )
        var reachedLimit = false

        // Ends early, without an error, if the reply is stopped.
        for await item in stream {
            switch item {
            case .chunk(let text):
                writer.write(text)
            case .reasoning(let text):
                // Models with their own message framing, like Inkling 2, send their thinking
                // apart from the answer. It goes back in thinking tags, so it's shown the same.
                writer.writeThinking(text)
            case .toolCall(let call):
                // Written back as the block the local tool protocol reads, so it's handled
                // like a call from llama.cpp (and shown as written when tools are off).
                writer.write(toolCallBlock(for: call))
            case .rejectedToolCall(let rejected):
                // Not a call MLX could read. The text is passed on, so the app's own reading
                // of tool calls gets its chance at it.
                writer.write(rejected.rawTextPreview)
            case .steering:
                break
            case .info(let info):
                // MLX counts the limit on a copy of the iterator, so a reply that reached it
                // is reported as stopped. Its own count of the tokens written is right.
                reachedLimit = info.stopReason == .length
                    || (info.stopReason != .stop && info.generationTokenCount >= limit)
            }
        }

        // A stopped reply ends the stream at once, but the model is still in use until the
        // token it's working on is done.
        await task.value
        try Task.checkCancellation()
        return reachedLimit
    }

    /// The tokens that end a reply, as MLX finds them.
    private static func stopTokenIDs(_ context: ModelContext) -> Set<Int> {
        var ids = context.configuration.eosTokenIds

        if let eos = context.tokenizer.eosTokenId {
            ids.insert(eos)
        }

        for token in context.configuration.extraEOSTokens {
            if let id = context.tokenizer.convertTokenToId(token) {
                ids.insert(id)
            }
        }

        return ids
    }

    /// A tool call MLX parsed (from `<tool_call>` or a model's own format), as the text the
    /// local tool protocol reads.
    private static func toolCallBlock(for call: ToolCall) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes

        guard let data = try? encoder.encode(call.function),
              let json = String(data: data, encoding: .utf8) else {
            return ""
        }

        return "\(LocalToolProtocol.openTag)\(json)</tool_call>"
    }

    private static func chatMessage(from message: LLMMessage) -> Chat.Message {
        switch message.role {
        case .system:
            .system(message.content)
        case .user:
            .user(message.content)
        case .assistant:
            .assistant(message.content)
        case .tool:
            .tool(message.content)
        }
    }
}

/// Sends a reply's text on, holding back tool calls so they never flash into the chat.
nonisolated struct ReplyWriter {
    let continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    let offersTools: Bool
    /// The prompt already opened the thinking block, so the reply only closes it. The
    /// opening tag goes in front of the first text, so the thinking is shown as thinking and
    /// not as the answer. (Not before: then the wait for the prompt to be read would count as
    /// writing time.)
    var thinkingOpenTag: String?
    private var filter = ToolAwareStreamFilter()

    init(
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation,
        offersTools: Bool,
        thinkingOpenTag: String?
    ) {
        self.continuation = continuation
        self.offersTools = offersTools
        self.thinkingOpenTag = thinkingOpenTag
    }

    /// Whether thinking sent apart from the answer is being written, so its tag is open.
    private var isWritingThinking = false

    /// Writes thinking the model sent apart from its answer, inside thinking tags.
    mutating func writeThinking(_ text: String) {
        guard !text.isEmpty else {
            return
        }

        if !isWritingThinking {
            isWritingThinking = true
            // A prompt that opened thinking already has its tag written in front.
            let tag = thinkingOpenTag == nil ? ReasoningText.tags[0].0 : ""
            emit(tag + text)
            return
        }

        emit(text)
    }

    mutating func write(_ text: String) {
        if isWritingThinking, !text.isEmpty {
            isWritingThinking = false
            // The answer, or a tool call, follows the thinking.
            emit(ReasoningText.tags[0].1 + "\n\n")
        }

        emit(text)
    }

    private mutating func emit(_ text: String) {
        var text = text

        if let openTag = thinkingOpenTag {
            text = openTag + text
            thinkingOpenTag = nil
        }

        let visible = offersTools ? filter.consume(text) : text

        if !visible.isEmpty {
            continuation.yield(.token(visible))
        }
    }

    /// Says that the thinking was ended at its limit, for the note under the answer.
    func thinkingReachedLimit() {
        continuation.yield(.thinkingReachedLimit)
    }

    mutating func finish(reachedLimit: Bool) {
        if isWritingThinking {
            isWritingThinking = false
            emit(ReasoningText.tags[0].1)
        }

        if offersTools {
            continuation.finishToolAwareStream(&filter)
        }

        if reachedLimit {
            continuation.yield(.reachedTokenLimit)
        }

        continuation.yield(.completed)
        continuation.finish()
    }
}
