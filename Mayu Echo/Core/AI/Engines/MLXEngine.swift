import Foundation
import MLX
import MLXLLM
import MLXLMCommon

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

        let container = try await LLMModelFactory.shared.loadContainer(
            from: localDirectory,
            using: tokenizerLoader
        )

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
        guard isLoaded(model) else {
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
        guard loadedContainer != nil else {
            return
        }

        generationTask?.cancel()
        await waitForIdle()
        releaseModel()
    }

    private func releaseModel() {
        loadedModel = nil
        loadedContainer = nil
        // MLX keeps freed memory for reuse. Without this, unloading wouldn't give any back.
        Memory.clearCache()
    }

    /// Waits until no reply is running, including one that was cancelled but hasn't stopped.
    private func waitForIdle() async {
        while let generationTask {
            await generationTask.value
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
        var session: ChatSession?

        do {
            // Don't load a model for a reply that's already been replaced or stopped.
            try Task.checkCancellation()
            try await load(model: model)
            guard let loadedContainer else {
                throw LLMEngineError.modelNotLoaded
            }

            // MLX has no native tool API, so when tools are enabled we inject a textual
            // tool protocol and parse the reply for a tool call afterward.
            // The project's tools, or just drawing pictures in a chat without a project.
            let offersTools = toolAccess.allowsTools || options.canGenerateImages || options.canBrowseWeb || !options.externalTools.isEmpty
            let effectiveMessages = offersTools
                ? LocalToolProtocol.prepare(messages, access: toolAccess, images: options.canGenerateImages, web: options.canBrowseWeb, external: options.externalTools)
                : messages
            let request = try makeChatRequest(from: effectiveMessages)
            let template = await TemplateContext.make(for: options.intelligence, in: loadedContainer)
            let chatSession = ChatSession(
                loadedContainer,
                history: request.history,
                generateParameters: options.mlxGenerateParameters(
                    replyTokens: TokenBudget(
                        contextLength: model.workingContextLength,
                        requestedReply: options.maxTokens
                    ).reservedReply
                ),
                additionalContext: template.values
            )
            session = chatSession

            var filter = ToolAwareStreamFilter()
            var reachedLimit = false

            // The prompt already opened the thinking block, so the reply only closes it. The
            // opening tag goes back in front of the first token, so the thinking is shown as
            // thinking and not as the answer. (Not before: then the wait for the prompt to be
            // read would count as writing time.)
            var thinkingOpenTag = template.thinkingOpenTag

            // The details, not just the text: MLX takes tool calls out of the text itself, and
            // only the details say whether the reply was cut off.
            for try await item in chatSession.streamDetails(
                to: request.prompt,
                role: request.role,
                images: [],
                videos: []
            ) {
                // Throwing also ends the stream. Just returning would leave whoever is
                // reading it waiting forever.
                try Task.checkCancellation()

                var text: String

                switch item {
                case .chunk(let chunk):
                    text = chunk
                case .toolCall(let call):
                    // Written back as the block the local tool protocol reads, so it's handled
                    // like a call from llama.cpp (and shown as written when tools are off).
                    text = Self.toolCallBlock(for: call)
                case .info(let info):
                    reachedLimit = info.stopReason == .length
                    continue
                }

                if let openTag = thinkingOpenTag {
                    text = openTag + text
                    thinkingOpenTag = nil
                }

                // In tool mode, the filter holds back anything that might be a tool call so
                // the raw block never flashes into the chat.
                let visible = offersTools ? filter.consume(text) : text

                if !visible.isEmpty {
                    continuation.yield(.token(visible))
                }
            }

            if offersTools {
                continuation.finishToolAwareStream(&filter)
            }

            if reachedLimit {
                continuation.yield(.reachedTokenLimit)
            }

            continuation.yield(.completed)
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }

        // A cancelled reply stops at its next token. Wait for that, so the model is no longer
        // in use when this task ends, then give back the buffers this reply used.
        await session?.synchronize()
        Memory.clearCache()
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

    private func makeChatRequest(from messages: [LLMMessage]) throws -> ChatRequest {
        guard let promptMessage = messages.last else {
            throw LLMEngineError.emptyPrompt
        }

        let history = messages
            .dropLast()
            .compactMap(Self.chatMessage(from:))

        return ChatRequest(
            history: Array(history),
            prompt: promptMessage.content,
            role: Self.chatRole(from: promptMessage.role)
        )
    }

    private static func chatMessage(from message: LLMMessage) -> Chat.Message? {
        switch message.role {
        case .system:
            return .system(message.content)
        case .user:
            return .user(message.content)
        case .assistant:
            return .assistant(message.content)
        case .tool:
            return .tool(message.content)
        }
    }

    private static func chatRole(from role: LLMMessage.Role) -> Chat.Message.Role {
        switch role {
        case .system:
            return .system
        case .user:
            return .user
        case .assistant:
            return .assistant
        case .tool:
            return .tool
        }
    }
}

/// What a reply tells the model's chat template, and how the prompt the template makes ends.
private nonisolated struct TemplateContext {
    /// Extra values for the template, or nil to use its defaults.
    let values: [String: any Sendable]?
    /// The thinking tag the prompt ends with, when the template opens thinking for the model.
    let thinkingOpenTag: String?

    /// Asks for the thinking that `intelligence` describes. On a Mac, thinking takes most of a
    /// reply's time (a 4B model spent 400 tokens thinking about a short story), so models
    /// think only at High and above.
    ///
    /// Templates read only the values they know, so the rest are ignored. One that rejects a
    /// value (Qwen3.8 allows only low, medium and xhigh) gets its defaults instead.
    static func make(
        for intelligence: LLMGenerationOptions.Intelligence,
        in container: ModelContainer
    ) async -> TemplateContext {
        let preferred: [String: any Sendable] = switch intelligence {
        case .low, .medium: ["enable_thinking": false]
        case .high: ["reasoning_effort": "medium"]
        case .max: ["reasoning_effort": "xhigh"]
        }

        for values in [preferred, nil] {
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

private nonisolated struct ChatRequest {
    let history: [Chat.Message]
    let prompt: String
    let role: Chat.Message.Role
}

private nonisolated extension LLMGenerationOptions {
    func mlxGenerateParameters(replyTokens: Int) -> GenerateParameters {
        GenerateParameters(
            maxTokens: replyTokens,
            temperature: Float(temperature),
            topP: Float(topP),
            repetitionPenalty: Float(repetitionPenalty)
        )
    }
}
