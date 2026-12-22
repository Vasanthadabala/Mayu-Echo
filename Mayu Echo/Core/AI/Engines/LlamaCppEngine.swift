import Foundation
import LLM
import llama
import Synchronization

actor LlamaCppEngine: LLMEngine {
    private var llm: LLM?
    private var loadedModelID: String?
    /// The context size chosen in Settings when the model was loaded. llama.cpp sets aside
    /// memory for the whole context then, so a new choice needs the model loaded again.
    private var loadedContextChoice: Int?
    /// Whether a reply has run on `llm`, so its KV cache holds that reply's tokens.
    private var llmHasReplied = false
    private var generationTask: Task<Void, Never>?
    private var generationID: UUID?
    /// Aborts llama.cpp's decode. LLM.swift's own `stop()` can't stop a reply: its decode loop
    /// never suspends, so the request to stop only reaches it once the reply has ended.
    private nonisolated let stopFlag = LlamaStopFlag()
    private let downloader = HuggingFaceModelDownloader()

    func availableModels() async throws -> [LLMModel] {
        LLMModelCatalog.allModels
            .filter { $0.provider == .llamaCpp }
            .map { downloader.ggufModelWithLocalStatus($0) }
    }

    func load(model: LLMModel) async throws {
        guard model.provider == .llamaCpp else {
            throw LLMEngineError.unsupportedModel(model.displayName)
        }

        if isLoaded(model) {
            return
        }

        // Replacing the model under a reply would free it while llama.cpp is still decoding.
        await waitForIdle()
        try loadModel(model)
    }

    func isLoaded(_ model: LLMModel) -> Bool {
        loadedModelID == model.id && llm != nil
    }

    func unload(model: LLMModel) async throws {
        guard loadedModelID == model.id else {
            return
        }

        generationTask?.cancel()
        await waitForIdle()

        // Another reply may have loaded a different model while this waited.
        if loadedModelID == model.id {
            releaseModel()
        }
    }

    /// Frees whichever model is loaded, stopping any reply that's using it.
    func unloadCurrentModel() async {
        guard llm != nil else {
            return
        }

        generationTask?.cancel()
        await waitForIdle()
        releaseModel()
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
            // The model can only decode one reply at a time, and the previous one keeps using
            // it until its decode has actually stopped.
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
        // The task aborts the decode, then clears itself once it has stopped. Until then it
        // has to stay tracked, so the model isn't freed or replaced under it.
        generationTask?.cancel()
    }

    private func clearGenerationTask(id: UUID) {
        guard generationID == id else {
            return
        }

        generationTask = nil
        generationID = nil
    }

    /// Waits until no reply is running, including one that was cancelled but hasn't stopped.
    /// Nothing may replace or free `llm` before this returns.
    private func waitForIdle() async {
        while let generationTask {
            await generationTask.value
        }
    }

    /// Only call when no reply is running (see `waitForIdle`).
    private func loadModel(_ model: LLMModel) throws {
        let contextChoice = LocalContextSize.chosen

        if isLoaded(model), loadedContextChoice == contextChoice {
            return
        }

        // A file the user added from elsewhere needs its bookmark's access to be opened. Once
        // llama.cpp has mapped it, the mapping keeps working without that access.
        let instance: LLM = try model.withLocalFileAccess {
            let resolved = downloader.ggufModelWithLocalStatus(model)

            guard let localPath = resolved.localPath ?? model.localPath,
                  FileManager.default.fileExists(atPath: localPath),
                  localPath.lowercased().hasSuffix(".gguf") else {
                throw model.bookmarkData == nil
                    ? LLMEngineError.modelNotDownloaded("\(model.displayName) GGUF")
                    : LLMEngineError.modelFileMissing(model.displayName)
            }

            // Free the old model first, so two are never in memory at once.
            releaseModel()

            // Model loading is heavy and synchronous (mmap + metadata); confine it to the actor.
            let contextLength = clampedContextLength(for: resolved)

            guard let instance = LLM(
                from: URL(fileURLWithPath: localPath),
                maxTokenCount: Int32(contextLength)
            ) else {
                // A size chosen by hand may be more than memory can hold.
                if contextChoice != nil, resolved.memory?.fits(contextLength: contextLength, physicalMemory: ProcessInfo.processInfo.physicalMemory) == false {
                    throw LLMEngineError.contextTooLarge(model.displayName, LocalContextSize.label(contextLength))
                }

                throw LLMEngineError.modelFileUnreadable(model.displayName)
            }

            return instance
        }

        // By default it prints every reply.
        instance.postprocess = { _ in }
        // Nothing has used the new context yet, so it's safe to set up from here.
        stopFlag.install(on: instance.core.llamaContext)

        llm = instance
        loadedModelID = model.id
        loadedContextChoice = contextChoice
        llmHasReplied = false
    }

    /// Only call when no reply is running (see `waitForIdle`).
    private func releaseModel() {
        llm = nil
        loadedModelID = nil
        llmHasReplied = false
    }

    /// The loaded instance, with nothing left in its KV cache from an earlier reply.
    ///
    /// LLM.swift sends the whole conversation again for each reply, from position 0, but never
    /// clears the cache. llama.cpp rejects a batch that doesn't carry on from the cached
    /// positions, so every reply after the first on a loaded model came back empty.
    private func instanceForReply(to model: LLMModel) async throws -> LLM {
        try loadModel(model)

        guard let llm else {
            throw LLMEngineError.modelNotLoaded
        }

        if await llm.core.prepareForReply(stopFlag: stopFlag) || !llmHasReplied {
            return llm
        }

        // The context can't be reached, so a new instance is the only way to an empty cache.
        // That reloads the model (seconds for a large one), but beats an empty reply.
        releaseModel()
        try loadModel(model)

        guard let fresh = self.llm else {
            throw LLMEngineError.modelNotLoaded
        }

        return fresh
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

            let llm = try await instanceForReply(to: model)

            // llama.cpp (via this wrapper) has no native tool API, so when tools are enabled
            // we inject a textual tool protocol and parse the reply for a tool call.
            // The project's tools, or just drawing pictures in a chat without a project.
            let offersTools = toolAccess.allowsTools || options.canGenerateImages || options.canBrowseWeb || !options.externalTools.isEmpty
            let effectiveMessages = offersTools
                ? LocalToolProtocol.prepare(messages, access: toolAccess, images: options.canGenerateImages, web: options.canBrowseWeb, external: options.externalTools)
                : messages
            // All of them: a /compact summary arrives as a second system message.
            let systemMessages = effectiveMessages.filter { $0.role == .system }.map(\.content)
            let systemPrompt = systemMessages.isEmpty ? nil : systemMessages.joined(separator: "\n\n")
            var conversation = effectiveMessages.filter { $0.role != .system }
            let format = LlamaChatFormat(for: model)

            // These formats have no system turn. Their own chat templates put the system
            // prompt at the start of the first user message instead.
            if !format.hasSystemTurn, let systemPrompt,
               let first = conversation.firstIndex(where: { $0.role != .assistant }) {
                conversation[first].content = systemPrompt + "\n\n" + conversation[first].content
            }

            guard let lastMessage = conversation.last else {
                throw LLMEngineError.emptyPrompt
            }

            let history: [Chat] = conversation.dropLast().map { message in
                (message.role == .assistant ? Role.bot : Role.user, message.content)
            }

            llm.template = format.template(systemPrompt: format.hasSystemTurn ? systemPrompt : nil)
            llm.history = history
            llm.temp = Float(options.temperature)
            llm.topP = Float(options.topP)
            llmHasReplied = true

            let filterBox = FilterBox()
            // The library has no reply limit, so count the tokens. It sends one at a time.
            // LLM.swift can't end a reply's thinking and carry on, so any thinking shares the
            // level's limit with the answer. (The GGUF models Mayu offers don't think.) The
            // window is fixed when the model loads, so the reply gets only the part kept for it.
            let contextLength = clampedContextLength(for: downloader.ggufModelWithLocalStatus(model))
            let replyLimit = LocalReplyLimits(
                intelligence: options.intelligence,
                limitsThinking: false,
                longestReply: options.maxTokens,
                contextLength: contextLength,
                available: TokenBudget(
                    contextLength: contextLength,
                    requestedReply: options.maxTokens
                ).reservedReply
            ).answer
            let stopFlag = self.stopFlag

            await withTaskCancellationHandler {
                await llm.respond(to: lastMessage.content) { tokenStream in
                    // Read in a task of its own, which a cancel doesn't reach: a cancelled task
                    // stops reading at once. Reading has to go on until LLM.swift ends the
                    // stream, because only then has the decode stopped, and until then the model
                    // can't be freed or used for another reply. The abort makes that quick.
                    await Task {
                        var accumulated = ""
                        var tokens = 0

                        for await delta in tokenStream {
                            // Anything after the limit is only read to the end of the stream.
                            if filterBox.reachedLimit {
                                continue
                            }

                            tokens += 1

                            // Asking LLM.swift to stop would only take effect once the model
                            // finished on its own, so abort the decode instead.
                            guard tokens <= replyLimit else {
                                filterBox.reachedLimit = true
                                stopFlag.raise()
                                continue
                            }

                            // In tool mode, the filter holds back anything that might be a tool
                            // call so the raw block never flashes into the chat.
                            let visible = offersTools ? filterBox.filter.consume(delta) : delta

                            if !visible.isEmpty {
                                continuation.yield(.token(visible))
                            }

                            accumulated += delta
                        }

                        return accumulated
                    }.value
                }
            } onCancel: {
                stopFlag.raise()
            }

            if offersTools {
                continuation.finishToolAwareStream(&filterBox.filter)
            }

            if filterBox.reachedLimit {
                continuation.yield(.reachedTokenLimit)
            }

            continuation.yield(.completed)
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }

    /// Carries the filter out of the `respond` closure without capturing a mutable `var`
    /// across the concurrent boundary. It's only used by one side at a time: the closure
    /// while generating, then the actor after `respond` returns.
    private nonisolated final class FilterBox: @unchecked Sendable {
        var filter = ToolAwareStreamFilter()
        var reachedLimit = false
    }

    private func clampedContextLength(for model: LLMModel) -> Int {
        max(model.workingContextLength, 2_048)
    }
}

/// The prompt format a GGUF model was trained on, guessed from its repository's name.
private nonisolated enum LlamaChatFormat {
    case llama3
    case gemma
    case mistral
    case chatML

    init(for model: LLMModel) {
        let identifier = model.repository.lowercased()

        if identifier.contains("llama-3") || identifier.contains("llama3") {
            self = .llama3
        } else if identifier.contains("gemma") {
            self = .gemma
        } else if identifier.contains("mistral") {
            self = .mistral
        } else {
            // Qwen, DeepSeek-Coder and most modern instruct GGUFs use the ChatML format.
            self = .chatML
        }
    }

    /// Gemma's and Mistral's formats have no place for a system prompt.
    var hasSystemTurn: Bool {
        switch self {
        case .llama3, .chatML:
            return true
        case .gemma, .mistral:
            return false
        }
    }

    func template(systemPrompt: String?) -> Template {
        switch self {
        case .llama3:
            // LLM.swift's `.llama` is Llama 2's format. No <|begin_of_text|>, because the
            // tokenizer adds it.
            return Template(
                system: ("<|start_header_id|>system<|end_header_id|>\n\n", "<|eot_id|>"),
                user: ("<|start_header_id|>user<|end_header_id|>\n\n", "<|eot_id|>"),
                bot: ("<|start_header_id|>assistant<|end_header_id|>\n\n", "<|eot_id|>"),
                stopSequence: "<|eot_id|>",
                systemPrompt: systemPrompt
            )
        case .gemma:
            return .gemma
        case .mistral:
            return .mistral
        case .chatML:
            return .chatML(systemPrompt)
        }
    }
}

/// Lets the engine abort llama.cpp's decode from outside LLM.swift, which has no way to.
nonisolated final class LlamaStopFlag: Sendable {
    private let isRaised = Atomic<Bool>(false)

    func raise() {
        isRaised.store(true, ordering: .relaxed)
    }

    func lower() {
        isRaised.store(false, ordering: .relaxed)
    }

    /// Has llama.cpp check this flag while it decodes, and give up when it's raised. The
    /// decode then fails, which ends LLM.swift's loop at once.
    func install(on context: OpaquePointer?) {
        guard let context else {
            return
        }

        // Retained for good: a context can outlive the engine (a running decode holds only
        // LLM.swift's core), and there's no hook for when it's freed. There's one flag per
        // engine, so this only adds to its count.
        let data = Unmanaged.passRetained(self).toOpaque()

        llama_set_abort_callback(context, { data in
            guard let data else {
                return false
            }

            return Unmanaged<LlamaStopFlag>.fromOpaque(data)
                .takeUnretainedValue()
                .isRaised
                .load(ordering: .relaxed)
        }, data)
    }
}

private extension LLMCore {
    /// LLM.swift keeps its llama.cpp context private, and reading it by reflection is the only
    /// way to reach it without forking the package. Nil if a later version renames it, in which
    /// case replies use a fresh instance each time and can't be stopped early.
    nonisolated var llamaContext: OpaquePointer? {
        Mirror(reflecting: self).children.first { $0.label == "context" }?.value as? OpaquePointer
    }

    /// Readies the context for the next reply. This runs on the core, so it first waits for
    /// any decode that's still running there.
    ///
    /// - Returns: False if the context can't be reached, so its cache wasn't cleared.
    func prepareForReply(stopFlag: LlamaStopFlag) -> Bool {
        stopFlag.lower()

        guard let context = llamaContext else {
            return false
        }

        // Marking the cells empty is all a new reply needs. Also zeroing the data would write
        // gigabytes on every reply with a long context.
        llama_memory_clear(llama_get_memory(context), false)
        return true
    }
}
